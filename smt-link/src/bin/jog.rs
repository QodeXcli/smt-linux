//! Live hardware smoke test for the decoded UDP link.
//!
//! **Dry-run by default** — it prints the exact datagram it *would* send and stops.
//! It only transmits (and thus moves the machine) when you pass `--send`.
//!
//! ```text
//! # safe: just shows the payload, sends nothing
//! cargo run -p smt-link --bin jog -- 192.168.1.116 x 5
//! # actually moves the gantry 5 mm in X:
//! cargo run -p smt-link --bin jog -- 192.168.1.116 x 5 --send
//! ```
//!
//! ⚠ `--send` MOVES a real gantry. The machine **does** have a hardware E-stop and it
//! works — it cuts the motor power path and the controller stays locked out until the
//! button is released (`docs/SAFETY-RESIDUALS.md`, owner-confirmed 2026-09-07). What this
//! program cannot do is *see* it or *trigger* it: the input carrying its state is not
//! mapped, and nothing here stops the machine by itself. It is single-channel, with no
//! external device monitoring and no guard interlock, so it **needs a person's hand**.
//! Run `--send` only from a host on the controller's segment, with the operator clear of
//! the envelope and a hand on the button.
//!
//! ⚠ Two boards: this tool talks to the **gantry** board only. A stop commanded here does
//! not reach the head board. The E-stop is the only thing that stops both.
use smt_link::udp::{encode_jog, parse_telemetry, Axis, UdpLink};
use std::net::Ipv4Addr;
use std::time::{Duration, Instant};

fn main() -> std::io::Result<()> {
    // Collect positional args, and look for the --send arm flag anywhere.
    let mut send = false;
    let mut pos: Vec<String> = Vec::new();
    for a in std::env::args().skip(1) {
        if a == "--send" {
            send = true;
        } else {
            pos.push(a);
        }
    }
    let (ip, axis_s, mm_s) = match (pos.first(), pos.get(1), pos.get(2)) {
        (Some(a), Some(b), Some(c)) => (a.clone(), b.clone(), c.clone()),
        _ => {
            eprintln!("usage: jog <controller-ip> <x|y> <mm> [--send]");
            eprintln!("  without --send this is a DRY RUN (prints the payload, moves nothing)");
            std::process::exit(2);
        }
    };
    let ip: Ipv4Addr = ip.parse().expect("valid controller IPv4");
    let axis = match axis_s.as_str() {
        "x" => Axis::X,
        "y" => Axis::Y,
        _ => {
            eprintln!(
                "axis must be x or y. Z and R are on the head board and are not \
                 commandable here: there is no single Z or R axis (twelve of each, one \
                 per nozzle) and their pulse-per-unit scales are read but not measured. \
                 See docs/udp-protocol.md section 10.6."
            );
            std::process::exit(2);
        }
    };
    let mm: f64 = mm_s.parse().expect("mm as a number");
    let payload = encode_jog(axis, mm);
    let payload_str = String::from_utf8_lossy(&payload);

    if !send {
        println!("DRY RUN — would send {payload_str:?} to {ip}:{}", smt_link::udp::CMD_PORT);
        println!("nothing sent. Re-run with --send to actually move the machine.");
        return Ok(());
    }

    let link = UdpLink::connect(ip)?;
    eprintln!("⚠ SENDING {payload_str:?} to {ip}:{} — machine will move", smt_link::udp::CMD_PORT);
    link.jog(axis, mm)?;

    // Print whatever the controller streams back on :6666 for ~2 s.
    let mut buf = [0u8; 128];
    let start = Instant::now();
    while start.elapsed() < Duration::from_secs(2) {
        // On a read timeout recv errors; ignore it and keep listening until 2 s is up.
        if let Ok(n) = link.recv(&mut buf) {
            let msg = buf.get(..n).unwrap_or(&[]);
            match parse_telemetry(msg) {
                Some(t) => println!("pos  X={:.2}mm  Y={:.2}mm", t.x_mm, t.y_mm),
                None => println!("msg  {:?}", String::from_utf8_lossy(msg)),
            }
        }
    }
    Ok(())
}
