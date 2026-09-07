//! Live hardware smoke test: send one jog and print the telemetry that comes back.
//!
//! ```text
//! cargo run -p smt-link --bin jog -- <controller-ip> <x|y> <mm>
//! cargo run -p smt-link --bin jog -- 192.168.1.116 x 5
//! ```
//!
//! ⚠ This MOVES the machine. Keep clear of the gantry; mains/E-stop in reach.
use smt_link::udp::{encode_jog, parse_telemetry, Axis, UdpLink};
use std::net::Ipv4Addr;
use std::time::{Duration, Instant};

fn main() -> std::io::Result<()> {
    let mut args = std::env::args().skip(1);
    let (ip, axis_s, mm_s) = match (args.next(), args.next(), args.next()) {
        (Some(a), Some(b), Some(c)) => (a, b, c),
        _ => {
            eprintln!("usage: jog <controller-ip> <x|y> <mm>");
            std::process::exit(2);
        }
    };
    let ip: Ipv4Addr = ip.parse().expect("valid controller IPv4");
    let axis = match axis_s.as_str() {
        "x" => Axis::X,
        "y" => Axis::Y,
        _ => {
            eprintln!("axis must be x or y (Z/R grammar not captured yet)");
            std::process::exit(2);
        }
    };
    let mm: f64 = mm_s.parse().expect("mm as a number");

    let link = UdpLink::connect(ip)?;
    let payload = encode_jog(axis, mm);
    eprintln!(
        "jog {axis:?} {mm} mm  ->  {:?}  to {ip}:1000",
        String::from_utf8_lossy(&payload)
    );
    link.jog(axis, mm)?;

    // Print whatever the controller streams back for ~2 s.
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
