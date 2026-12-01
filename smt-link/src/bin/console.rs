//! `console` — a local web control panel that drives the **real** machine over UDP.
//!
//! The browser Artifact cannot reach the controller (sandbox/CSP). This binary runs on the
//! box that is on the controller's segment (host `192.168.1.106`, controller
//! `192.168.1.116`), serves a jog console on `http://127.0.0.1:8080`, and turns its buttons
//! into the real ASCII datagrams the vendor firmware speaks (`00<±mm×100>x|y`, validated
//! 2026-09-10 — `docs/live-udp-validation.md`).
//!
//! # ⚠ It moves a real gantry
//!
//! Sending is gated behind an **arm** state. Disarmed — the default — every request is a
//! dry run: it returns the datagram it would send and sends nothing.
//!
//! Arming is done **in the browser**, not on the command line, and it requires the
//! operator to confirm they are physically at the machine with a hand on the E-stop. That
//! is deliberate: a `--arm` flag typed once at startup keeps granting permission hours
//! later to whoever opens the page, and the thing it is granting permission for is a
//! moving gantry in a room the flag knows nothing about. `--arm` still exists for
//! scripted use and is recorded in the status as a startup arm.
//!
//! ```text
//! cargo run -p smt-link --bin console -- --ip 192.168.1.116
//! # then open http://127.0.0.1:8080 and arm there
//! ```
//!
//! Position is **tracked by accumulating jogs** (the telemetry stream is per-jog relative,
//! and there is no absolute-position query yet), starting from `0,0` = the home corner.
//! `Home` returns there by jogging `-tracked`. If the gantry is moved by anything other than
//! this console, re-home to resync. `Z`/`R` are not wired — their port-2000 grammar is not
//! captured. The hardware E-stop is the only real stop; nothing here substitutes for it.

use smt_contract::migration::{
    PulseEquivalents, LEGACY_X_LIMIT_MM, LEGACY_Y_LIMIT_MM, PROVISIONAL_POSITIVE_LIMIT_MM,
};
use smt_contract::safety_state::SafetyResidual;
use smt_link::udp::{
    blow_sequence, encode_gantry_high_speed, encode_gantry_speed_percent, encode_head,
    encode_head_valve, encode_rail_width_delta_mm, encode_soft_stop_all, feeder_advance_sequence,
    parse_inbound, parse_telemetry, vendor_handshake_parameter_push, vendor_reset_sequence, Axis,
    ControllerId, FeederIndex, FeederKind, HeadMode, HeadTarget, HeadValve, Inbound, MachineLink,
    NozzleIndex, ParameterUpload, SequenceStep, ValveBankId, ValveSignal, CONVEYOR_BOARD_IN,
    CONVEYOR_BOARD_OUT, CONVEYOR_CLAMP_CYLINDER, GANTRY_XY_HOME, HEAD_Z_RETURN_TO_ZERO,
    NOZZLE_COUNT, STATUS_PORT_FALLBACK, UNITS_PER_MM,
};
use std::collections::BTreeMap;
use std::io::{BufRead, BufReader, Read, Write};
use std::net::{Ipv4Addr, TcpListener, TcpStream};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

/// What the board itself says, kept current by a dedicated receive thread.
///
/// ⚠ Separate from [`State`] on purpose. The gantry streams continuously, so anything
/// that reads the socket under the command lock starves every other request — which is
/// exactly how this console first appeared to be dead.
#[derive(Default)]
struct Live {
    x_mm: f64,
    y_mm: f64,
    frames: u64,
    last_rx: Option<Instant>,
    /// The Z position the board last reported, in pulses.
    ///
    /// ⚠ Until 2026-09-12 this line was being shown as an undecoded word, which is how a
    /// descent of more than 15 mm was watched without the number that measured it being
    /// read. It is on the face of the console now.
    z_pulses: Option<i64>,
    /// Nozzles whose Z axis has reported reaching zero.
    ///
    /// The only homing-progress signal this machine gives. Without it an operator
    /// watching a reset has nothing but the machine itself to look at, and cannot tell a
    /// homing that is still running from one that stopped partway.
    z_zeroed: Vec<u8>,
    /// The last few undecoded words, newest last. 24 of the vendor's 36 inbound messages
    /// have no decoded meaning; shown raw rather than dropped, because a message nobody
    /// understands is still evidence about what the board is doing.
    words: Vec<String>,
    /// When the board last said `ok` — reset complete.
    ///
    /// ⚠ The one signal that says a homing **finished**. The vendor's software will not
    /// accept another command until this arrives; ours never waited for it, because until
    /// 2026-09-13 it was one of the 24 undecoded words. If a reset is commanded and this
    /// stays empty, the board is not reporting completion — which is a fact about the
    /// board, not about either piece of software.
    /// When a board last said **`p`** — reset complete.
    ///
    /// ⚠ Until 2026-09-13 this also accepted `ok`, which was decoded as reset-complete. `ok`
    /// is the *gantry's link-up* and arrives unprompted when the board connects, so that
    /// version would have reported a successful reset at the moment of connection — a reset
    /// that never ran. See `docs/udp-protocol.md` §10.38.
    reset_complete: Option<Instant>,
    /// When each board last announced itself: `ok` for the gantry, `OK` for the head.
    link_up: BTreeMap<ControllerId, Instant>,
    /// When a board last sent `KK` — **a request to start a placement cycle**.
    ///
    /// ⚠ Shown, never obeyed. In the vendor's software `KK` runs the whole `手动启动`
    /// sequence. Here it lands on the page and stops, because a datagram from a board must
    /// not be able to start this machine with nobody in the loop.
    start_requested: Option<Instant>,
    /// The last hardware limit the board reported, and when.
    ///
    /// ⚠ The board **reports**; the host is what stops. Whether either board also stops
    /// itself is not known, so `SafetyResidual::NoControllerSideTravelLimit` stands.
    limit_tripped: Option<(Instant, String)>,
    /// Every distinct inbound word, counted, with when it was first and last heard.
    ///
    /// This is the sensor-mapping instrument. 24 of the 36 words the boards send have no
    /// decoded meaning, and the machine has four board sensors (one before the entry, two
    /// after it, one on the exit conveyor — owner, 2026-09-13) whose wire signals are not
    /// among the decoded twelve. Clearing this table, blocking one sensor by hand and
    /// reading which counter moved maps them **without commanding anything**, which is the
    /// only kind of experiment this machine owes nobody an argument for.
    signals: BTreeMap<String, Signal>,
    /// When the signal table was last cleared, so "nothing arrived" can be distinguished
    /// from "nothing has been watched for yet".
    signals_since: Option<Instant>,
}

/// One inbound word and what has been seen of it.
#[derive(Clone)]
struct Signal {
    count: u64,
    last: Instant,
}

struct State {
    live: Arc<Mutex<Live>>,
    /// Shared (not held across the sleeps in multi-datagram sequences): a
    /// purge or feeder advance pauses between datagrams, and holding this
    /// state's lock across those pauses would stall every `/api/status` poll.
    link: Arc<MachineLink>,
    armed: bool,
    /// How the console came to be armed, for the status line and the evidence archive.
    armed_by: &'static str,
    ip: Ipv4Addr,
    head_ip: Ipv4Addr,
    x: f64,
    y: f64,
    /// Vacuum pump state as last commanded here (`10188k` = on). The pages read
    /// this to render the pump toggle; the board is never asked, so a pump
    /// switched by another process shows stale here until this console toggles it.
    pump: bool,
    /// Conveyor clamp cylinder state as last commanded here (`10182k`/`10182q`).
    /// Same staleness caveat as the pump.
    clamp: bool,
    /// Head-board valve states as last commanded here: `[0..12)` vacuum
    /// (`00<n>`), `[12..24)` blow (`00<n+12>`). The board never reports valve
    /// states, so this is what THIS console sent — the pages' valve toggles
    /// read it to decide the next state. A valve switched by another process
    /// shows stale here until this console toggles it.
    valves: [bool; 24],
    last: String,
}

const MAX_JOG_MM: f64 = 300.0;

fn main() {
    let mut ip = Ipv4Addr::new(192, 168, 1, 116);
    // The head board is a second controller on a second subnet (owner-confirmed
    // 2026-09-12). Z/R/valves/feeders live there, not on the gantry board.
    let mut head_ip = Ipv4Addr::new(192, 168, 2, 116);
    let mut bind = String::from("127.0.0.1:8080");
    let mut armed = false;
    let mut args = std::env::args().skip(1);
    while let Some(a) = args.next() {
        match a.as_str() {
            "--ip" => {
                if let Some(v) = args.next() {
                    ip = v.parse().unwrap_or_else(|_| {
                        eprintln!("bad --ip {v}");
                        std::process::exit(2)
                    });
                }
            }
            "--head-ip" => {
                if let Some(v) = args.next() {
                    head_ip = v.parse().unwrap_or_else(|_| {
                        eprintln!("bad --head-ip {v}");
                        std::process::exit(2)
                    });
                }
            }
            "--bind" => bind = args.next().unwrap_or(bind),
            "--arm" => armed = true,
            "-h" | "--help" => {
                println!("console --ip <gantry> --head-ip <head> --bind <addr:port> [--arm]");
                return;
            }
            other => eprintln!("ignoring arg {other}"),
        }
    }

    // camera-service (port 8082) binds the same telemetry port: whichever
    // process starts second falls back to loopback :6667 and reads the
    // forwarded copies (`smt_link::udp::STATUS_PORT_FALLBACK`). The :6666 owner
    // forwards every datagram it receives (see the receive thread below and
    // `MachineLink::recv_from_forward` in the router waits).
    let link = Arc::new(match MachineLink::connect_or_fallback(ip, head_ip) {
        Ok(l) => l,
        Err(e) => {
            eprintln!("cannot bind status port :6666 nor fallback :6667 ({e}).");
            std::process::exit(1);
        }
    });
    if link.owns_status_port() {
        eprintln!("telemetry: :6666 (owner — forwarding copies to 127.0.0.1:6667)");
    } else {
        eprintln!("telemetry: 127.0.0.1:6667 (fallback — reading forwarded copies)");
    }
    let owns_status_port = link.owns_status_port();
    let rx_sock = link.try_clone_socket();
    let live: Arc<Mutex<Live>> = Arc::new(Mutex::new(Live::default()));
    let state = Arc::new(Mutex::new(State {
        live: Arc::clone(&live),
        link,
        armed,
        armed_by: if armed { "--arm at startup" } else { "—" },
        ip,
        head_ip,
        x: 0.0,
        y: 0.0,
        pump: false,
        clamp: false,
        valves: [false; 24],
        last: String::new(),
    }));

    // One thread owns receiving. The command path never touches the socket for reads,
    // so a jog holds the state lock for microseconds instead of seconds.
    match rx_sock {
        Ok(sock) => {
            let live = Arc::clone(&live);
            std::thread::spawn(move || {
                let mut buf = [0u8; 256];
                loop {
                    let Ok((n, _from)) = sock.recv_from(&mut buf) else { continue };
                    let Some(msg) = buf.get(..n) else { continue };
                    // Forward a copy to the fallback peer when this process owns
                    // :6666, so camera-service (or a second console) still sees
                    // the boards. Best-effort: no peer, no error, no retry.
                    if owns_status_port {
                        let _ = sock.send_to(
                            msg,
                            std::net::SocketAddr::from((Ipv4Addr::LOCALHOST, STATUS_PORT_FALLBACK)),
                        );
                    }
                    let Some(m) = parse_inbound(msg) else { continue };
                    let Ok(mut l) = live.lock() else { continue };
                    l.frames = l.frames.saturating_add(1);
                    l.last_rx = Some(Instant::now());
                    match m {
                        Inbound::Heartbeat => {}
                        Inbound::Position { .. } => {
                            if let Some(t) = parse_telemetry(msg) {
                                l.x_mm = t.x_mm;
                                l.y_mm = t.y_mm;
                            }
                        }
                        Inbound::ZPosition { pulses } => l.z_pulses = Some(pulses),
                        Inbound::ResetComplete => l.reset_complete = Some(Instant::now()),
                        Inbound::LinkEstablished { board } => {
                            l.link_up.insert(board, Instant::now());
                        }
                        Inbound::LimitTripped { axis, positive } => {
                            let w = format!("{axis}{}", if positive { '+' } else { '-' });
                            l.limit_tripped = Some((Instant::now(), w));
                        }
                        Inbound::FeederBounceProtection => {
                            l.limit_tripped = Some((Instant::now(), "jt (feeder)".to_owned()));
                        }
                        // ⚠ Recorded and displayed. NEVER acted on: in the vendor's software
                        // this is what starts a placement cycle, and a board must not be
                        // able to start this machine by asking.
                        Inbound::StartRequested => l.start_requested = Some(Instant::now()),
                        Inbound::ZeroReached(n) => {
                            if !l.z_zeroed.contains(&n.get()) {
                                l.z_zeroed.push(n.get());
                            }
                        }
                        // ⚠ Recorded and displayed. NEVER acted on: whether `B` and `P`
                        // mean different motions is not established (decompiled
                        // DSznkj12T.exe, 2026-12-01), so the token is shown, not used.
                        Inbound::MotionComplete { token } => {
                            let now = Instant::now();
                            let w = token.to_string();
                            let e = l
                                .signals
                                .entry(w.clone())
                                .or_insert(Signal { count: 0, last: now });
                            e.count = e.count.saturating_add(1);
                            e.last = now;
                            if l.words.last() != Some(&w) {
                                l.words.push(w);
                                if l.words.len() > 8 {
                                    l.words.remove(0);
                                }
                            }
                        }
                        Inbound::Word(w) => {
                            let now = Instant::now();
                            let e = l
                                .signals
                                .entry(w.clone())
                                .or_insert(Signal { count: 0, last: now });
                            e.count = e.count.saturating_add(1);
                            e.last = now;
                            if l.words.last() != Some(&w) {
                                l.words.push(w);
                                if l.words.len() > 8 {
                                    l.words.remove(0);
                                }
                            }
                        }
                    }
                }
            });
        }
        Err(e) => eprintln!("no telemetry thread ({e}) — position will show as not reported"),
    }

    let listener = TcpListener::bind(&bind).unwrap_or_else(|e| {
        eprintln!("cannot bind {bind}: {e}");
        std::process::exit(1);
    });
    println!(
        "SMT console → http://{bind}   controller {ip}   {}",
        if armed {
            "ARMED at startup — buttons MOVE the machine (E-stop ready!)"
        } else {
            "DISARMED — dry run. Arm in the browser, with a hand on the E-stop."
        }
    );

    for stream in listener.incoming().flatten() {
        let st = Arc::clone(&state);
        std::thread::spawn(move || {
            let _ = handle(stream, &st);
        });
    }
}

