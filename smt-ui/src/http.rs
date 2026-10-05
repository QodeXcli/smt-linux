//! A small HTTP/1.1 server, built on `std::net` and nothing else.
//!
//! ## Why there is no web framework here
//!
//! The same reason `smt-link` has no serial-port crate and `smt-vision` has no camera
//! crate: this workspace stays buildable and testable on any host, with no system
//! libraries and no dependency whose failure modes nobody here has read. The console
//! serves a handful of routes to one browser on one machine; that is a few hundred lines
//! of `std::net`, and every byte of it is in this file.
//!
//! A GUI toolkit was the other option and was rejected for the same reason — it would
//! have put X11/Wayland development libraries in the way of `cargo test` on a machine
//! that has no display.
//!
//! ## ⚠ It binds to the loopback address by default
//!
//! This console can command a machine. [`ServerConfig::LOOPBACK`] keeps it reachable only
//! from the machine PC itself; binding it to a routable address puts the controls on the
//! factory network, with no authentication in front of them, and nothing in this file
//! adds any. Any such change belongs in `docs/SAFETY-RESIDUALS.md` before it is made.

use std::collections::HashMap;
use std::io::{BufRead, BufReader, Write};

use std::net::{IpAddr, Ipv4Addr, SocketAddr, TcpListener, TcpStream};

/// The largest request line plus headers this server will read, in bytes.
const MAX_HEAD_BYTES: usize = 16 * 1024;

/// The largest request body this server will read, in bytes.
const MAX_BODY_BYTES: usize = 1024 * 1024;

/// Where the console listens.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ServerConfig {
    /// The address to bind.
    pub addr: SocketAddr,
}

impl ServerConfig {
    /// Loopback on the given port: reachable from the machine PC and from nowhere else.
    #[must_use]
    pub const fn loopback(port: u16) -> Self {
        ServerConfig { addr: SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), port) }
    }

    /// The default: loopback on port 8740.
    pub const LOOPBACK: Self = Self::loopback(8740);
}

/// One parsed request.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Request {
    /// `GET`, `POST`, …
    pub method: String,
    /// The path, with the query string removed.
    pub path: String,
    /// The query string's key/value pairs, percent-decoded.
    pub query: HashMap<String, String>,
    /// The body, empty for a request that carried none.
    pub body: Vec<u8>,
}

impl Request {
    /// A query parameter, if present.
    #[must_use]
    pub fn param(&self, key: &str) -> Option<&str> {
        self.query.get(key).map(String::as_str)
    }
}

/// What a handler sends back.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Response {
    /// A complete response with a status, a content type and a body.
    Fixed {
        /// HTTP status code.
        status: u16,
        /// `Content-Type` header value.
        content_type: &'static str,
        /// The body.
        body: Vec<u8>,
    },
    /// A `multipart/x-mixed-replace` stream of JPEG frames — the camera panes.
    MjpegStream {
        /// Which stream the handler should pull frames for; interpreted by the caller.
        stream: String,
    },
}

impl Response {
    /// `200 OK` with a UTF-8 body.
    #[must_use]
    pub fn text(content_type: &'static str, body: impl Into<String>) -> Self {
        Response::Fixed { status: 200, content_type, body: body.into().into_bytes() }
    }

    /// `200 OK` with a JSON body.
    #[must_use]
    pub fn json(body: impl Into<String>) -> Self {
        Response::text("application/json; charset=utf-8", body)
    }

    /// An error with a plain-text body.
    #[must_use]
    pub fn error(status: u16, message: impl Into<String>) -> Self {
        Response::Fixed {
            status,
            content_type: "text/plain; charset=utf-8",
            body: message.into().into_bytes(),
        }
    }

    /// `200 OK` with raw bytes.
    #[must_use]
    pub const fn bytes(content_type: &'static str, body: Vec<u8>) -> Self {
        Response::Fixed { status: 200, content_type, body }
    }
}

/// What the server asks of the application.
pub trait Handler: Send + Sync + 'static {
    /// Answer one request.
    fn handle(&self, request: &Request) -> Response;

    /// Produce the next JPEG frame of a stream, or `None` when the stream has ended.
    ///
    /// Called in a loop by the MJPEG writer. An implementation that has no camera returns
    /// a still image saying so rather than `None`, because an empty stream renders as a
    /// broken image and tells the operator nothing.
    fn next_frame(&self, _stream: &str) -> Option<Vec<u8>> {
        None
    }
}

