//! Load a machine program from a text file and preview it, or run it over the UDP link.
//!
//! ```text
//! # safe: parse + print the exact datagrams, send nothing
//! cargo run -p smt-link --bin program -- 192.168.1.116 job.smtp
//! # actually run it on the machine:
//! cargo run -p smt-link --bin program -- 192.168.1.116 job.smtp --send
//! ```
//!
//! Program grammar (one op per line, `#` comments): `movexy <xu> <yu>` · `jog <x|y|z>
//! <mm>` · `rail <units>`.
//!
//! ⚠ `--send` MOVES a real gantry with no independent hardware E-stop. Run it only from
//! a host on the controller's `192.168.1.x` segment, operator clear, mains in reach.
use smt_link::program::Program;
use smt_link::udp::{is_status_frame, parse_telemetry, UdpLink};
use std::net::Ipv4Addr;
use std::time::{Duration, Instant};

fn main() -> std::io::Result<()> {
    let mut send = false;
    let mut pos: Vec<String> = Vec::new();
    for a in std::env::args().skip(1) {
        if a == "--send" {
            send = true;
        } else {
            pos.push(a);
        }
    }
    let (ip, file) = match (pos.first(), pos.get(1)) {
        (Some(a), Some(b)) => (a.clone(), b.clone()),
        _ => {
            eprintln!("usage: program <controller-ip> <program-file> [--send]");
            std::process::exit(2);
        }
    };
    let ip: Ipv4Addr = ip.parse().expect("valid controller IPv4");
    let text = std::fs::read_to_string(&file)?;
    let prog = match Program::parse(&text) {
        Ok(p) => p,
        Err(e) => {
            eprintln!("{file}: {e}");
            std::process::exit(1);
        }
    };
    let datagrams = prog.emit();
    eprintln!("program: {} operation(s)", datagrams.len());

    if !send {
        println!("DRY RUN — the datagrams this program would send:");
        for d in &datagrams {
            println!("  {}", String::from_utf8_lossy(d));
        }
        println!("nothing sent. Re-run with --send to run it on the machine.");
        return Ok(());
    }

    let link = UdpLink::connect(ip)?;
    eprintln!("⚠ SENDING {} commands to {ip} — the machine will move", datagrams.len());
    let mut buf = [0u8; 128];
    for (i, d) in datagrams.iter().enumerate() {
        link.send_raw(d)?;
        println!("[{i}] sent {:?}", String::from_utf8_lossy(d));
        // Drain telemetry for ~200 ms so we log the resulting motion, then move on.
        let start = Instant::now();
        while start.elapsed() < Duration::from_millis(200) {
            if let Ok(n) = link.recv(&mut buf) {
                if let Some(t) = buf.get(..n).and_then(parse_telemetry) {
                    println!("      X={:.2}mm Y={:.2}mm", t.x_mm, t.y_mm);
                } else if buf.get(..n).is_some_and(is_status_frame) {
                    // a marker; ignore in the log
                }
            }
        }
    }
    Ok(())
}
