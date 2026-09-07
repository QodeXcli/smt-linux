//! Manual-control host console — a clean replacement for the vendor software's
//! `手动控制` panel, driving the machine over the decoded UDP link.
//!
//! ```text
//! cargo run -p smt-link --bin manual -- 192.168.1.116          # DRY RUN (prints, sends nothing)
//! cargo run -p smt-link --bin manual -- 192.168.1.116 --send   # actually moves the machine
//! ```
//!
//! At the `smt>` prompt: `x 5`, `y -10`, `z 1.5` (jog mm), `rail 12800` (rail units),
//! `pos` (live position), `quit`. Z is inferred (unconfirmed) — see udp-protocol.md §9.6.
//!
//! ⚠ `--send` MOVES a real gantry with no E-stop that software can see or trigger. Run it only from
//! a host on the controller's `192.168.1.x` segment, operator clear, mains in reach.
use smt_link::udp::{encode_jog, encode_rail, parse_command, parse_telemetry, Command, UdpLink};
use std::io::{self, Write};
use std::net::Ipv4Addr;
use std::time::{Duration, Instant};

fn main() -> io::Result<()> {
    let mut send = false;
    let mut ip_arg: Option<String> = None;
    for a in std::env::args().skip(1) {
        if a == "--send" {
            send = true;
        } else {
            ip_arg = Some(a);
        }
    }
    let Some(ip_arg) = ip_arg else {
        eprintln!("usage: manual <controller-ip> [--send]");
        std::process::exit(2);
    };
    let ip: Ipv4Addr = ip_arg.parse().expect("valid controller IPv4");

    let link = UdpLink::connect(ip)?;
    if send {
        eprintln!("⚠ ARMED (--send): commands WILL move the machine at {ip}. Ctrl-C to abort.");
    } else {
        eprintln!(
            "dry run: commands are printed, nothing is sent. Add --send to move the machine."
        );
    }
    eprintln!("commands: x/y/z <mm>, rail <units>, pos, quit");

    let stdin = io::stdin();
    loop {
        print!("smt> ");
        io::stdout().flush()?;
        let mut line = String::new();
        if stdin.read_line(&mut line)? == 0 {
            break; // EOF
        }
        let Some(cmd) = parse_command(&line) else {
            if !line.trim().is_empty() {
                eprintln!("?  try: x 5 | y -10 | z 1 | rail 12800 | pos | quit");
            }
            continue;
        };
        match cmd {
            Command::Quit => break,
            Command::Jog(axis, mm) => {
                let payload = encode_jog(axis, mm);
                emit(&link, &payload, send)?;
            }
            Command::Rail(units) => {
                let payload = encode_rail(units);
                emit(&link, &payload, send)?;
            }
            Command::Pos => show_position(&link)?,
        }
    }
    Ok(())
}

/// Print (dry run) or transmit one command datagram.
fn emit(link: &UdpLink, payload: &[u8], send: bool) -> io::Result<()> {
    let text = String::from_utf8_lossy(payload);
    if send {
        link.send_raw(payload)?;
        println!("sent  {text:?}");
    } else {
        println!("(dry) {text:?}");
    }
    Ok(())
}

/// Drain the telemetry socket briefly and print the most recent position.
fn show_position(link: &UdpLink) -> io::Result<()> {
    let mut buf = [0u8; 128];
    let mut latest = None;
    let start = Instant::now();
    while start.elapsed() < Duration::from_millis(300) {
        if let Ok(n) = link.recv(&mut buf) {
            if let Some(t) = buf.get(..n).and_then(parse_telemetry) {
                latest = Some(t);
            }
        }
    }
    match latest {
        Some(t) => println!("pos   X={:.2}mm  Y={:.2}mm", t.x_mm, t.y_mm),
        None => println!("pos   (no telemetry — is the controller reachable / streaming?)"),
    }
    Ok(())
}