/// The reason text for a status code.
const fn reason(status: u16) -> &'static str {
    match status {
        200 => "OK",
        400 => "Bad Request",
        404 => "Not Found",
        405 => "Method Not Allowed",
        413 => "Payload Too Large",
        500 => "Internal Server Error",
        503 => "Service Unavailable",
        _ => "Status",
    }
}

/// Percent-decode a query component, turning `+` into a space.
fn percent_decode(s: &str) -> String {
    let bytes = s.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        match bytes.get(i) {
            Some(b'%') => {
                let hex = s.get(i + 1..i + 3).and_then(|h| u8::from_str_radix(h, 16).ok());
                match hex {
                    Some(byte) => {
                        out.push(byte);
                        i += 3;
                    }
                    None => {
                        out.push(b'%');
                        i += 1;
                    }
                }
            }
            Some(b'+') => {
                out.push(b' ');
                i += 1;
            }
            Some(&b) => {
                out.push(b);
                i += 1;
            }
            None => break,
        }
    }
    String::from_utf8_lossy(&out).into_owned()
}

/// Split `a=1&b=2` into pairs.
fn parse_query(raw: &str) -> HashMap<String, String> {
    raw.split('&')
        .filter(|p| !p.is_empty())
        .map(|pair| match pair.split_once('=') {
            Some((k, v)) => (percent_decode(k), percent_decode(v)),
            None => (percent_decode(pair), String::new()),
        })
        .collect()
}

/// Parse a request from a stream. `Ok(None)` means the peer closed before sending one.
///
/// # Errors
/// An [`std::io::Error`] on a read failure, or `InvalidData` for a malformed or oversized
/// request.
pub fn parse_request<R: BufRead>(reader: &mut R) -> std::io::Result<Option<Request>> {
    let mut line = String::new();
    let mut head_bytes = 0usize;
    if reader.read_line(&mut line)? == 0 {
        return Ok(None);
    }
    head_bytes += line.len();

    let mut parts = line.split_whitespace();
    let method = parts.next().unwrap_or_default().to_string();
    let target = parts.next().unwrap_or_default().to_string();
    if method.is_empty() || target.is_empty() {
        return Err(std::io::Error::new(std::io::ErrorKind::InvalidData, "malformed request line"));
    }

    let mut content_length = 0usize;
    loop {
        let mut header = String::new();
        if reader.read_line(&mut header)? == 0 {
            break;
        }
        head_bytes += header.len();
        if head_bytes > MAX_HEAD_BYTES {
            return Err(std::io::Error::new(std::io::ErrorKind::InvalidData, "headers too large"));
        }
        let trimmed = header.trim_end();
        if trimmed.is_empty() {
            break;
        }
        if let Some((name, value)) = trimmed.split_once(':') {
            if name.eq_ignore_ascii_case("content-length") {
                content_length = value.trim().parse().unwrap_or(0);
            }
        }
    }

    if content_length > MAX_BODY_BYTES {
        return Err(std::io::Error::new(std::io::ErrorKind::InvalidData, "body too large"));
    }
    let mut body = vec![0u8; content_length];
    if content_length > 0 {
        reader.read_exact(&mut body)?;
    }

    let (path, raw_query) = target.split_once('?').unwrap_or((target.as_str(), ""));
    Ok(Some(Request { method, path: percent_decode(path), query: parse_query(raw_query), body }))
}

/// Write a fixed response.
fn write_fixed(
    stream: &mut TcpStream,
    status: u16,
    content_type: &str,
    body: &[u8],
) -> std::io::Result<()> {
    let head = format!(
        "HTTP/1.1 {status} {}\r\n\
         Content-Type: {content_type}\r\n\
         Content-Length: {}\r\n\
         Cache-Control: no-store\r\n\
         Connection: close\r\n\r\n",
        reason(status),
        body.len()
    );
    stream.write_all(head.as_bytes())?;
    stream.write_all(body)?;
    stream.flush()
}

/// The boundary between MJPEG parts. Any token works as long as both ends agree.
const MJPEG_BOUNDARY: &str = "smtframe";