fn handle(mut stream: TcpStream, state: &Arc<Mutex<State>>) -> std::io::Result<()> {
    let mut reader = BufReader::new(stream.try_clone()?);
    let mut req = String::new();
    reader.read_line(&mut req)?;
    // drain the rest of the headers (we take params from the query string, not the body)
    let mut clen = 0usize;
    let mut content_type: Option<String> = None;
    loop {
        let mut line = String::new();
        if reader.read_line(&mut line)? == 0 || line == "\r\n" || line == "\n" {
            break;
        }
        if let Some(v) = line.to_ascii_lowercase().strip_prefix("content-length:") {
            clen = v.trim().parse().unwrap_or(0);
        }
        if let Some(v) = line.to_ascii_lowercase().strip_prefix("content-type:") {
            content_type = Some(v.trim().to_owned());
        }
    }
    // The body is kept (not drained and dropped): the camera-service proxy
    // forwards POST bodies verbatim. Capped at 64 KiB, matching
    // camera-service's own read cap — the admin and calibration requests are
    // small JSON objects.
    let body: Vec<u8> = if clen > 0 {
        let mut body = vec![0u8; clen.min(65536)];
        let _ = reader.read_exact(&mut body);
        body
    } else {
        Vec::new()
    };

    let mut it = req.split_whitespace();
    let method = it.next().unwrap_or("");
    let target = it.next().unwrap_or("/");
    let (path, query) = target.split_once('?').unwrap_or((target, ""));

    let (status, ctype, body) = route(method, path, query, &body, content_type.as_deref(), state);
    write!(
        stream,
        "HTTP/1.1 {status}\r\nContent-Type: {ctype}\r\nContent-Length: {}\r\nConnection: close\r\nCache-Control: no-store\r\n\r\n",
        body.len()
    )?;
    stream.write_all(body.as_bytes())?;
    Ok(())
}

fn qget(query: &str, key: &str) -> Option<String> {
    query.split('&').find_map(|kv| {
        let (k, v) = kv.split_once('=')?;
        (k == key).then(|| percent_decode(v))
    })
}

