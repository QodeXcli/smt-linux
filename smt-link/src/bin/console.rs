//! `console` — a local web control panel that drives the **real** machine over UDP.
//!
//! The browser Artifact cannot reach the controller (sandbox/CSP). This binary runs on the
//! box that is on the controller's segment (host `192.168.1.106`, controller
//! `192.168.1.116`), serves a jog console on `http://127.0.0.1:8080`, and turns its buttons
//! into the real ASCII datagrams the vendor firmware speaks (`00<±mm×100>x|y`, validated
//! 2026-09-10 — `docs/live-udp-validation.md`).
//!
//! # ⚠ It moves a real gantry
//! Sending is gated behind `--arm`. Without it every request is a **dry run** (returns the
//! datagram it would send, sends nothing). Run with `--arm` only with a hand on the E-stop:
//!
//! ```text
//! cargo run -p smt-link --bin console -- --ip 192.168.1.116 --arm
//! ```
//!
//! Position is **tracked by accumulating jogs** (the telemetry stream is per-jog relative,
//! and there is no absolute-position query yet), starting from `0,0` = the home corner.
//! `Home` returns there by jogging `-tracked`. If the gantry is moved by anything other than
//! this console, re-home to resync. `Z`/`R` are not wired — their port-2000 grammar is not
//! captured. The hardware E-stop is the only real stop; nothing here substitutes for it.

use smt_link::udp::{parse_telemetry, Axis, MachineLink};
use std::io::{BufRead, BufReader, Read, Write};
use std::net::{Ipv4Addr, TcpListener, TcpStream};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

struct State {
    link: MachineLink,
    armed: bool,
    ip: Ipv4Addr,
    head_ip: Ipv4Addr,
    x: f64,
    y: f64,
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

    let link = match MachineLink::connect(ip, head_ip) {
        Ok(l) => l,
        Err(e) => {
            eprintln!("cannot bind status port :6666 ({e}). Is another smt process running?");
            std::process::exit(1);
        }
    };
    let state = Arc::new(Mutex::new(State {
        link,
        armed,
        ip,
        head_ip,
        x: 0.0,
        y: 0.0,
        last: String::new(),
    }));

    let listener = TcpListener::bind(&bind).unwrap_or_else(|e| {
        eprintln!("cannot bind {bind}: {e}");
        std::process::exit(1);
    });
    println!(
        "SMT console → http://{bind}   controller {ip}   {}",
        if armed {
            "ARMED — buttons MOVE the machine (E-stop ready!)"
        } else {
            "DISARMED — dry run (re-run with --arm to move)"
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
    loop {
        let mut line = String::new();
        if reader.read_line(&mut line)? == 0 || line == "\r\n" || line == "\n" {
            break;
        }
        if let Some(v) = line.to_ascii_lowercase().strip_prefix("content-length:") {
            clen = v.trim().parse().unwrap_or(0);
        }
    }
    if clen > 0 {
        let mut body = vec![0u8; clen.min(4096)];
        let _ = reader.read_exact(&mut body);
    }

    let mut it = req.split_whitespace();
    let method = it.next().unwrap_or("");
    let target = it.next().unwrap_or("/");
    let (path, query) = target.split_once('?').unwrap_or((target, ""));

    let (status, ctype, body) = route(method, path, query, state);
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
        (k == key).then(|| v.to_string())
    })
}