/// Write frames until the browser goes away.
fn write_mjpeg<H: Handler>(stream: &mut TcpStream, handler: &H, name: &str) -> std::io::Result<()> {
    let head = format!(
        "HTTP/1.1 200 OK\r\n\
         Content-Type: multipart/x-mixed-replace; boundary={MJPEG_BOUNDARY}\r\n\
         Cache-Control: no-store\r\n\
         Connection: close\r\n\r\n"
    );
    stream.write_all(head.as_bytes())?;

    while let Some(frame) = handler.next_frame(name) {
        let part = format!(
            "--{MJPEG_BOUNDARY}\r\nContent-Type: image/jpeg\r\nContent-Length: {}\r\n\r\n",
            frame.len()
        );
        stream.write_all(part.as_bytes())?;
        stream.write_all(&frame)?;
        stream.write_all(b"\r\n")?;
        // A write failure here is the browser having closed the pane. That is ordinary,
        // not an error worth reporting to an operator.
        if stream.flush().is_err() {
            break;
        }
    }
    Ok(())
}

/// Serve one connection.
fn serve_one<H: Handler>(mut stream: TcpStream, handler: &H) {
    let peer = stream.try_clone();
    let Ok(peer) = peer else { return };
    let mut reader = BufReader::new(peer);

    let request = match parse_request(&mut reader) {
        Ok(Some(r)) => r,
        Ok(None) => return,
        Err(e) => {
            let _ = write_fixed(
                &mut stream,
                400,
                "text/plain; charset=utf-8",
                e.to_string().as_bytes(),
            );
            return;
        }
    };

    match handler.handle(&request) {
        Response::Fixed { status, content_type, body } => {
            let _ = write_fixed(&mut stream, status, content_type, &body);
        }
        Response::MjpegStream { stream: name } => {
            let _ = write_mjpeg(&mut stream, handler, &name);
        }
    }
}

/// Bind and serve until the process ends.
///
/// Each connection gets a thread. A browser holds two long-lived connections open for the
/// camera panes and short ones for everything else, so the count stays in single figures.
///
/// # Errors
/// An [`std::io::Error`] if the address cannot be bound — usually a console already
/// running on that port.
pub fn serve<H: Handler>(config: ServerConfig, handler: H) -> std::io::Result<()> {
    let listener = TcpListener::bind(config.addr)?;
    let handler = std::sync::Arc::new(handler);
    for incoming in listener.incoming() {
        match incoming {
            Ok(stream) => {
                let handler = std::sync::Arc::clone(&handler);
                std::thread::spawn(move || serve_one(stream, handler.as_ref()));
            }
            // One refused connection is not a reason to take the console down.
            Err(_) => continue,
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Cursor;

    fn parse(raw: &str) -> Request {
        let mut reader = Cursor::new(raw.as_bytes().to_vec());
        parse_request(&mut reader).expect("parses").expect("a request")
    }

    #[test]
    fn a_get_with_a_query_string_splits_into_path_and_parameters() {
        let r = parse("GET /api/state?view=cameras&n=2 HTTP/1.1\r\nHost: x\r\n\r\n");
        assert_eq!(r.method, "GET");
        assert_eq!(r.path, "/api/state");
        assert_eq!(r.param("view"), Some("cameras"));
        assert_eq!(r.param("n"), Some("2"));
        assert!(r.body.is_empty());
    }

    #[test]
    fn a_post_body_is_read_to_its_content_length() {
        let r = parse("POST /api/stop HTTP/1.1\r\nContent-Length: 7\r\n\r\n{\"a\":1}");
        assert_eq!(r.method, "POST");
        assert_eq!(r.body, b"{\"a\":1}");
    }

    #[test]
    fn percent_and_plus_decode_so_persian_text_survives_a_query_string() {
        // "سر" percent-encoded, which is what a browser sends.
        let r = parse("GET /x?label=%D8%B3%D8%B1+%D9%85%DA%A9%D8%B4 HTTP/1.1\r\n\r\n");
        assert_eq!(r.param("label"), Some("سر مکش"));
    }

    #[test]
    fn an_oversized_body_is_refused_rather_than_allocated() {
        let raw = format!("POST /x HTTP/1.1\r\nContent-Length: {}\r\n\r\n", MAX_BODY_BYTES + 1);
        let mut reader = Cursor::new(raw.into_bytes());
        assert!(parse_request(&mut reader).is_err());
    }

    #[test]
    fn a_closed_connection_is_not_an_error() {
        let mut reader = Cursor::new(Vec::new());
        assert_eq!(parse_request(&mut reader).expect("no error"), None);
    }

    #[test]
    fn the_default_bind_is_loopback_so_the_console_is_not_on_the_factory_network() {
        assert!(ServerConfig::LOOPBACK.addr.ip().is_loopback());
    }
}
