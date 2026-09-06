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
    // Show what still stands between the parsed files and a frozen production profile.
    // Metadata (hashes, hardware identity, calibration) would come from the build system
    // and calibration runs; here we pass an empty-validated-limits metadata to see the
    // full blocker list.
    use smt_contract::degraded::{DegradedPolicy, PolicyFactor};
    use smt_contract::evidence::{
        BuildHash, CalibrationHash, ContentHash, HardwareIdentityHash, ProfileHash,
        ProvenanceIdentity,
    };
    use smt_contract::fault::{default_policy_table, policy_table_fingerprint};
    use smt_contract::physical_parameter::Identifier;
    use smt_contract::profile::HardwareIdentity;
    use smt_contract::runtime_contract::RuntimeContractLimits;
    use smt_contract::time::WallClock;
    use smt_migration::freeze_bridge::{readiness, ProfileMetadata};

    let policies = default_policy_table();
    let meta = ProfileMetadata {
        identity: ProvenanceIdentity {
            build: BuildHash(ContentHash([1; 32])),
            profile: ProfileHash(ContentHash([2; 32])),
            hardware: HardwareIdentityHash(ContentHash([3; 32])),
            calibration: CalibrationHash(ContentHash([4; 32])),
            policy_fingerprint: policy_table_fingerprint(&policies),
        },
        hardware: HardwareIdentity {
            board_serial: Identifier("STM32F407-0001".into()),
            firmware_build: Identifier("fw-0.1.0".into()),
            protocol_version: Identifier("smt-v1".into()),
            drive_model: Identifier("Haijie".into()),
            qualified_baud_rate: 115_200,
        },
        runtime_limits: RuntimeContractLimits::provisional(),
        degraded_policy: DegradedPolicy {
            velocity_factor: PolicyFactor::new(0.3).expect("valid"),
            acceleration_factor: PolicyFactor::new(0.3).expect("valid"),
            placement_permitted: false,
        },
        calibration: Vec::new(),
        now: WallClock::from_unix_millis(1_700_000_000_000),
        validated_axis_limits: Vec::new(),
    };
    let r = readiness(&files, &meta);
    println!();
    println!(
        "freeze readiness: {} ({} blocker(s))",
        if r.is_ready() { "READY" } else { "NOT READY" },
        r.blockers.len()
    );

    ExitCode::SUCCESS
}