/// Decode `%XX` escapes. Without this, what the operator typed is not what reaches the
/// board: a space arrives from the browser as `%20` and would be sent as those three
/// literal characters, which is the one property a raw-datagram field has to have.
/// Invalid escapes are left alone rather than dropped, so a malformed payload stays
/// visibly malformed and fails the printable-ASCII check instead of quietly changing.
fn percent_decode(v: &str) -> String {
    let bytes = v.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0usize;
    while let Some(&b) = bytes.get(i) {
        if b == b'%' {
            let hex = bytes.get(i + 1..i + 3).and_then(|h| std::str::from_utf8(h).ok());
            if let Some(d) = hex.and_then(|h| u8::from_str_radix(h, 16).ok()) {
                out.push(d);
                i += 3;
                continue;
            }
        }
        out.push(b);
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

/// Send one datagram under the Arm gate. `note` is appended to the status
/// line (e.g. the Code00 caveat on head moves); pass `""` when there is none.
/// `on_success` runs while the state lock is held, after the send succeeds —
/// the arms use it to record the commanded state (pump, clamp, valve).
/// The link is cloned out of the lock before sending, so a slow socket never
/// stalls `/api/status`.
fn send_when_armed(
    state: &Arc<Mutex<State>>,
    controller: ControllerId,
    payload: &[u8],
    note: &str,
    on_success: impl FnOnce(&mut State),
) -> (&'static str, &'static str, String) {
    let what = String::from_utf8_lossy(payload).into_owned();
    let (armed, link) = {
        let s = state.lock().unwrap();
        (s.armed, Arc::clone(&s.link))
    };
    if !armed {
        let mut s = state.lock().unwrap();
        s.last = format!(
            "DRY RUN — would send {what}{note} · nothing was sent. Tick the acknowledgement and press ARM to move the machine."
        );
        return ("200 OK", "application/json", status_json_locked(&s));
    }
    match link.send_raw(controller, payload) {
        Ok(()) => {
            let mut s = state.lock().unwrap();
            on_success(&mut s);
            s.last = format!("sent {what}{note}");
            ("200 OK", "application/json", status_json_locked(&s))
        }
        Err(e) => {
            let mut s = state.lock().unwrap();
            s.last = format!("{what} send failed: {e}");
            ("502 Bad Gateway", "application/json", status_json_locked(&s))
        }
    }
}

/// Send a multi-datagram sequence (purge, feeder advance, all-valves) under
/// the Arm gate, without holding the state lock across the pauses between
/// datagrams. On a mid-sequence failure the status line names the step that
/// failed and how many steps went out; `on_success` runs only when every step
/// was sent, so the tracked state is never updated for a partial sequence.
fn send_sequence_armed(
    state: &Arc<Mutex<State>>,
    steps: &[SequenceStep],
    what: &str,
    on_success: impl FnOnce(&mut State),
) -> (&'static str, &'static str, String) {
    let (armed, link) = {
        let s = state.lock().unwrap();
        (s.armed, Arc::clone(&s.link))
    };
    if !armed {
        let mut s = state.lock().unwrap();
        s.last = format!(
            "DRY RUN — would send {what} · nothing was sent. Tick the acknowledgement and press ARM to move the machine."
        );
        return ("200 OK", "application/json", status_json_locked(&s));
    }
    for (i, step) in steps.iter().enumerate() {
        if let Err(e) = link.send_raw(step.controller, step.payload.as_bytes()) {
            let mut s = state.lock().unwrap();
            s.last = format!(
                "{what} send failed at step {}/{} ({}): {e}",
                i + 1,
                steps.len(),
                step.what
            );
            return ("502 Bad Gateway", "application/json", status_json_locked(&s));
        }
        if !step.pause.is_zero() {
            std::thread::sleep(step.pause);
        }
    }
    let mut s = state.lock().unwrap();
    on_success(&mut s);
    s.last = format!("sent {what}");
    ("200 OK", "application/json", status_json_locked(&s))
}

/// Camera-service base address for the JSON proxy (the console is :8080, the
/// camera-service is :8082, both loopback). The proxy exists because the pages
/// are same-origin with the console while the camera-service lives on another
/// port — browsers would block the cross-origin fetch.
const CAMERA_SERVICE_ADDR: &str = "127.0.0.1:8082";

/// Forward one JSON request to camera-service :8082 and return its status
/// line, content type and body. The body is forwarded verbatim. Only JSON
/// routes are proxied (admin, calibration, autofocus, camera-light, vision);
/// the MJPEG streams and snapshots stay absolute `:8082` `<img>` sources,
/// which browsers load cross-origin without CORS. A 5 s connect timeout and a
/// 300 s read timeout: an autofocus sweep can take minutes (Z moves +
/// Tenengrad frames), and this connection thread is the only thing that waits.
fn proxy_to_camera_service(
    method: &str,
    path: &str,
    query: &str,
    body: &[u8],
    content_type: Option<&str>,
) -> (&'static str, &'static str, String) {
    let target = if query.is_empty() { path.to_string() } else { format!("{path}?{query}") };
    let addr: std::net::SocketAddr = match CAMERA_SERVICE_ADDR.parse() {
        Ok(a) => a,
        Err(_) => {
            return (
                "502 Bad Gateway",
                "application/json",
                r#"{"error":"camera-service address is not parseable"}"#.into(),
            );
        }
    };
    let mut upstream = match std::net::TcpStream::connect_timeout(&addr, Duration::from_secs(5)) {
        Ok(s) => s,
        Err(e) => {
            return (
                "502 Bad Gateway",
                "application/json",
                format!(
                    r#"{{"error":"camera-service :8082 is not reachable ({e}); start smt camera-service first"}}"#
                ),
            );
        }
    };
    let _ = upstream.set_read_timeout(Some(Duration::from_secs(300)));
    let _ = upstream.set_write_timeout(Some(Duration::from_secs(10)));
    let ct = content_type.unwrap_or("application/json");
    let mut req = format!(
        "{method} {target} HTTP/1.1\r\nHost: {CAMERA_SERVICE_ADDR}\r\nContent-Type: {ct}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
        body.len()
    )
    .into_bytes();
    req.extend_from_slice(body);
    if upstream.write_all(&req).is_err() {
        return (
            "502 Bad Gateway",
            "application/json",
            r#"{"error":"failed writing to camera-service"}"#.into(),
        );
    }
    let mut raw = Vec::new();
    if upstream.read_to_end(&mut raw).is_err() {
        return (
            "502 Bad Gateway",
            "application/json",
            r#"{"error":"failed reading from camera-service"}"#.into(),
        );
    }
    let text = String::from_utf8_lossy(&raw).into_owned();
    let Some((head, resp_body)) = text.split_once("\r\n\r\n") else {
        return (
            "502 Bad Gateway",
            "application/json",
            r#"{"error":"camera-service returned a malformed response"}"#.into(),
        );
    };
    let status_code: u16 =
        head.split_whitespace().nth(1).and_then(|v| v.parse().ok()).unwrap_or(502);
    let upstream_ctype = head
        .lines()
        .find_map(|l| {
            l.to_ascii_lowercase().strip_prefix("content-type:").map(|v| v.trim().to_owned())
        })
        .unwrap_or_default();
    if !upstream_ctype.starts_with("application/json") {
        return (
            "502 Bad Gateway",
            "application/json",
            r#"{"error":"camera-service returned a non-JSON response; this route is not proxied"}"#
                .into(),
        );
    }
    // The console's route() returns static status strings; the proxy maps the
    // upstream code to the same set it already uses.
    let status: &'static str = match status_code {
        200 => "200 OK",
        400 => "400 Bad Request",
        401 => "401 Unauthorized",
        403 => "403 Forbidden",
        404 => "404 Not Found",
        405 => "405 Method Not Allowed",
        409 => "409 Conflict",
        413 => "413 Payload Too Large",
        500 => "500 Internal Server Error",
        503 => "503 Service Unavailable",
        _ => "502 Bad Gateway",
    };
    (status, "application/json", resp_body.to_string())
}

fn route(
    method: &str,
    path: &str,
    query: &str,
    body: &[u8],
    content_type: Option<&str>,
    state: &Arc<Mutex<State>>,
) -> (&'static str, &'static str, String) {
    match (method, path) {
        // The original operator UI, restored: SMT Studio Pro is the home page,
        // the operator console and the placement studio are one path each.
        // The old inline page stays reachable at /classic. Served from the
        // console so the pages are same-origin with /api/*; the camera streams
        // stay on camera-service :8082 (proxied below for the JSON calls).
        ("GET", "/") => ("200 OK", "text/html; charset=utf-8", STUDIO_HTML.to_string()),
        ("GET", "/console") => {
            ("200 OK", "text/html; charset=utf-8", OPERATOR_CONSOLE_HTML.to_string())
        }
        ("GET", "/placement") => {
            ("200 OK", "text/html; charset=utf-8", PLACEMENT_STUDIO_HTML.to_string())
        }
        ("GET", "/classic") => ("200 OK", "text/html; charset=utf-8", PAGE.to_string()),
        ("GET", "/api/status") => ("200 OK", "application/json", status_json(state)),
        ("GET", "/api/machine") => ("200 OK", "application/json", machine_json(state)),
        ("POST", "/api/arm") => {
            let on = qget(query, "on").as_deref() == Some("1");
            let ack = qget(query, "ack").as_deref() == Some("1");
            let mut s = state.lock().unwrap();
            if on && !ack {
                return (
                    "400 Bad Request",
                    "application/json",
                    r#"{"error":"arming requires the at-the-machine acknowledgement"}"#.into(),
                );
            }
            s.armed = on;
            s.armed_by = if on { "operator, at the machine" } else { "—" };
            s.last = if on {
                "ARMED — commands now move the machine".into()
            } else {
                "disarmed — commands are dry runs again".into()
            };
            ("200 OK", "application/json", status_json_locked(&s))
        }
        ("POST", "/api/stop") => {
            // A stop is never refused, armed or not. Disarmed there is nothing in flight
            // to stop, and sending it anyway costs one datagram and keeps one rule
            // simple: this button always does the same thing.
            let mut s = state.lock().unwrap();
            let mut sent = Vec::new();
            let mut failed = Vec::new();
            // ⚠ Every step is attempted even if an earlier one fails. A stop that gives up
            // halfway because one link is down is the worst possible behaviour for this
            // button: the other board is still moving and nothing was said about it.
            for step in encode_soft_stop_all() {
                match s.link.send_raw(step.controller, step.payload.as_bytes()) {
                    Ok(()) => sent.push(step.payload),
                    Err(e) => {
                        failed.push(format!("{} to {:?}: {e}", step.payload, step.controller))
                    }
                }
            }
            s.last = if failed.is_empty() {
                format!(
                    "STOP sent ({}). 106r goes to BOTH boards \u{2014} but it is inferred \
                     from the vendor's limit handler, not captured. The E-stop is still the \
                     only thing that cuts motor power whether or not a controller listens.",
                    sent.join(" ")
                )
            } else {
                format!(
                    "STOP PARTIAL \u{2014} sent ({}); FAILED ({}). USE THE E-STOP.",
                    sent.join(" "),
                    failed.join("; ")
                )
            };
            let code = if failed.is_empty() { "200 OK" } else { "502 Bad Gateway" };
            (code, "application/json", status_json_locked(&s))
        }
        ("POST", "/api/sequence") => {
            // Each of these is the vendor's own button, step for step. They are named
            // rather than parameterised: an operator picks one of three things the
            // machine is known to do, not an arbitrary ordering of datagrams.
            let (label, steps): (&str, Vec<SequenceStep>) = match qget(query, "name").as_deref() {
                Some("reset") => (
                    "复位 reset — vacuum pump off, twelve outputs on, home the head",
                    vendor_reset_sequence(),
                ),
                Some("z_zero") => (
                    "Z轴回零 — return the twelve Z axes to zero",
                    vec![SequenceStep {
                        controller: ControllerId::Head,
                        payload: HEAD_Z_RETURN_TO_ZERO.to_owned(),
                        what: "Z axes return to zero",
                        pause: std::time::Duration::ZERO,
                    }],
                ),
                // ⚠ The full 23-frame upload is NOT offered. Sent on the machine on
                // 2026-09-12 it drove the nozzles down more than 15 mm and they were
                // still descending when the operator intervened. The three Z-reset
                // frames are the suspects and are excluded; the remaining twenty are not
                // thereby proven inert, only not implicated.
                Some("parameters") => (
                    "保存设置 — upload 20 run parameters (the three Z-reset frames are withheld)",
                    ParameterUpload::as_read().steps_without_z_reset(),
                ),
                // ⚠ What the vendor does when the board says `ok` -- and what this
                // software has never done. See docs/udp-protocol.md S10.37: the gantry is
                // refreshed at EVERY handshake, including 51S/52S, the initial stop
                // position. A machine that homes and does not know where to stop is what
                // this omission produces, and it is the owner's original report.
                Some("handshake_push") => (
                    "the vendor's ok-handshake push \u{2014} the gantry parameter set",
                    vendor_handshake_parameter_push(&ParameterUpload::as_read()),
                ),
                Some("xy_home") => (
                    "XY轴回零 — home the gantry (the vendor requires reset first)",
                    vec![SequenceStep {
                        controller: ControllerId::Gantry,
                        payload: GANTRY_XY_HOME.to_owned(),
                        what: "home X and Y",
                        pause: std::time::Duration::ZERO,
                    }],
                ),
                _ => {
                    return (
                        "400 Bad Request",
                        "application/json",
                        r#"{"error":"name must be reset, z_zero or xy_home"}"#.into(),
                    )
                }
            };
            if qget(query, "confirm").as_deref() != Some("1") {
                return (
                    "400 Bad Request",
                    "application/json",
                    r#"{"error":"this sequence moves the machine and needs its own confirmation"}"#
                        .into(),
                );
            }
            let mut s = state.lock().unwrap();
            if !s.armed {
                let preview: Vec<&str> = steps.iter().map(|x| x.payload.as_str()).collect();
                s.last = format!(
                    "DRY RUN — {label} · would send {} datagrams: {} · nothing was sent.",
                    steps.len(),
                    preview.join(" ")
                );
                return ("200 OK", "application/json", status_json_locked(&s));
            }
            let mut sent = 0usize;
            for step in &steps {
                if let Err(e) = s.link.send_raw(step.controller, step.payload.as_bytes()) {
                    s.last = format!(
                        "{label} · FAILED at step {} ({}): {e}. {sent} datagrams had already \
                         gone out — the machine is in a partial state, not its previous one.",
                        sent + 1,
                        step.payload
                    );
                    return ("502 Bad Gateway", "application/json", status_json_locked(&s));
                }
                sent += 1;
                if !step.pause.is_zero() {
                    std::thread::sleep(step.pause);
                }
            }
            s.last = format!(
                "{label} · sent {sent} datagrams. ⚠ The vendor's own handler waits for \
                 nothing after this and the board sends no completion signal, so watch the \
                 machine, not this line."
            );
            ("200 OK", "application/json", status_json_locked(&s))
        }
        ("POST", "/api/speed") => {
            let pct: i32 = qget(query, "percent").and_then(|v| v.parse().ok()).unwrap_or(0);
            let Some(payload) = encode_gantry_speed_percent(pct) else {
                return (
                    "400 Bad Request",
                    "application/json",
                    r#"{"error":"speed must be 1..100 percent"}"#.into(),
                );
            };
            let text = String::from_utf8_lossy(&payload).into_owned();
            let mut s = state.lock().unwrap();
            if !s.armed {
                s.last =
                    format!("DRY RUN — would send {text:?} (speed {pct}%) · nothing was sent.");
                return ("200 OK", "application/json", status_json_locked(&s));
            }
            match s.link.send_raw(ControllerId::Gantry, &payload) {
                Ok(()) => {
                    s.last = format!("speed set to {pct}% ({text})");
                    ("200 OK", "application/json", status_json_locked(&s))
                }
                Err(e) => {
                    s.last = format!("speed send failed: {e}");
                    ("502 Bad Gateway", "application/json", status_json_locked(&s))
                }
            }
        }
        ("POST", "/api/signals/clear") => {
            // Reading nothing. Clearing the table is how a sensor is mapped: zero it,
            // block one sensor by hand, and read which counter moved. No datagram leaves
            // the host, so this works disarmed -- which is the point.
            let mut s = state.lock().unwrap();
            if let Ok(mut l) = s.live.lock() {
                l.signals.clear();
                l.signals_since = Some(Instant::now());
            }
            s.last = "signal table cleared \u{2014} nothing was sent".to_owned();
            ("200 OK", "application/json", status_json_locked(&s))
        }
        ("POST", "/api/high-speed") => {
            let axis = match qget(query, "axis").as_deref() {
                Some("y") | Some("Y") => Axis::Y,
                _ => Axis::X,
            };
            let v: i64 = qget(query, "value").and_then(|v| v.parse().ok()).unwrap_or(0);
            let Some(payload) = encode_gantry_high_speed(axis, v) else {
                return (
                    "400 Bad Request",
                    "application/json",
                    r#"{"error":"high speed must be a positive integer, X or Y only"}"#.into(),
                );
            };
            let text = String::from_utf8_lossy(&payload).into_owned();
            let mut s = state.lock().unwrap();
            if !s.armed {
                s.last = format!(
                    "DRY RUN \u{2014} would send {text:?} ({axis:?} high speed {v}) \u{b7} nothing was sent."
                );
                return ("200 OK", "application/json", status_json_locked(&s));
            }
            match s.link.send_raw(ControllerId::Gantry, &payload) {
                Ok(()) => {
                    s.last = format!("{axis:?} high speed set to {v} ({text})");
                    ("200 OK", "application/json", status_json_locked(&s))
                }
                Err(e) => {
                    s.last = format!("high speed send failed: {e}");
                    ("502 Bad Gateway", "application/json", status_json_locked(&s))
                }
            }
        }
        ("POST", "/api/raw") => {
            let board = match qget(query, "board").as_deref() {
                Some("head") => ControllerId::Head,
                Some("gantry") => ControllerId::Gantry,
                _ => {
                    return (
                        "400 Bad Request",
                        "application/json",
                        r#"{"error":"board must be gantry or head"}"#.into(),
                    )
                }
            };
            let payload = qget(query, "payload").unwrap_or_default();
            // Printable ASCII only, and short. Everything this protocol says is an ASCII
            // word of a few characters; anything else is a typo or an encoding accident,
            // and a board that is handed one does something nobody chose.
            if payload.is_empty()
                || payload.len() > 32
                || !payload.bytes().all(|b| (0x21..0x7f).contains(&b))
            {
                return (
                    "400 Bad Request",
                    "application/json",
                    r#"{"error":"payload must be 1..32 printable ASCII characters, no spaces"}"#
                        .into(),
                );
            }
            let mut s = state.lock().unwrap();
            if !s.armed {
                s.last = format!(
                    "DRY RUN — would send {payload:?} to the {} · nothing was sent.",
                    board.describe()
                );
                return ("200 OK", "application/json", status_json_locked(&s));
            }
            match s.link.send_raw(board, payload.as_bytes()) {
                Ok(()) => {
                    s.last = format!("sent RAW {payload:?} to the {}", board.describe());
                    ("200 OK", "application/json", status_json_locked(&s))
                }
                Err(e) => {
                    s.last = format!("RAW send failed: {e}");
                    ("502 Bad Gateway", "application/json", status_json_locked(&s))
                }
            }
        }
        ("POST", "/api/measure") => {
            let commanded: f64 =
                qget(query, "commanded").and_then(|v| v.parse().ok()).unwrap_or(0.0);
            let measured: f64 = qget(query, "measured").and_then(|v| v.parse().ok()).unwrap_or(0.0);
            if commanded.abs() < 0.01 {
                return (
                    "400 Bad Request",
                    "application/json",
                    r#"{"error":"commanded distance must be non-zero"}"#.into(),
                );
            }
            let configured = f64::from(UNITS_PER_MM);
            // The board was told commanded x configured pulses. If the head actually
            // travelled `measured`, the true pulses per millimetre is that many pulses
            // divided by the distance they produced.
            let implied = (commanded * configured) / measured;
            let error_pct = (measured - commanded) / commanded * 100.0;
            let verdict = if measured.abs() < 0.01 {
                "no movement measured — nothing is confirmed"
            } else if error_pct.abs() <= 0.5 {
                "agrees with the configured scale"
            } else if error_pct.abs() <= 2.0 {
                "close, but outside 0.5% — repeat before trusting it"
            } else {
                "DISAGREES with the configured scale — do not command a lift"
            };
            (
                "200 OK",
                "application/json",
                format!(
                    r#"{{"commanded_mm":{commanded},"measured_mm":{measured},"configured_pulses_per_mm":{configured},"implied_pulses_per_mm":{implied:.4},"error_pct":{error_pct:.3},"verdict":"{verdict}"}}"#
                ),
            )
        }
        ("POST", "/api/jog") => {
            let axis = match qget(query, "axis").as_deref() {
                Some("x") => Axis::X,
                Some("y") => Axis::Y,
                _ => {
                    return (
                        "400 Bad Request",
                        "application/json",
                        r#"{"error":"axis must be x or y"}"#.into(),
                    )
                }
            };
            let mm: f64 = qget(query, "mm").and_then(|v| v.parse().ok()).unwrap_or(0.0);
            if mm.abs() > MAX_JOG_MM {
                return (
                    "400 Bad Request",
                    "application/json",
                    format!(r#"{{"error":"jog {mm} exceeds {MAX_JOG_MM} mm limit"}}"#),
                );
            }
            do_jog(state, axis, mm)
        }
        ("POST", "/api/home") => {
            let (dx, dy) = {
                let s = state.lock().unwrap();
                (-s.x, -s.y)
            };
            if dx.abs() > 0.005 {
                let _ = do_jog(state, Axis::X, dx);
            }
            if dy.abs() > 0.005 {
                let _ = do_jog(state, Axis::Y, dy);
            }
            {
                let mut s = state.lock().unwrap();
                s.x = 0.0;
                s.y = 0.0;
                s.last = "homed → 0, 0".into();
            }
            ("200 OK", "application/json", status_json(state))
        }
        // --- Head (12 Z lifts, 12 rotations, 24 valves) ---
        //
        // The pages' head controls, which were 404s until now. Z is in motor
        // steps (i64), never mm. Positive Z steps are refused outright (the
        // admin API's `lift_settled` rule): Code00 relative/absolute is
        // unproven on the host (truth test 3), and a positive step under the
        // wrong reading drives a nozzle UP into its mechanical stop. A retract
        // is 102w (sequence `z_zero`), never a positive step.
        ("POST", "/api/head/z") => {
            let nozzle = qget(query, "nozzle").and_then(|v| v.parse::<u8>().ok());
            let steps = qget(query, "steps").and_then(|v| v.parse::<i64>().ok());
            let (Some(nozzle), Some(steps)) = (nozzle, steps) else {
                return (
                    "400 Bad Request",
                    "application/json",
                    r#"{"error":"nozzle (1..12) and steps are required"}"#.into(),
                );
            };
            let Some(nozzle) = NozzleIndex::new(nozzle) else {
                return (
                    "400 Bad Request",
                    "application/json",
                    r#"{"error":"nozzle out of 1..=12"}"#.into(),
                );
            };
            if steps > 0 {
                return (
                    "400 Bad Request",
                    "application/json",
                    r#"{"error":"positive Z steps refused: Code00 relative/absolute is unproven — retract via 102w (sequence z_zero) instead"}"#.into(),
                );
            }
            let payload = encode_head(HeadMode::Code00, HeadTarget::Lift(nozzle), steps);
            send_when_armed(
                state,
                ControllerId::Head,
                &payload,
                " (Code00 absolute vs relative unproven — host test 3)",
                |_| {},
            )
        }
        ("POST", "/api/head/r") => {
            let nozzle = qget(query, "nozzle").and_then(|v| v.parse::<u8>().ok());
            let steps = qget(query, "steps").and_then(|v| v.parse::<i64>().ok());
            let (Some(nozzle), Some(steps)) = (nozzle, steps) else {
                return (
                    "400 Bad Request",
                    "application/json",
                    r#"{"error":"nozzle (1..12) and steps are required"}"#.into(),
                );
            };
            let Some(nozzle) = NozzleIndex::new(nozzle) else {
                return (
                    "400 Bad Request",
                    "application/json",
                    r#"{"error":"nozzle out of 1..=12"}"#.into(),
                );
            };
            // Rotation steps are signed (direction), not a Z lift: no positive
            // refusal applies here.
            let payload = encode_head(HeadMode::Code00, HeadTarget::Rotation(nozzle), steps);
            send_when_armed(
                state,
                ControllerId::Head,
                &payload,
                " (Code00 absolute vs relative unproven — host test 3)",
                |_| {},
            )
        }
        ("POST", "/api/nozzle/rotate-deg") => {
            let nozzle = qget(query, "nozzle").and_then(|v| v.parse::<u8>().ok());
            let deg: Option<f64> = qget(query, "deg").and_then(|v| v.parse().ok());
            let scale: Option<f64> = qget(query, "steps_per_deg").and_then(|v| v.parse().ok());
            let (Some(nozzle), Some(deg)) = (nozzle, deg) else {
                return (
                    "400 Bad Request",
                    "application/json",
                    r#"{"error":"nozzle (1..12) and deg are required"}"#.into(),
                );
            };
            let Some(nozzle) = NozzleIndex::new(nozzle) else {
                return (
                    "400 Bad Request",
                    "application/json",
                    r#"{"error":"nozzle out of 1..=12"}"#.into(),
                );
            };
            // There is NO measured R scale on this machine: the degrees-to-steps
            // scale lives in the vendor's runtime configuration, not in its
            // binary, and no value has ever been measured here. The operator
            // supplies the scale they measured; without it the request is
            // refused rather than guessed.
            let Some(scale) = scale.filter(|s| s.is_finite() && *s > 0.0) else {
                return (
                    "400 Bad Request",
                    "application/json",
                    r#"{"error":"steps_per_deg is required: no measured rotation scale exists on this machine — pass the host-measured steps per degree"}"#.into(),
                );
            };
            if !deg.is_finite() || deg.abs() > 360.0 {
                return (
                    "400 Bad Request",
                    "application/json",
                    r#"{"error":"deg must be finite and within ±360"}"#.into(),
                );
            }
            let steps_f = deg * scale;
            if !steps_f.is_finite() || steps_f.abs() >= 9.0e18 {
                return (
                    "400 Bad Request",
                    "application/json",
                    r#"{"error":"deg × steps_per_deg does not fit a step count"}"#.into(),
                );
            }
            let steps = steps_f.round() as i64;
            let payload = encode_head(HeadMode::Code00, HeadTarget::Rotation(nozzle), steps);
            send_when_armed(
                state,
                ControllerId::Head,
                &payload,
                &format!(" ({deg}° × {scale} steps/deg; Code00 absolute vs relative unproven — host test 3)"),
                |_| {},
            )
        }
        ("POST", "/api/head/valve") => {
            let nozzle = qget(query, "nozzle").and_then(|v| v.parse::<u8>().ok());
            let valve_type = qget(query, "type");
            let valve_state = qget(query, "state").and_then(|v| v.parse::<u8>().ok());
            let (Some(nozzle), Some(valve_type), Some(valve_state)) =
                (nozzle, valve_type, valve_state)
            else {
                return (
                    "400 Bad Request",
                    "application/json",
                    r#"{"error":"nozzle (1..12), type (vacuum|blow) and state (0|1) are required"}"#.into(),
                );
            };
            let Some(nozzle) = NozzleIndex::new(nozzle) else {
                return (
                    "400 Bad Request",
                    "application/json",
                    r#"{"error":"nozzle out of 1..=12"}"#.into(),
                );
            };
            let (bank, open) = match (valve_type.as_str(), valve_state) {
                ("vacuum", 1) => (ValveBankId::Vacuum, true),
                ("vacuum", 0) => (ValveBankId::Vacuum, false),
                ("blow", 0) => (ValveBankId::Blow, false),
                // A blow valve held open is not a state the vendor ever
                // commands: blow is a pulse (see /api/head/purge), not a
                // steady state.
                ("blow", 1) => {
                    return (
                        "400 Bad Request",
                        "application/json",
                        r#"{"error":"blow cannot be held open: blow is a pulse, not a steady state — use /api/head/purge"}"#.into(),
                    );
                }
                _ => {
                    return (
                        "400 Bad Request",
                        "application/json",
                        r#"{"error":"type must be vacuum|blow and state 0|1"}"#.into(),
                    );
                }
            };
            let signal = if open { ValveSignal::OPEN } else { ValveSignal::CLOSED };
            let valve = HeadValve::new(bank, nozzle);
            let payload = encode_head_valve(valve, signal);
            let idx = valve.wire_index() as usize - 1;
            send_when_armed(state, ControllerId::Head, &payload, "", move |s| {
                // `idx` is a wire index 1..=24 minus one, so always in range;
                // `get_mut` keeps the workspace's no-indexing lint happy.
                if let Some(v) = s.valves.get_mut(idx) {
                    *v = open;
                }
            })
        }
        ("POST", "/api/head/purge") => {
            let nozzle = qget(query, "nozzle").and_then(|v| v.parse::<u8>().ok());
            let ms: i64 = qget(query, "ms").and_then(|v| v.parse().ok()).unwrap_or(120);
            let Some(nozzle) = nozzle.and_then(NozzleIndex::new) else {
                return (
                    "400 Bad Request",
                    "application/json",
                    r#"{"error":"nozzle (1..12) is required"}"#.into(),
                );
            };
            // The admin API caps blow at 250 ms (PlacementSettings); the
            // console honours the same bound.
            if !(1..=250).contains(&ms) {
                return (
                    "400 Bad Request",
                    "application/json",
                    r#"{"error":"ms must be 1..=250"}"#.into(),
                );
            }
            let steps = blow_sequence(nozzle, Duration::from_millis(ms as u64));
            send_sequence_armed(
                state,
                &steps,
                &format!("purge nozzle {} ({} ms blow)", nozzle.get(), ms),
                |_| {},
            )
        }
        ("POST", "/api/head/all-valves") => {
            let (bank, open) = match qget(query, "action").as_deref() {
                Some("vacuum_on") => (ValveBankId::Vacuum, true),
                Some("vacuum_off") => (ValveBankId::Vacuum, false),
                Some("blow_off") => (ValveBankId::Blow, false),
                // There is no blow_on: blow is a pulse, not a steady state.
                Some("blow_on") => {
                    return (
                        "400 Bad Request",
                        "application/json",
                        r#"{"error":"blow cannot be held open: blow is a pulse — use /api/head/purge per nozzle"}"#.into(),
                    );
                }
                _ => {
                    return (
                        "400 Bad Request",
                        "application/json",
                        r#"{"error":"action must be vacuum_on|vacuum_off|blow_off"}"#.into(),
                    );
                }
            };
            let steps: Vec<SequenceStep> = (1..=NOZZLE_COUNT)
                .filter_map(NozzleIndex::new)
                .map(|nozzle| {
                    let valve = HeadValve::new(bank, nozzle);
                    let signal = if open { ValveSignal::OPEN } else { ValveSignal::CLOSED };
                    let payload =
                        String::from_utf8_lossy(&encode_head_valve(valve, signal)).into_owned();
                    SequenceStep {
                        controller: ControllerId::Head,
                        payload,
                        what: "head valve",
                        pause: Duration::ZERO,
                    }
                })
                .collect();
            let bank_name = if bank == ValveBankId::Vacuum { "vacuum" } else { "blow" };
            let base = if bank == ValveBankId::Vacuum { 0 } else { 12 };
            let what = format!("all {bank_name} valves {}", if open { "open" } else { "closed" });
            send_sequence_armed(state, &steps, &what, move |s| {
                for i in 0..12 {
                    if let Some(v) = s.valves.get_mut(base + i) {
                        *v = open;
                    }
                }
            })
        }
        // --- Peripherals (gantry board :1000) ---
        ("POST", "/api/pump") => {
            let state_param = qget(query, "state").and_then(|v| v.parse::<u8>().ok());
            let Some(state_param) = state_param else {
                return (
                    "400 Bad Request",
                    "application/json",
                    r#"{"error":"state (0|1) is required"}"#.into(),
                );
            };
            let on = match state_param {
                1 => true,
                0 => false,
                _ => {
                    return (
                        "400 Bad Request",
                        "application/json",
                        r#"{"error":"state must be 0|1"}"#.into(),
                    );
                }
            };
            // Pneumatics are active-low: `k` = ON. 10188k = pump ON,
            // 10188q = pump OFF (udp-protocol.md §10.36).
            let payload = if on { "10188k" } else { "10188q" };
            send_when_armed(state, ControllerId::Gantry, payload.as_bytes(), "", move |s| {
                s.pump = on;
            })
        }
        ("POST", "/api/conveyor") => {
            let dir = qget(query, "dir");
            let payload = match dir.as_deref() {
                Some("in") => CONVEYOR_BOARD_IN,
                Some("out") => CONVEYOR_BOARD_OUT,
                _ => {
                    return (
                        "400 Bad Request",
                        "application/json",
                        r#"{"error":"dir must be in|out"}"#.into(),
                    );
                }
            };
            send_when_armed(state, ControllerId::Gantry, payload.as_bytes(), "", |_| {})
        }
        ("POST", "/api/clamp") => {
            // The clamp cylinder's polarity is NOT established: the vendor
            // sends the literal pair `10182k` then `10182q` and the docs
            // record it uninterpreted (see `CONVEYOR_CLAMP_CYLINDER`) —
            // guessing which one clamps would put a wrong note on an actuator
            // that closes on whatever is between its jaws. So this route
            // alternates the pair and reports only which datagram was sent;
            // `clamp` in /api/status means "the last clamp datagram was
            // 10182k", not "the clamp is closed".
            let (armed, link, next_is_k) = {
                let s = state.lock().unwrap();
                (s.armed, Arc::clone(&s.link), !s.clamp)
            };
            let payload =
                if next_is_k { CONVEYOR_CLAMP_CYLINDER[0] } else { CONVEYOR_CLAMP_CYLINDER[1] };
            if !armed {
                let mut s = state.lock().unwrap();
                s.last = format!(
                    "DRY RUN — would send {payload} (clamp cylinder) · nothing was sent. Tick the acknowledgement and press ARM to move the machine."
                );
                return ("200 OK", "application/json", status_json_locked(&s));
            }
            match link.send_raw(ControllerId::Gantry, payload.as_bytes()) {
                Ok(()) => {
                    let mut s = state.lock().unwrap();
                    s.clamp = next_is_k;
                    s.last = format!(
                        "sent {payload} (clamp cylinder — which of k/q clamps is not established; see the route docs)"
                    );
                    ("200 OK", "application/json", status_json_locked(&s))
                }
                Err(e) => {
                    let mut s = state.lock().unwrap();
                    s.last = format!("{payload} send failed: {e}");
                    ("502 Bad Gateway", "application/json", status_json_locked(&s))
                }
            }
        }
        ("POST", "/api/rail") => {
            let delta: Option<f64> = qget(query, "delta_mm").and_then(|v| v.parse().ok());
            let Some(delta) = delta else {
                return (
                    "400 Bad Request",
                    "application/json",
                    r#"{"error":"delta_mm is required"}"#.into(),
                );
            };
            let Some(payload) = encode_rail_width_delta_mm(delta) else {
                return (
                    "400 Bad Request",
                    "application/json",
                    r#"{"error":"delta_mm must be finite and non-zero after rounding to rail pulses"}"#.into(),
                );
            };
            send_when_armed(state, ControllerId::Gantry, &payload, "", |_| {})
        }
        ("POST", "/api/feeder/advance") => {
            let id = qget(query, "id").and_then(|v| v.parse::<u8>().ok());
            let interval: i64 = qget(query, "interval").and_then(|v| v.parse().ok()).unwrap_or(80);
            let Some(id) = id.and_then(FeederIndex::new) else {
                return (
                    "400 Bad Request",
                    "application/json",
                    r#"{"error":"id (1..80) is required"}"#.into(),
                );
            };
            if !(1..=10_000).contains(&interval) {
                return (
                    "400 Bad Request",
                    "application/json",
                    r#"{"error":"interval must be 1..=10000 ms"}"#.into(),
                );
            }
            let Some(steps) = feeder_advance_sequence(
                FeederKind::Pneumatic,
                id,
                Duration::from_millis(interval as u64),
            ) else {
                return (
                    "400 Bad Request",
                    "application/json",
                    r#"{"error":"feeder advance refused for this feeder kind"}"#.into(),
                );
            };
            send_sequence_armed(
                state,
                &steps,
                &format!("feeder {} advance ({} ms dwell)", id.get(), interval),
                |_| {},
            )
        }
        // --- Absolute moves and datum ---
        ("POST", "/api/moveto") => {
            let x: f64 = qget(query, "x").and_then(|v| v.parse().ok()).unwrap_or(0.0);
            let y: f64 = qget(query, "y").and_then(|v| v.parse().ok()).unwrap_or(0.0);
            let (here_x, here_y) = here_xy(state);
            let dx = x - here_x;
            let dy = y - here_y;
            if dx.abs() > 0.005 {
                let _ = do_jog(state, Axis::X, dx);
            }
            if dy.abs() > 0.005 {
                let _ = do_jog(state, Axis::Y, dy);
            }
            let mut s = state.lock().unwrap();
            // `do_jog` already wrote the refusal or the send into `last`
            // when a move was refused or failed; only overwrite it when the
            // gantry actually got there.
            if (s.x - x).abs() <= 0.005 && (s.y - y).abs() <= 0.005 {
                s.last = format!("moveto {x:.2}, {y:.2} (from {here_x:.2}, {here_y:.2})");
            }
            ("200 OK", "application/json", status_json_locked(&s))
        }
        ("POST", "/api/set-datum") => {
            let mut s = state.lock().unwrap();
            // The datum is this console's tracked position only: the boards
            // carry no datum command, and the vendor origin is the machine
            // origin (no frame offset). Resetting the accumulator declares the
            // current physical position the new (0, 0).
            s.x = 0.0;
            s.y = 0.0;
            s.last = "datum set: current position is now 0, 0 (this console's tracked position only — the boards carry no datum)"
                .into();
            ("200 OK", "application/json", status_json_locked(&s))
        }
        // --- Camera-service proxy (JSON only) ---
        //
        // The admin, calibration, autofocus, camera-light and vision calls
        // live in camera-service :8082. The pages are same-origin with this
        // console, so they call the relative paths here and the console
        // forwards them server-side — the browser never fetches :8082
        // cross-origin. The MJPEG streams and snapshots are NOT proxied (the
        // pages load them as absolute :8082 `<img>` sources, which need no
        // CORS), and neither is /admin (camera-service serves it directly).
        _ if path.starts_with("/api/admin/")
            || path.starts_with("/api/calibration/")
            || path.starts_with("/api/camera/")
            || path.starts_with("/api/vision/") =>
        {
            proxy_to_camera_service(method, path, query, body, content_type)
        }
        _ => ("404 Not Found", "application/json", r#"{"error":"not found"}"#.into()),
    }
}

/// Where the gantry actually is, preferring what the board says over what
/// this console has commanded — the same rule `do_jog` uses for its envelope
/// check. Shared by `/api/moveto` (absolute moves are deltas from here).
fn here_xy(state: &Arc<Mutex<State>>) -> (f64, f64) {
    let s = state.lock().unwrap();
    let from_board = s.live.lock().ok().and_then(|l| l.last_rx.map(|_| (l.x_mm, l.y_mm)));
    from_board.unwrap_or((s.x, s.y))
}

/// The travel envelope this console will not command outside of.
///
/// ⚠ **This is the only travel check that exists.** Neither controller enforces one
/// (`SafetyResidual::NoControllerSideTravelLimit`), so nothing catches a mistake here.
///
/// The negative bounds are the machine's own, agreed by two independent sources: the
/// legacy report and line 8 of `贴片机运行参数.txt`. The positive bound is **provisional**
/// — the machine's documented positive travel is unknown, and its initial stop position is
/// +113.33 mm, which is already past this bound. So this refusal can be wrong in the
/// restrictive direction, and says so when it fires.
const fn envelope(axis: Axis) -> (f64, f64) {
    match axis {
        Axis::X => (LEGACY_X_LIMIT_MM, PROVISIONAL_POSITIVE_LIMIT_MM),
        Axis::Y => (LEGACY_Y_LIMIT_MM, PROVISIONAL_POSITIVE_LIMIT_MM),
        // Not commandable here at all; the bound is irrelevant but must be finite.
        Axis::Z | Axis::R => (0.0, 0.0),
    }
}

fn do_jog(state: &Arc<Mutex<State>>, axis: Axis, mm: f64) -> (&'static str, &'static str, String) {
    let cmd = String::from_utf8_lossy(&smt_link::udp::encode_jog(axis, mm)).into_owned();
    let mut s = state.lock().unwrap();

    // Where the gantry actually is, preferring what the board says over what this console
    // has commanded. A move is refused on the position, not on the step: +50 mm is fine
    // at -400 and off the end at 0.
    let here = {
        let from_board =
            s.live.lock().ok().and_then(|l| {
                l.last_rx.map(|_| if matches!(axis, Axis::Y) { l.y_mm } else { l.x_mm })
            });
        from_board.unwrap_or(if matches!(axis, Axis::Y) { s.y } else { s.x })
    };
    let (lo, hi) = envelope(axis);
    let target = here + mm;
    if target < lo || target > hi {
        s.last = format!(
            "REFUSED {cmd} · {} {here:+.2} mm {mm:+.2} = {target:+.2} mm, outside {lo:+.0} … \
             {hi:+.0}. Nothing was sent. (The upper bound is provisional — the machine's \
             positive travel is undocumented. Neither board enforces any limit, so this \
             check is the only one there is.)",
            axis.letter()
        );
        return ("200 OK", "application/json", status_json_locked(&s));
    }
    if s.armed {
        if let Err(e) = s.link.jog(axis, mm) {
            s.last = format!("send error: {e}");
            return ("502 Bad Gateway", "application/json", status_json_locked(&s));
        }
        // accumulate absolute position (jogs are relative)
        match axis {
            Axis::X => s.x += mm,
            Axis::Y => s.y += mm,
            // Z and R are on the head board and `jog` refuses them above, so this arm is
            // unreachable. It stays explicit rather than a catch-all: the head grammar is
            // known now, but a head position is per-nozzle and in steps, so whoever wires
            // `MachineLink::head_steps` in here is made to decide what it means to track.
            Axis::Z | Axis::R => {}
        }
        // No draining here. The board streams continuously, so a read loop under this
        // lock never runs out of datagrams and holds it for its whole timeout -- which
        // made every status poll queue behind every jog and the console look dead. A
        // dedicated thread owns receiving; this path sends and returns.
        s.last = format!("sent {cmd} ({})", dir(axis, mm));
    } else {
        // ⚠ This message is the one an operator reads at the exact moment they are
        // wondering why nothing moved, so it has to name the control that fixes it.
        // It used to say "re-run server with --arm", which stopped being true when
        // arming moved into the browser — and a wrong instruction here reads as a
        // broken console.
        s.last = format!(
            "DRY RUN — would send {cmd} ({}) · nothing was sent. \
             Tick the acknowledgement and press ARM to move the machine.",
            dir(axis, mm)
        );
    }
    ("200 OK", "application/json", status_json_locked(&s))
}

fn dir(axis: Axis, mm: f64) -> &'static str {
    match (axis, mm >= 0.0) {
        (Axis::X, true) => "right",
        (Axis::X, false) => "left",
        (Axis::Y, true) => "back",
        (Axis::Y, false) => "front",
        _ => "",
    }
}

/// The facts the operator needs and cannot see from the room: which board owns what, what
/// is calibrated and what is merely read, and which residuals are standing.
fn machine_json(state: &Arc<Mutex<State>>) -> String {
    let s = state.lock().unwrap();
    let pe = PulseEquivalents::as_read();
    let (sx, sy, sz, sr) = match &pe {
        Ok(p) => (p.x.value(), p.y.value(), p.z.value(), p.rotation.value()),
        Err(_) => (0.0, 0.0, 0.0, 0.0),
    };
    let residuals: Vec<String> = SafetyResidual::AS_BUILT
        .iter()
        .map(|r| format!(r#"{{"name":"{r:?}","detail":{}}}"#, json_str(r.describe())))
        .collect();
    format!(
        r#"{{"boards":[{{"id":"gantry","vendor":{},"bus":{},"addr":"{}:{}","owns":{}}},{{"id":"head","vendor":{},"bus":{},"addr":"{}:{}","owns":{}}}],"nozzles":{},"scales":[{{"axis":"X","pulses_per_mm":{sx},"confidence":"confirmed against a live capture"}},{{"axis":"Y","pulses_per_mm":{sy},"confidence":"read only"}},{{"axis":"Z lift","pulses_per_mm":{sz},"confidence":"read only — no check of any kind"}},{{"axis":"rotation","pulses_per_deg":{sr:.4},"confidence":"self-consistent (90deg to 1600 pulses), not measured"}}],"residuals":[{}]}}"#,
        json_str(ControllerId::Gantry.vendor_name()),
        json_str(ControllerId::Gantry.bus_name()),
        s.ip,
        ControllerId::Gantry.command_port(),
        json_str(ControllerId::Gantry.describe()),
        json_str(ControllerId::Head.vendor_name()),
        json_str(ControllerId::Head.bus_name()),
        s.head_ip,
        ControllerId::Head.command_port(),
        json_str(ControllerId::Head.describe()),
        NOZZLE_COUNT,
        residuals.join(",")
    )
}

fn status_json(state: &Arc<Mutex<State>>) -> String {
    let s = state.lock().unwrap();
    status_json_locked(&s)
}
fn status_json_locked(s: &State) -> String {
    // (x, y, frames, age_ms) -- `None` means the board has never been heard from, which
    // is a different thing from "it is at zero" and must not be shown as a position.
    let board: (Option<f64>, Option<f64>, u64, Option<u128>) = match s.live.lock() {
        Ok(l) => match l.last_rx {
            Some(t) => (Some(l.x_mm), Some(l.y_mm), l.frames, Some(t.elapsed().as_millis())),
            None => (None, None, l.frames, None),
        },
        Err(_) => (None, None, 0, None),
    };
    let z_pulses = s.live.lock().ok().and_then(|l| l.z_pulses);
    let reset_ok_ms =
        s.live.lock().ok().and_then(|l| l.reset_complete).map(|t| t.elapsed().as_millis());
    let link_up = s.live.lock().ok().map_or_else(String::new, |l| {
        l.link_up
            .iter()
            .map(|(b, t)| format!(r#"{{"board":"{b:?}","age_ms":{}}}"#, t.elapsed().as_millis()))
            .collect::<Vec<_>>()
            .join(",")
    });
    let start_req_ms =
        s.live.lock().ok().and_then(|l| l.start_requested).map(|t| t.elapsed().as_millis());
    let limit = s.live.lock().ok().and_then(|l| l.limit_tripped.clone());
    let limit_ms = limit.as_ref().map(|(t, _)| t.elapsed().as_millis());
    let limit_word = limit.map(|(_, w)| w);
    let (zeroed, words, signals, watching_ms) = match s.live.lock() {
        Ok(l) => (
            l.z_zeroed.iter().map(u8::to_string).collect::<Vec<_>>().join(","),
            l.words.iter().map(|w| json_str(w)).collect::<Vec<_>>().join(","),
            l.signals
                .iter()
                .map(|(w, sig)| {
                    format!(
                        r#"{{"word":{},"count":{},"age_ms":{}}}"#,
                        json_str(w),
                        sig.count,
                        sig.last.elapsed().as_millis()
                    )
                })
                .collect::<Vec<_>>()
                .join(","),
            l.signals_since.map(|t| t.elapsed().as_millis()),
        ),
        Err(_) => (String::new(), String::new(), String::new(), None),
    };
    // Valve states as last commanded here (see `State::valves`): the pages'
    // valve toggles read these to decide the next state.
    let valves = s
        .valves
        .iter()
        .enumerate()
        .map(|(i, v)| {
            let bank = if i < 12 { 'v' } else { 'b' };
            let n = i % 12 + 1;
            format!(r#""{bank}_{n}":{v}"#)
        })
        .collect::<Vec<_>>()
        .join(",");
    format!(
        // Both boards are reported: an operator looking at this console needs to know
        // which gantry AND which head it is pointed at, because they are two machines
        // as far as the wire is concerned.
        r#"{{"armed":{},"armed_by":{},"ip":"{}","head_ip":"{}","x":{:.2},"y":{:.2},"board_x":{},"board_y":{},"telemetry_frames":{},"telemetry_age_ms":{},"z_zeroed":[{}],"words":[{}],"signals":[{}],"watching_ms":{},"reset_ok_ms":{},"link_up":[{}],"limit_ms":{},"limit_word":{},"start_req_ms":{},"z_pulses":{},"pump":{},"clamp":{},"valves":{{{}}},"last":{}}}"#,
        s.armed,
        json_str(s.armed_by),
        s.ip,
        s.head_ip,
        s.x,
        s.y,
        // The board's own position, which it streams continuously. This is the honest
        // number: the accumulator above only knows what THIS console commanded, and
        // drifts the moment anything else moves the gantry.
        board.0.map_or_else(|| "null".to_owned(), |v| format!("{v:.2}")),
        board.1.map_or_else(|| "null".to_owned(), |v| format!("{v:.2}")),
        board.2,
        board.3.map_or_else(|| "null".to_owned(), |ms| ms.to_string()),
        zeroed,
        words,
        signals,
        watching_ms.map_or_else(|| "null".to_owned(), |ms| ms.to_string()),
        reset_ok_ms.map_or_else(|| "null".to_owned(), |ms| ms.to_string()),
        link_up,
        limit_ms.map_or_else(|| "null".to_owned(), |ms| ms.to_string()),
        limit_word.as_deref().map_or_else(|| "null".to_owned(), json_str),
        start_req_ms.map_or_else(|| "null".to_owned(), |ms| ms.to_string()),
        z_pulses.map_or_else(|| "null".to_owned(), |v| v.to_string()),
        s.pump,
        s.clamp,
        valves,
        json_str(&s.last)
    )
}
fn json_str(s: &str) -> String {
    let mut out = String::with_capacity(s.len() + 2);
    out.push('"');
    for c in s.chars() {
        match c {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            _ => out.push(c),
        }
    }
    out.push('"');
    out
}

/// The original operator UI (`webui/`, present since the base commit), served
/// from the console on :8080 so the pages are same-origin with `/api/*`.
/// Compiled into the binary like the camera-service does for `/admin`, so the
/// host needs no runtime file path for them.
const STUDIO_HTML: &str = include_str!("../../../webui/index.html");
const OPERATOR_CONSOLE_HTML: &str = include_str!("../../../webui/operator-console.html");
const PLACEMENT_STUDIO_HTML: &str = include_str!("../../../webui/placement-studio.html");

const PAGE: &str = r##"<!doctype html><html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>SMT operator console</title>
<style>
:root{
  --bg:#0e1116; --panel:#161b22; --panel-2:#1c2230; --line:#2a3140;
  --ink:#e6edf3; --dim:#8b98a9; --accent:#4da3ff;
  --ok:#3fb950; --warn:#d29922; --bad:#f85149; --live:#f85149;
  --r:10px;
}
*{box-sizing:border-box}
body{margin:0;background:var(--bg);color:var(--ink);
  font:15px/1.5 ui-sans-serif,system-ui,-apple-system,"Segoe UI",Roboto,sans-serif}
.wrap{max-width:1040px;margin:0 auto;padding-block:20px;padding-left:16px;padding-right:16px}
h1{font-size:19px;margin:0;letter-spacing:.2px}
h2{font-size:13px;text-transform:uppercase;letter-spacing:.09em;color:var(--dim);
  margin:0 0 12px;font-weight:600}
.bar{display:flex;flex-wrap:wrap;gap:12px;align-items:center;justify-content:space-between;
  margin-bottom:18px}
.pills{display:flex;flex-wrap:wrap;gap:8px}
.pill{background:var(--panel);border:1px solid var(--line);border-radius:999px;
  padding:5px 12px;font-size:12.5px;color:var(--dim)}
.pill b{color:var(--ink);font-weight:600}
.grid{display:grid;gap:14px;grid-template-columns:repeat(auto-fit,minmax(300px,1fr))}
.card{background:var(--panel);border:1px solid var(--line);border-radius:var(--r);padding:16px}
.card.span{grid-column:1/-1}
button{font:inherit;color:var(--ink);background:var(--panel-2);border:1px solid var(--line);
  border-radius:8px;padding:12px 14px;cursor:pointer;min-height:48px}
button:hover:not(:disabled){border-color:var(--accent)}
button:disabled{opacity:.42;cursor:not-allowed}
button:focus-visible{outline:2px solid var(--accent);outline-offset:2px}
.stop{background:var(--bad);border-color:var(--bad);color:#fff;font-weight:700;
  font-size:16px;padding:14px 26px;letter-spacing:.04em}
.arm{width:100%;font-weight:700;font-size:16px}
.arm.on{background:var(--bad);border-color:var(--bad);color:#fff}
.arm.off{background:var(--ok);border-color:var(--ok);color:#06210c}
.pad{display:grid;grid-template-columns:repeat(3,1fr);gap:8px;max-width:300px;margin:0 auto}
.pad button{font-variant-numeric:tabular-nums}
.pad .sp{visibility:hidden}
.chips{display:flex;flex-wrap:wrap;gap:6px;margin-bottom:12px}
.chip{padding:7px 12px;font-size:13px;min-height:0}
.chip[aria-pressed=true]{background:var(--accent);border-color:var(--accent);color:#04121f;
  font-weight:600}
.read{font-variant-numeric:tabular-nums;font-size:26px;letter-spacing:.5px}
.read span{color:var(--dim);font-size:13px;letter-spacing:0}
table{width:100%;border-collapse:collapse;font-size:13.5px}
th,td{text-align:left;padding:7px 8px;border-bottom:1px solid var(--line);vertical-align:top}
th{color:var(--dim);font-weight:600;font-size:12px;text-transform:uppercase;letter-spacing:.06em}
td.num{font-variant-numeric:tabular-nums}
.b{display:inline-block;padding:2px 8px;border-radius:999px;font-size:11.5px;font-weight:600}
.b.ok{background:rgba(63,185,80,.16);color:var(--ok)}
.b.warn{background:rgba(210,153,34,.16);color:var(--warn)}
.b.bad{background:rgba(248,81,73,.16);color:var(--bad)}
.note{font-size:13px;color:var(--dim);margin-top:10px}
.note strong{color:var(--ink)}
.live{outline:3px solid var(--live);outline-offset:-3px}
label.ack{display:flex;gap:10px;align-items:flex-start;font-size:13.5px;color:var(--dim);
  margin-bottom:12px;cursor:pointer}
label.ack input{margin-top:3px;width:18px;height:18px;accent-color:var(--bad)}
.fa{direction:rtl;text-align:right;font-size:13px;color:var(--dim);margin-top:4px}
.log{background:#0b0e13;border:1px solid var(--line);border-radius:8px;padding:11px 12px;
  font:13px/1.5 ui-monospace,SFMono-Regular,Menlo,monospace;color:var(--dim);
  min-height:44px;overflow-x:auto;white-space:pre-wrap;word-break:break-word}
.row{display:flex;gap:8px;flex-wrap:wrap;align-items:flex-end}
.f{display:flex;flex-direction:column;gap:5px}
.f label{font-size:12px;color:var(--dim)}
input[type=number]{font:inherit;background:var(--panel-2);border:1px solid var(--line);
  color:var(--ink);border-radius:8px;padding:11px 12px;width:130px;
  font-variant-numeric:tabular-nums}
</style></head><body>
<div class="wrap" id="root">

<div class="bar">
  <div>
    <h1>SMT operator console</h1>
    <div class="pills" id="boards"></div>
    <div style="margin-top:6px;font-size:13px;color:var(--dim)">Pages: <a href="/">Studio</a> · <a href="/console">Operator Console</a> · <a href="/placement">Placement Studio</a> · this page is <a href="/classic">/classic</a></div>
  </div>
  <button class="stop" onclick="stop()">STOP</button>
</div>

<div class="grid">

  <div class="card" id="armcard">
    <h2>Arm</h2>
    <label class="ack">
      <input type="checkbox" id="ack">
      <span>I am at the machine right now, the envelope is clear, and my hand is on the
      E-stop.
      <div class="fa">من همین الان کنار دستگاهم، مسیر حرکت خالی است و دستم روی E-stop است.</div>
      </span>
    </label>
    <button class="arm off" id="armbtn" onclick="arm()">ARM — commands will move the machine</button>
    <div class="note" id="armnote"></div>
  </div>

  <div class="card">
    <h2>Gantry jog · X / Y</h2>
    <div class="chips" id="steps"></div>
    <div class="pad">
      <button class="sp"></button>
      <button onclick="jog('y',+1)">Y +</button>
      <button class="sp"></button>
      <button onclick="jog('x',-1)">X −</button>
      <button onclick="home()">Home</button>
      <button onclick="jog('x',+1)">X +</button>
      <button class="sp"></button>
      <button onclick="jog('y',-1)">Y −</button>
      <button class="sp"></button>
    </div>
    <div class="note">Travel is −660 … 0 mm in X and −430 … 0 mm in Y.
      <strong>Neither board enforces a limit</strong> — the only check is this console's.</div>
  </div>

  <div class="card">
    <h2>Gantry speed</h2>
    <div class="row">
      <div class="f"><label for="spd">Percent (1–100)</label>
        <input type="number" id="spd" value="20" min="1" max="100"></div>
      <button onclick="setSpeed()">Set</button>
    </div>
    <div class="note"><code>10&lt;percent&gt;f</code> to the gantry — the vendor's own
      <code>速度调节</code> box. ⚠ <strong>This is a percentage, not a speed.</strong> Tried
      on the machine 2026-09-13: at 100 % the gantry was faster and still slow, because
      100 % of a top speed of 50 is 50. The card below is the number that actually sets the
      ceiling.
      ⚠ Nothing here is assumed inert: this is a speed for motion that has no
      controller-side travel limit behind it.</div>
  </div>

  <div class="card">
    <h2>Gantry top speed — the number the percentage is a percentage of</h2>
    <div class="row">
      <div class="f"><label for="hsx">X · <code>71&lt;v&gt;S</code></label>
        <input type="number" id="hsx" value="50" min="1"></div>
      <button onclick="setHigh('x')">Set X</button>
      <div class="f"><label for="hsy">Y · <code>72&lt;v&gt;S</code></label>
        <input type="number" id="hsy" value="50" min="1"></div>
      <button onclick="setHigh('y')">Set Y</button>
    </div>
    <div class="note">This machine's configuration file holds <strong>50</strong> for X and Y
      <code>高速度</code>, against a homing speed of <strong>900</strong> on the same axes.
      <code>10&lt;pct&gt;f</code> is a percentage <em>of this</em> — which is why 100 % was
      still slow. Raise it in steps and watch the machine, not the number.
      <br>⚠ The unit is unknown and nothing clamps it: the vendor clamps the percentage at
      120 sites and this value at none. ⚠ The band→meaning mapping is read from the config
      file's line order and is <em>probable</em>, not confirmed. ⚠ Neither board enforces a
      travel limit, so this raises the speed at which a wrong target is pursued into a
      mechanical end stop.</div>
  </div>

  <div class="card">
    <h2>Position — reported by the board</h2>
    <div class="read" id="pos">—</div>
    <div class="note" id="posnote">The gantry streams its own position continuously, at
      rest as well as in motion, so this is what the <strong>board</strong> says rather than
      a count of what this console commanded.</div>
  </div>

  <div class="card span">
    <h2>Scale check — turns a read number into a measured one</h2>
    <div class="row">
      <div class="f"><label for="cmd">Commanded (mm)</label>
        <input type="number" id="cmd" value="50" step="0.01"></div>
      <div class="f"><label for="meas">Measured with a ruler (mm)</label>
        <input type="number" id="meas" step="0.01" placeholder="—"></div>
      <button onclick="measure()">Compare</button>
    </div>
    <div class="log" id="mout" style="margin-top:12px">Command a known distance, measure the
real travel, enter both. The telemetry agreeing only proves the board is self-consistent;
the ruler is what proves the scale.</div>
  </div>

  <div class="card">
    <h2>Head board · lifts, rotations, valves</h2>
    <div class="pad" style="max-width:none;grid-template-columns:1fr">
      <button disabled>Z lift — unavailable</button>
      <button disabled>Rotation — unavailable</button>
      <button disabled>Vacuum / purge — unavailable</button>
    </div>
    <div class="note">Not because the grammar is unknown — it is. Because there is no single
      Z or R axis (<b id="nz">12</b> of each, one per nozzle) and the wire value is motor
      <strong>steps</strong>, whose scale is read from the machine's config and never
      measured. A guessed lift scale is the nozzle driven into the board.</div>
  </div>

  <div class="card span">
    <h2>Calibration confidence</h2>
    <table id="scales"><thead><tr><th>Axis</th><th>Scale</th><th>Evidence</th></tr></thead>
    <tbody></tbody></table>
  </div>

  <div class="card span">
    <h2>What the board is saying</h2>
    <div class="read" id="startreq" style="margin-bottom:10px">Start requested (<code>KK</code>) — never</div>
    <div class="read" id="limit" style="margin-bottom:10px">Limit — none reported</div>
    <div class="read" id="linkup" style="margin-bottom:10px">Link — no board has announced itself</div>
    <div class="read" id="resetok" style="margin-bottom:10px"><code>p</code> — never heard</div>
    <div class="read" id="zpos" style="margin-bottom:10px">Z —</div>
    <div id="zgrid" style="display:flex;flex-wrap:wrap;gap:6px;margin-bottom:10px"></div>
    <div class="log" id="words">—</div>
    <div class="note">⚠ <strong><code>KK</code> is the board asking to <em>start placing</em></strong>
      — the only inbound message that is a command rather than a report. In the vendor's
      software it runs the whole <code>手动启动</code> sequence. This console shows it and
      does nothing else: a datagram from a board must not be able to start this machine with
      nobody in the loop. If that line ever lights up, something on the machine asked for a
      production run.</div>
    <div class="note"><strong>The board reports hardware limits.</strong>
      <code>x+</code> / <code>x-</code> / <code>y+</code> / <code>y-</code> name which end of
      which axis tripped, and <code>jt</code> is the feeder bounce protection. The vendor
      answers all five by sending <code>106r</code> to both boards, and so does the STOP
      button here.
      <br>⚠ <strong>This does not mean a board enforces a limit.</strong> The board
      <em>reports</em>; the host is what stops. Whether either board also stops itself is
      unknown, so the chain runs board → network → host alive → host parses → host sends
      <code>106r</code> over two separate links. Five links where a wired limit input would
      be one.
      <br>⚠ <strong>Reset complete has two words</strong>, <code>ok</code> and <code>p</code>;
      both reach the same block in the vendor's receiver. <code>OK</code> in capitals is
      something else entirely — the link handshake.</div>
    <div class="note">⚠ <strong><code>ok</code> is not a completed reset — it is the gantry
      announcing itself on the link</strong>, and <code>OK</code> is the head doing the same.
      They arrive unprompted when a board connects. Until 2026-09-13 this console decoded
      <code>ok</code> as reset-complete, which would have reported a successful reset at the
      moment of connection. <strong><code>p</code></strong> is the word that means the reset
      finished.
      <br>⚠ <strong>And which token actually answers <code>101w</code> is not established.</strong>
      <code>p</code> is the only one that clears the vendor's in-flight flag on a normal path,
      which is why it is watched — but nothing in the IL shows <code>101w</code> being
      answered by it. <code>102w</code> is answered by <code>z1</code>…<code>z12</code>, and
      <code>101w</code> is only <em>inferred</em> to home the same twelve axes, so it may
      answer the same way. Watch all three lines here — the <code>z</code> chips above, this
      one, and Link — rather than trusting one label.
      <br><code>ok</code> also carries the gantry parameter push in the vendor's software —
      the parameters go out when the board that owns them announces itself, which is why they
      arrive before any homing. This console does not send them automatically; that is the
      <strong>ok-handshake push</strong> button.</div>
    <div class="note"><strong>What to expect in the log.</strong>
      The vendor's software will not accept another command until it arrives — it clears the
      "a command is in flight" and "the head is resetting" flags that gate every button.
      ⚠ Ours never waited for it: until 2026-09-13 it was one of the 24 undecoded words.
      If you command a reset and this line stays "never heard", the board is not reporting
      completion, and that is a fact about the board rather than about either program.
      ⚠ <code>OK</code> in capitals is a <em>different</em> message and is not this one.</div>
    <div class="note">The twelve chips are the per-nozzle <code>z1</code>…<code>z12</code>
      "Z reached zero" messages — the <strong>only</strong> homing-progress signal this
      machine gives. Below them are the other words the boards send; 24 of the 36 have no
      decoded meaning yet and are shown raw rather than dropped.</div>
  </div>

  <div class="card span">
    <h2>Signal log — how a sensor gets mapped without moving anything</h2>
    <div class="row">
      <button onclick="clearSignals()">Clear and start watching</button>
      <span class="note" id="watching" style="align-self:center">not watching yet</span>
    </div>
    <table id="sigs"><thead><tr><th>Word</th><th>Count</th><th>Last heard</th></tr></thead>
    <tbody></tbody></table>
    <div class="note"><strong>This sends nothing</strong>, so it works disarmed, and it is
      the whole method: press Clear, block <em>one</em> sensor with your hand, and read
      which counter moved. That word is that sensor.
      <br>The machine has four board sensors — one before the entry, two after it, one on
      the exit conveyor (owner, 2026-09-13) — and not one of them is among the twelve
      decoded words. The same trick maps the vacuum switch: clear, cover the nozzle, read.
      <br>⚠ The gantry streams position at ~48 Hz whether or not anything moves, so a
      counter that climbs on its own is the board talking, not your hand. Compare against a
      run where you touch nothing before believing a mapping.</div>
  </div>

  <div class="card span">
    <h2>Startup sequences — the vendor's own buttons</h2>
    <div class="row">
      <button onclick="seq('handshake_push','THE ok-HANDSHAKE PUSH\n\nThe gantry parameter set the vendor sends whenever the board says ok — and this software has never sent it.\n\nIt includes 51S/52S, the INITIAL STOP POSITION, and the homing speeds. A gantry that homes and does not know where to stop is what its absence produces.\n\nThese are the same frames as the parameter upload. Nothing here is assumed inert, and 10666r and 10187k have no decoded meaning at all.\n\nAre you at the machine with a hand on the E-stop?')">ok-handshake push (gantry)</button>
      <button onclick="seq('parameters','保存设置 — UPLOAD PARAMETERS (20 of 23)\n\nWARNING: on 2026-09-12 the FULL upload drove the nozzles down more than 15 mm and they were still descending. The three Z-reset frames are now withheld.\n\nThe remaining twenty are NOT proven harmless — only not implicated. Anything here can turn out to be a command rather than a parameter.\n\nAre you at the machine with a hand on the E-stop?')">保存设置 Upload parameters (20/23)</button>
      <button onclick="seq('reset','复位 RESET\n\nThis turns the VACUUM PUMP ON, switches twelve outputs on, and then sends the command believed to home the head — twelve Z axes driven toward their limits.\n\nNo controller enforces a travel limit and the board sends no completion signal.\n\nIt also DISCARDS THE PLACE IN THE JOB: the vendor clears its program row pointer here, so a reset is a restart from the top, not a pause.\n\nAre you at the machine with a hand on the E-stop?')">复位 Reset (head)</button>
      <button onclick="seq('z_zero','Z轴回零\n\nReturns the twelve Z axes to zero. One datagram, 102w.\n\nAre you at the machine with a hand on the E-stop?')">Z axes to zero</button>
      <button onclick="seq('xy_home','XY轴回零\n\nHomes the gantry. The vendor requires the head to be reset and all twelve Z axes at their origin FIRST.\n\nAre you at the machine with a hand on the E-stop?')">XY home</button>
    </div>
    <div class="note">⚠ <strong>On 2026-09-12 the full parameter upload moved the machine
      — the nozzles descended more than 15 mm and kept going.</strong> It had been described
      here as not moving anything. The three Z-reset frames are withheld now and the other
      twenty are offered only as not-implicated, not as safe. ⚠ <strong>This note used to say the boards keep their
      parameters across power cycles, because the vendor's startup sends nothing.</strong>
      The startup really does send nothing — but the vendor pushes the whole gantry set
      <em>when the board says</em> <code>ok</code>, which nobody had looked for
      (<code>docs/udp-protocol.md</code> §10.37). The <strong>ok-handshake push</strong>
      button beside this one is that sequence, and its absence is the leading explanation
      for a gantry that homes and does not stop where it should. The <em>head</em> board
      still must persist: no <code>p</code> frame is sent on that path. Read out of the vendor application's own IL, step for step
      (<code>docs/udp-protocol.md</code> §10.18). ⚠ The payloads are decoded; the board's
      <em>response</em> to them is inferred from where the vendor put the button, not
      proven. Reset is very likely what a freshly powered machine needs before X/Y will
      move — the vendor's own XY-home refuses until the head has been reset.</div>
  </div>

  <div class="card span">
    <h2>Send a known command</h2>
    <div class="row">
      <div class="f"><label for="rb">Board</label>
        <select id="rb" style="font:inherit;background:var(--panel-2);border:1px solid var(--line);color:var(--ink);border-radius:8px;padding:11px 12px;min-height:48px">
          <option value="gantry">gantry · 下主板 · xy · :1000</option>
          <option value="head">head · 上主板 · za · :2000</option>
        </select></div>
      <div class="f"><label for="rp">Datagram (ASCII)</label>
        <input type="text" id="rp" placeholder="e.g. 00-500x" spellcheck="false"
          style="font:inherit;background:var(--panel-2);border:1px solid var(--line);color:var(--ink);border-radius:8px;padding:11px 12px;width:220px;font-family:ui-monospace,monospace"></div>
      <button onclick="raw()">Send</button>
    </div>
    <div class="note">For a command whose meaning is <strong>known</strong> — read off a
      capture or the vendor's own code. It is sent exactly as typed and nothing here checks
      what it does: no travel check, no board check, no undo. ⚠ The head board drives the
      nozzle into the work and the feeders. If you are not sure what a datagram means, that
      is the reason not to send it.</div>
  </div>

  <div class="card span">
    <h2>Last action</h2>
    <div class="log" id="last">—</div>
  </div>

  <div class="card span">
    <h2>Standing safety residuals</h2>
    <table id="res"><tbody></tbody></table>
    <div class="note">The E-stop is fitted and works — it cuts the motor power path. This
      console can neither see it nor trigger it. <strong>It needs a person.</strong> With two
      boards, it is also the only thing that stops both: STOP above reaches the gantry only.</div>
  </div>

</div>
</div>
<script>
let step = 1, armed = false;
const STEPS = [0.1, 1, 5, 10, 50];

function chips(){
  document.getElementById('steps').innerHTML = STEPS.map(v =>
    `<button class="chip" aria-pressed="${v===step}" onclick="setStep(${v})">${v} mm</button>`
  ).join('');
}
function setStep(v){ step = v; chips(); }

async function api(path){
  const r = await fetch(path, {method:'POST'});
  const j = await r.json().catch(() => ({}));
  if (j.error) { document.getElementById('last').textContent = 'refused: ' + j.error; return null; }
  paint(j); return j;
}
async function jog(axis, sign){
  const r = await api(`/api/jog?axis=${axis}&mm=${sign*step}`);
  // A dry run is correct behaviour, not a fault -- but it looks like a dead console
  // unless the thing that would change it is pointed at.
  if (r && !r.armed) nudgeArm();
}
function nudgeArm(){
  const c = document.getElementById('armcard');
  c.scrollIntoView({behavior:'smooth', block:'center'});
  c.animate(
    [{outline:'3px solid var(--warn)'},{outline:'3px solid transparent'}],
    {duration:1400, iterations:2}
  );
}
function home(){ api('/api/home'); }
function stop(){ api('/api/stop'); }
function arm(){
  const ack = document.getElementById('ack').checked;
  if (!armed && !ack) {
    document.getElementById('armnote').textContent =
      'Tick the acknowledgement first. Nothing arms without a person at the machine.';
    return;
  }
  api(`/api/arm?on=${armed ? 0 : 1}&ack=${ack ? 1 : 0}`);
}

function seq(name, warning){
  if (!confirm(warning)) return;
  api(`/api/sequence?name=${name}&confirm=1`);
}

function setSpeed(){
  api(`/api/speed?percent=${document.getElementById('spd').value}`);
}

function setHigh(axis){
  const v = document.getElementById(axis === 'y' ? 'hsy' : 'hsx').value;
  api(`/api/high-speed?axis=${axis}&value=${v}`);
}

function clearSignals(){
  api('/api/signals/clear');
}

function raw(){
  const p = document.getElementById('rp').value.trim();
  if (!p) return;
  api(`/api/raw?board=${document.getElementById('rb').value}&payload=${encodeURIComponent(p)}`);
}

async function measure(){
  const c = document.getElementById('cmd').value;
  const m = document.getElementById('meas').value;
  const r = await fetch(`/api/measure?commanded=${c}&measured=${m}`, {method:'POST'});
  const j = await r.json();
  const out = document.getElementById('mout');
  if (j.error) { out.textContent = 'refused: ' + j.error; return; }
  out.textContent =
    `commanded ${j.commanded_mm} mm, measured ${j.measured_mm} mm\n` +
    `error ${j.error_pct > 0 ? '+' : ''}${j.error_pct}%\n` +
    `configured ${j.configured_pulses_per_mm} pulses/mm · implied ${j.implied_pulses_per_mm}\n\n` +
    `${j.verdict}`;
}

function paint(s){
  if (!s) return;
  armed = !!s.armed;
  const b = document.getElementById('armbtn');
  b.className = 'arm ' + (armed ? 'on' : 'off');
  b.textContent = armed ? 'ARMED — click to disarm' : 'ARM — commands will move the machine';
  document.getElementById('root').classList.toggle('live', armed);
  document.getElementById('armnote').textContent = armed
    ? 'Armed by ' + s.armed_by + '. Every command below now moves a real gantry.'
    : 'Disarmed. Every command is a dry run — it reports the datagram and sends nothing.';
  const live = s.board_x !== null && s.board_y !== null;
  const x = live ? s.board_x : s.x, y = live ? s.board_y : s.y;
  document.getElementById('pos').innerHTML =
    `X ${(+x).toFixed(2)} <span>mm</span> &nbsp; Y ${(+y).toFixed(2)} <span>mm</span>` +
    (live ? '' : ' <span style="color:var(--bad)">· board not heard from</span>');
  document.getElementById('posnote').innerHTML = live
    ? `Reported by the board — ${s.telemetry_frames} frames, last ${s.telemetry_age_ms} ms ago.`
    : 'The board has not been heard from. This is the count of what this console commanded, '
      + 'which is not the same thing as where the gantry is.';
  if (s.last) document.getElementById('last').textContent = s.last;
  document.getElementById('zpos').innerHTML = (s.z_pulses === null || s.z_pulses === undefined)
    ? 'Z <span>not reported</span>'
    : `Z ${s.z_pulses} <span>pulses</span>`;
  const zs = s.z_zeroed || [];
  document.getElementById('zgrid').innerHTML = Array.from({length:12}, (_, i) => {
    const n = i + 1, hit = zs.includes(n);
    return `<span class="b ${hit ? 'ok' : 'warn'}" style="min-width:52px;text-align:center">`
         + `Z${n} ${hit ? '\u2713' : '\u2014'}</span>`;
  }).join('');
  const w = s.words || [];
  document.getElementById('words').textContent = w.length ? w.join('  \u00b7  ') : '\u2014';

  document.getElementById('resetok').textContent = s.reset_ok_ms === null
    ? 'p \u2014 never heard'
    : 'p \u2014 ' + (s.reset_ok_ms / 1000).toFixed(1) + ' s ago';

  const lu = s.link_up || [];
  document.getElementById('linkup').textContent = lu.length
    ? 'Link \u2014 ' + lu.map(b => b.board + ' ' + (b.age_ms / 1000).toFixed(1) + ' s ago').join(' \u00b7 ')
    : 'Link \u2014 no board has announced itself';

  const sr = document.getElementById('startreq');
  sr.textContent = s.start_req_ms === null
    ? 'Start requested (KK) \u2014 never'
    : 'START REQUESTED by the board (KK) \u2014 '
      + (s.start_req_ms / 1000).toFixed(1) + ' s ago \u2014 NOT acted on';
  sr.style.color = s.start_req_ms === null ? '' : 'var(--bad, #f66)';

  const lim = document.getElementById('limit');
  lim.textContent = s.limit_ms === null
    ? 'Limit \u2014 none reported'
    : 'LIMIT ' + s.limit_word + ' \u2014 ' + (s.limit_ms / 1000).toFixed(1) + ' s ago';
  lim.style.color = s.limit_ms === null ? '' : 'var(--bad, #f66)';

  const sigs = s.signals || [];
  const body = document.querySelector('#sigs tbody');
  body.innerHTML = '';
  sigs.slice().sort((a, b) => a.age_ms - b.age_ms).forEach(sig => {
    const tr = document.createElement('tr');
    [sig.word, sig.count, (sig.age_ms / 1000).toFixed(1) + ' s ago'].forEach(v => {
      const td = document.createElement('td');
      td.textContent = v;
      tr.appendChild(td);
    });
    body.appendChild(tr);
  });
  if (!sigs.length) {
    const tr = document.createElement('tr');
    const td = document.createElement('td');
    td.colSpan = 3;
    td.textContent = s.watching_ms === null
      ? 'Press Clear to start watching.'
      : 'Nothing heard since you cleared.';
    tr.appendChild(td);
    body.appendChild(tr);
  }
  document.getElementById('watching').textContent = s.watching_ms === null
    ? 'not watching yet'
    : 'watching for ' + (s.watching_ms / 1000).toFixed(0) + ' s';
}

async function boot(){
  chips();
  const m = await (await fetch('/api/machine')).json();
  document.getElementById('boards').innerHTML = m.boards.map(b =>
    `<span class="pill"><b>${b.vendor}</b> · bus ${b.bus} · ${b.addr}</span>`).join('');
  document.getElementById('nz').textContent = m.nozzles;
  document.querySelector('#scales tbody').innerHTML = m.scales.map(s => {
    const v = s.pulses_per_mm !== undefined
      ? `${s.pulses_per_mm} pulses/mm` : `${s.pulses_per_deg} pulses/deg`;
    const cls = s.confidence.startsWith('confirmed') ? 'ok'
              : s.confidence.startsWith('self') ? 'warn' : 'bad';
    return `<tr><td>${s.axis}</td><td class="num">${v}</td>
            <td><span class="b ${cls}">${s.confidence}</span></td></tr>`;
  }).join('');
  document.querySelector('#res tbody').innerHTML = m.residuals.map(r =>
    `<tr><td><span class="b bad">${r.name}</span></td><td>${r.detail}</td></tr>`).join('');
  paint(await (await fetch('/api/status')).json());
  setInterval(async () => { if (!document.hidden) paint(await (await fetch('/api/status')).json()); }, 2000);
}
boot();
</script></body></html>"##;
