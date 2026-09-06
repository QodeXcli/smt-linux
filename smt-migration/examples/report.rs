//! Load a legacy parameter directory and print what was recovered.
//! `cargo run -p smt-migration --example report -- /path/to/params`
use smt_migration::{load_dir, machine_config};
use std::process::ExitCode;

fn main() -> ExitCode {
    let Some(dir) = std::env::args().nth(1) else {
        eprintln!("usage: report <params-dir>");
        return ExitCode::FAILURE;
    };
    let files = match load_dir(&dir) {
        Ok(f) => f,
        Err(e) => {
            eprintln!("load failed: {e}");
            return ExitCode::FAILURE;
        }
    };
    println!(
        "machine config: {} heads, {} feeders",
        machine_config::HEADS,
        machine_config::FEEDERS
    );
    if let Some(f) = &files.feeders {
        let named = f.slots.iter().filter(|s| s.name.is_some()).count();
        println!("feeders:  {} slots parsed ({named} named)", f.slots.len());
    }
    if let Some(n) = &files.nozzles {
        println!("nozzles:  {} head rows, {} fitted", n.heads.len(), n.fitted().count());
    }
    if let Some(p) = &files.panel {
        println!("panel:    {} board positions (X/Y only, no Z)", p.positions.len());
    }
    if let Some(pk) = &files.packages {
        println!(
            "packages: {} configured, nozzles used: {:?}",
            pk.packages.len(),
            pk.referenced_nozzles()
        );
    }
    if let Some(c) = &files.camera {
        println!("camera:   optical centre ({:.2}, {:.2}) mm", c.center_x_mm, c.center_y_mm);
    }
    if let Some(v) = &files.vacuum {
        println!("vacuum:   seated threshold {} ADC", v.seated_threshold_adc);
    }
    if let Some(m) = &files.machine {
        if let Some(l) = &m.axis_limits {
            println!("limits:   X {} mm, Y {} mm", l.x_limit_mm, l.y_limit_mm);
        }
        if !m.redactions.is_empty() {
            println!("REDACTED: {:?} kept out of the parsed result", m.redactions);
        }
    }
    ExitCode::SUCCESS
}