fn route(
    method: &str,
    path: &str,
    query: &str,
    state: &Arc<Mutex<State>>,
) -> (&'static str, &'static str, String) {
    match (method, path) {
        ("GET", "/") => ("200 OK", "text/html; charset=utf-8", PAGE.to_string()),
        ("GET", "/api/status") => ("200 OK", "application/json", status_json(state)),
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
        _ => ("404 Not Found", "application/json", r#"{"error":"not found"}"#.into()),
    }
}

fn do_jog(state: &Arc<Mutex<State>>, axis: Axis, mm: f64) -> (&'static str, &'static str, String) {
    let cmd = String::from_utf8_lossy(&smt_link::udp::encode_jog(axis, mm)).into_owned();
    let mut s = state.lock().unwrap();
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
        // drain telemetry until the move-complete 'd' marker or a short deadline
        let mut buf = [0u8; 128];
        let deadline = Instant::now() + Duration::from_secs(4);
        let mut reached: Option<f64> = None;
        while Instant::now() < deadline {
            match s.link.recv_from(&mut buf).map(|(n, _who)| n) {
                Ok(n) => {
                    // `get` rather than `&buf[..n]`: the workspace forbids slicing that
                    // can panic, and this `n` comes from a socket — a driver that ever
                    // reported more bytes than the buffer holds would abort the process
                    // that is mid-jog. A short read is simply ignored.
                    let Some(msg) = buf.get(..n) else { break };
                    if msg == b"d" {
                        break;
                    }
                    if let Some(t) = parse_telemetry(msg) {
                        reached = Some(if matches!(axis, Axis::Y) { t.y_mm } else { t.x_mm });
                    }
                }
                Err(_) => break, // timeout / no more
            }
        }
        s.last = match reached {
            Some(v) => format!("sent {cmd} · moved {v:+.2} mm ({})", dir(axis, mm)),
            None => format!("sent {cmd} · no telemetry (host must be 192.168.1.106)"),
        };
    } else {
        s.last = format!(
            "DRY RUN — would send {cmd} ({}) · re-run server with --arm to move",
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

fn status_json(state: &Arc<Mutex<State>>) -> String {
    let s = state.lock().unwrap();
    status_json_locked(&s)
}
fn status_json_locked(s: &State) -> String {
    format!(
        // Both boards are reported: an operator looking at this console needs to know
        // which gantry AND which head it is pointed at, because they are two machines
        // as far as the wire is concerned.
        r#"{{"armed":{},"ip":"{}","head_ip":"{}","x":{:.2},"y":{:.2},"last":{}}}"#,
        s.armed,
        s.ip,
        s.head_ip,
        s.x,
        s.y,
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

const PAGE: &str = r##"<!doctype html><html><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1"><title>SMT Console</title>
<style>
:root{--bg:#0f1216;--card:#171b21;--ink:#e9e7e1;--muted:#98a0aa;--line:#292e37;--acc:#63a6db;--warn:#e36d79;--ok:#5bb56b}
*{box-sizing:border-box}body{margin:0;background:var(--bg);color:var(--ink);font:14px system-ui,sans-serif;
 display:flex;flex-direction:column;align-items:center;gap:16px;padding:22px}
.mono{font-family:ui-monospace,Menlo,monospace}
.banner{width:100%;max-width:440px;text-align:center;border-radius:10px;padding:10px;font-weight:600}
.armed{background:#e36d7922;color:var(--warn);border:1px solid var(--warn)}
.dry{background:#98a0aa22;color:var(--muted);border:1px solid var(--line)}
.card{width:100%;max-width:440px;background:var(--card);border:1px solid var(--line);border-radius:14px;padding:18px}
h1{font-size:16px;margin:0 0 2px}.sub{color:var(--muted);font-size:12px;margin-bottom:14px}
.pos{display:flex;gap:18px;justify-content:center;margin-bottom:14px}
.pos div{text-align:center}.pos b{font-family:ui-monospace,monospace;font-size:26px;display:block}
.pos span{color:var(--muted);font-size:11px;text-transform:uppercase;letter-spacing:.06em}
.pad{display:grid;grid-template-columns:repeat(3,1fr);gap:8px;max-width:220px;margin:0 auto 14px}
.pad button{aspect-ratio:1;font-size:20px;background:#20242c;color:var(--ink);border:1px solid var(--line);border-radius:12px;cursor:pointer}
.pad button:active{background:var(--acc);color:#0b0e12}
.pad .home{font-size:12px}
.inc{display:flex;gap:6px;justify-content:center;margin-bottom:12px;flex-wrap:wrap}
.inc button{font-family:ui-monospace,monospace;background:#20242c;color:var(--ink);border:1px solid var(--line);border-radius:8px;padding:7px 12px;cursor:pointer}
.inc button.on{background:var(--acc);color:#0b0e12;border-color:var(--acc)}
.homebtn{width:100%;padding:11px;border-radius:10px;background:#20242c;color:var(--ink);border:1px solid var(--line);cursor:pointer;font-size:14px}
.last{margin-top:12px;font-family:ui-monospace,monospace;font-size:12px;color:var(--muted);min-height:18px;text-align:center;word-break:break-all}
.hint{color:var(--muted);font-size:11.5px;text-align:center;margin-top:8px;line-height:1.5}
</style></head><body>
<div class="banner" id="banner">…</div>
<div class="card">
 <h1>Manual jog</h1><div class="sub" id="ipline">controller …</div>
 <div class="pos"><div><b class="mono" id="px">0.00</b><span>X mm</span></div><div><b class="mono" id="py">0.00</b><span>Y mm</span></div></div>
 <div class="pad">
   <span></span><button data-ax="y" data-s="1">▲</button><span></span>
   <button data-ax="x" data-s="-1">◀</button><button class="home" id="ctr">·</button><button data-ax="x" data-s="1">▶</button>
   <span></span><button data-ax="y" data-s="-1">▼</button><span></span></div>
 <div class="inc" id="inc"></div>
 <button class="homebtn" id="home">⌂ Home → 0, 0</button>
 <div class="last" id="last"></div>
 <div class="hint">X− = left, X+ = right. Hardware E-stop is the only real stop — keep a hand on it. Z/R not wired yet.</div>
</div>
<script>
let inc=1;const incs=[0.1,1,5,10,50];
const incEl=document.getElementById('inc');
incs.forEach(v=>{const b=document.createElement('button');b.textContent=v;b.onclick=()=>{inc=v;draw();};b.dataset.v=v;incEl.appendChild(b);});
function draw(){[...incEl.children].forEach(b=>b.classList.toggle('on',+b.dataset.v===inc));}
async function refresh(s){const r=s||await (await fetch('/api/status')).json();
  document.getElementById('px').textContent=r.x.toFixed(2);
  document.getElementById('py').textContent=r.y.toFixed(2);
  document.getElementById('ipline').textContent='controller '+r.ip;
  document.getElementById('last').textContent=r.last||'';
  const b=document.getElementById('banner');
  b.className='banner '+(r.armed?'armed':'dry');
  b.textContent=r.armed?'⚠ ARMED — buttons move the machine':'DRY RUN — server not armed (restart with --arm)';}
async function jog(ax,s){const mm=(s*inc);
  const r=await (await fetch('/api/jog?axis='+ax+'&mm='+mm,{method:'POST'})).json();refresh(r);}
document.querySelectorAll('.pad [data-ax]').forEach(b=>b.onclick=()=>jog(b.dataset.ax,+b.dataset.s));
document.getElementById('home').onclick=async()=>{const r=await (await fetch('/api/home',{method:'POST'})).json();refresh(r);};
draw();refresh();setInterval(()=>refresh(),2000);
</script></body></html>"##;
