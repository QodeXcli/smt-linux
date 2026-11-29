//! HIL-style tests for `smt-calibration`: the teach routines against in-memory
//! fakes (the `vision_hil.rs` mock pattern), the store against temp files, and
//! the `RouterStepAxis` against a fake head board on loopback UDP.
//!
//! Nothing here touches real hardware. The fakes model the physics the
//! routines depend on: the vacuum switch asserts once the nozzle is deep
//! enough, the tip check finds a part once the pick gripped, the head board
//! answers `z,<pulses>,s` telemetry for the steps it was commanded.
//!
//! ⚠ Tests that build a `MachineRouter` bind the local status port (6666).
//! The repo's own convention applies: when the port is busy (another test
//! process holds it), the test returns early rather than failing a shared
//! runner. Within this binary a static guard serialises the binds.

use std::cell::Cell;
use std::net::{Ipv4Addr, UdpSocket};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::Duration;

use smt_calibration::{
    apply_calibration, diagnose, teach_feeder, teach_pick_depth, CalibrationStatus,
    CalibrationStore, FeederAdvancer, FeederTeachConfig, PickDepthConfig, PickDepthTeach,
    PositionMeasurer, RouterStepAxis, TipChecker, VacuumProbe, VacuumSeam, ValveControl,
};
use smt_contract::pneumatic::{HeadId, NozzleId, VacuumSwitch};
use smt_contract::time::DurationNs;
use smt_job::feeder_map::FeederAssignment;
use smt_job::fetch::{FetchStrategy, FileOrder};
use smt_job::job::JobPlan;
use smt_link::topology::{MachineRouter, MachineTopology, ZmcGantryMotion};
use smt_link::udp::{HeadValve, MachineLink, NozzleIndex, ValveBankId, ValveSignal};
use smt_vision::frame::StepFocusAxis;

/// Serialises the status-port binds within this binary.
static LINK_GUARD: Mutex<()> = Mutex::new(());

/// Lock the link guard, recovering from poisoning: a poisoned guard only
/// means a previous test panicked (and dropped its link), so the port is free
/// again.
fn lock_guard() -> MutexGuard<'static, ()> {
    LINK_GUARD.lock().unwrap_or_else(|e| e.into_inner())
}

/// Whether this host permits UDP sends at all. This sandbox blocks `sendto`
/// (EPERM) while the machine host does not; tests that must send a datagram
/// skip here rather than failing the code for the environment.
fn udp_send_works() -> bool {
    let Ok(sock) = UdpSocket::bind((Ipv4Addr::new(127, 0, 0, 1), 0)) else { return false };
    sock.send_to(b"probe", (Ipv4Addr::new(127, 0, 0, 1), 59_999)).is_ok()
}

/// A fake ZMC: tracks the gantry position, records relative moves.
struct MockZmc {
    position: Mutex<(f64, f64)>,
    moves: Mutex<Vec<(f64, f64)>>,
}

impl MockZmc {
    fn new(x: f64, y: f64) -> Self {
        Self { position: Mutex::new((x, y)), moves: Mutex::new(Vec::new()) }
    }
}

impl ZmcGantryMotion for MockZmc {
    fn move_xy_rel_mm(&self, dx_mm: f64, dy_mm: f64) -> Result<(), String> {
        let mut pos = self.position.lock().unwrap();
        pos.0 += dx_mm;
        pos.1 += dy_mm;
        self.moves.lock().unwrap().push((dx_mm, dy_mm));
        Ok(())
    }

    fn rapid_stop(&self) -> Result<(), String> {
        Ok(())
    }

    fn position_mm(&self) -> Result<(f64, f64), String> {
        Ok(*self.position.lock().unwrap())
    }
}

/// Build a router over a fake ZMC, or `None` when the status port is busy
/// (skip rather than fail a shared runner — the repo's own convention).
fn router_with(
    _guard: &MutexGuard<'_, ()>,
    zmc: MockZmc,
) -> Option<(MachineRouter, Arc<MockZmc>)> {
    let link = MachineLink::connect(Ipv4Addr::new(127, 0, 0, 1), Ipv4Addr::new(127, 0, 0, 1))
        .ok()?;
    let zmc = Arc::new(zmc);
    let router = MachineRouter::new(
        MachineTopology::ThreeControllerZmc303x,
        Arc::new(link),
        Some(zmc.clone() as Arc<dyn ZmcGantryMotion>),
    )
    .ok()?;
    Some((router, zmc))
}

/// A scripted pick-point measurer: returns the scripted results in call
/// order, repeating the last when the script runs out.
struct MockMeasurer {
    script: Vec<Result<(f64, f64), String>>,
    next: usize,
    calls: Vec<(u8, f64, f64)>,
}

impl MockMeasurer {
    fn new(script: Vec<Result<(f64, f64), String>>) -> Self {
        Self { script, next: 0, calls: Vec::new() }
    }
}

impl PositionMeasurer for MockMeasurer {
    fn measure_pick_point(
        &mut self,
        feeder: u8,
        gantry_x_mm: f64,
        gantry_y_mm: f64,
    ) -> Result<(f64, f64), String> {
        self.calls.push((feeder, gantry_x_mm, gantry_y_mm));
        let idx = self.next.min(self.script.len().saturating_sub(1));
        self.next += 1;
        self.script[idx].clone()
    }
}

/// A feeder advancer that records advances, or refuses (electric feeder).
struct MockAdvancer {
    advanced: Vec<u8>,
    refuse: bool,
}

impl FeederAdvancer for MockAdvancer {
    fn advance(&mut self, feeder: u8) -> Result<(), String> {
        if self.refuse {
            return Err("mock advancer: electric feeder, advance sequence unknown".to_owned());
        }
        self.advanced.push(feeder);
        Ok(())
    }
}

/// A Z axis fake: enforces its soft limits, records every move.
struct MockStepAxis {
    position: Arc<Mutex<i64>>,
    limits: (i64, i64),
    moves: Vec<i64>,
}

impl MockStepAxis {
    fn new(position: Arc<Mutex<i64>>, limits: (i64, i64)) -> Self {
        Self { position, limits, moves: Vec::new() }
    }
}

impl StepFocusAxis for MockStepAxis {
    fn soft_limits_steps(&self) -> (i64, i64) {
        self.limits
    }

    fn backlash_margin_steps(&self) -> i64 {
        0
    }

    fn move_to_step_and_settle(&mut self, target_step: i64) -> Result<(), String> {
        if target_step < self.limits.0 || target_step > self.limits.1 {
            return Err(format!(
                "mock axis: target {target_step} outside soft limits {:?}",
                self.limits
            ));
        }
        *self.position.lock().unwrap() = target_step;
        self.moves.push(target_step);
        Ok(())
    }

    fn stop_now(&mut self) {}
}

/// A tip checker that finds the part only after a scripted number of calls:
/// the pick grips at one depth, and the checks before it find nothing.
struct MockTipChecker {
    grip_after_calls: usize,
    calls: usize,
}

impl TipChecker for MockTipChecker {
    fn part_on_tip(&mut self, _head: u8) -> Result<bool, String> {
        self.calls += 1;
        Ok(self.calls > self.grip_after_calls)
    }
}

/// A vacuum probe that asserts once the shared axis position is deep enough.
struct MockVacuumProbe {
    position: Arc<Mutex<i64>>,
    grip_at_or_below: i64,
}

impl VacuumProbe for MockVacuumProbe {
    fn vacuum_asserted(&mut self, _head: u8) -> Result<bool, String> {
        Ok(*self.position.lock().unwrap() <= self.grip_at_or_below)
    }
}

/// A valve control fake that records every open/close, so the tests can prove
/// the valve is never left open — including on refusal paths.
struct MockValves {
    events: Vec<(HeadValve, ValveSignal)>,
}

impl ValveControl for MockValves {
    fn set_valve(&mut self, valve: HeadValve, signal: ValveSignal) -> Result<(), String> {
        self.events.push((valve, signal));
        Ok(())
    }
}

/// A fake monotonic clock: the sleep closure advances it, so the vacuum poll
/// loop makes progress in tests.
#[derive(Default)]
struct FakeClock {
    now_ns: Cell<u64>,
}

fn slot(index: i64, part: Option<&str>, package: Option<&str>, x: f64, y: f64) -> FeederAssignment {
    FeederAssignment {
        index,
        part: part.map(str::to_owned),
        package: package.map(str::to_owned),
        x_mm: x,
        y_mm: y,
        z_offset_mm: 0.0,
        pick_angle_deg: -25.0,
        pitch: 50.0,
        trailing: Some(4),
    }
}

// Two feeders, placements interleaved in file order (the `fetch.rs` fixture
// shape). Nozzle column is 4: head 4 picks everything.
const INTERLEAVED: &str = "===***贴放文件***===\r\n\
    1,0201/R4K7,1.0,1.0,0,16,4,2,0,运行,试贴,读取,删除,上移,下移,False,R1,\r\n\
    2,0201/C1uF,2.0,2.0,0,18,4,2,0,运行,试贴,读取,删除,上移,下移,False,C1,\r\n\
    3,0201/R4K7,3.0,3.0,0,16,4,2,0,运行,试贴,读取,删除,上移,下移,False,R2,\r\n\
    4,0201/C1uF,4.0,4.0,0,18,4,2,0,运行,试贴,读取,删除,上移,下移,False,C2,\r\n\
    ===***飞达坐标数据***===\r\n\
    16,0201/R4K7,0201,-100.0,-400.0,0,-25,50,False,False,运行,打开,校正,模板,4,\r\n\
    18,0201/C1uF,0201,-200.0,-400.0,0,-25,50,False,False,运行,打开,校正,模板,4,\r\n";

#[test]
fn teach_feeder_records_the_measured_delta() {
    let guard = lock_guard();
    let Some((router, _zmc)) = router_with(&guard, MockZmc::new(0.0, 0.0)) else { return };
    // Table (-100, -400); the camera measures (-99.7, -400.2): the tape sits
    // 0.3 mm right and 0.2 mm low of its stored position.
    let mut measurer = MockMeasurer::new(vec![
        Ok((-99.7, -400.2)),
        Ok((-99.7, -400.2)),
        Ok((-99.7, -400.2)),
    ]);
    let mut advancer = MockAdvancer { advanced: Vec::new(), refuse: false };
    let correction = teach_feeder(
        &router,
        &mut measurer,
        &mut advancer,
        &slot(16, Some("R4K7"), Some("0201"), -100.0, -400.0),
        &FeederTeachConfig::default(),
        1_700_000_000_000,
    )
    .expect("teach succeeds");
    assert_eq!(correction.feeder, 16);
    assert!((correction.dx_mm - 0.3).abs() < 1e-9, "dx {}", correction.dx_mm);
    assert!((correction.dy_mm + 0.2).abs() < 1e-9, "dy {}", correction.dy_mm);
    assert_eq!(correction.part, "R4K7");
    assert_eq!(correction.package, "0201");
    assert_eq!(advancer.advanced, vec![16]);
    // The gantry went to the table XY: one relative move from (0, 0).
    assert_eq!(_zmc.moves.lock().unwrap().len(), 1);
    assert_eq!(measurer.calls.len(), 3, "two grabs + the post-advance check");
}

#[test]
fn teach_feeder_refuses_an_empty_slot() {
    let guard = lock_guard();
    let Some((router, _zmc)) = router_with(&guard, MockZmc::new(0.0, 0.0)) else { return };
    let mut measurer = MockMeasurer::new(vec![Ok((-100.0, -400.0))]);
    let mut advancer = MockAdvancer { advanced: Vec::new(), refuse: false };
    let err = teach_feeder(
        &router,
        &mut measurer,
        &mut advancer,
        &slot(16, None, None, -100.0, -400.0),
        &FeederTeachConfig::default(),
        1_700_000_000_000,
    )
    .expect_err("empty slot must refuse");
    assert!(err.contains("no part loaded"), "{err}");
    assert!(advancer.advanced.is_empty(), "nothing advanced on a refusal");
    assert!(measurer.calls.is_empty(), "nothing measured on a refusal");
}

#[test]
fn teach_feeder_refuses_an_unstable_measurement() {
    let guard = lock_guard();
    let Some((router, _zmc)) = router_with(&guard, MockZmc::new(0.0, 0.0)) else { return };
    // The second grab is 5 mm away from the first: the measurement is
    // unstable (loose tape, vibrating camera) and must not be recorded.
    let mut measurer = MockMeasurer::new(vec![Ok((-99.7, -400.2)), Ok((-94.7, -400.2))]);
    let mut advancer = MockAdvancer { advanced: Vec::new(), refuse: false };
    let err = teach_feeder(
        &router,
        &mut measurer,
        &mut advancer,
        &slot(16, Some("R4K7"), Some("0201"), -100.0, -400.0),
        &FeederTeachConfig::default(),
        1_700_000_000_000,
    )
    .expect_err("unstable measurement must refuse");
    assert!(err.contains("unstable"), "{err}");
    assert!(advancer.advanced.is_empty(), "no advance after an unstable measurement");
}

#[test]
fn teach_feeder_refuses_when_no_part_after_advance() {
    let guard = lock_guard();
    let Some((router, _zmc)) = router_with(&guard, MockZmc::new(0.0, 0.0)) else { return };
    // Two good grabs, then the pocket is empty after the advance.
    let mut measurer = MockMeasurer::new(vec![
        Ok((-99.7, -400.2)),
        Ok((-99.7, -400.2)),
        Err("no part visible".to_owned()),
    ]);
    let mut advancer = MockAdvancer { advanced: Vec::new(), refuse: false };
    let err = teach_feeder(
        &router,
        &mut measurer,
        &mut advancer,
        &slot(16, Some("R4K7"), Some("0201"), -100.0, -400.0),
        &FeederTeachConfig::default(),
        1_700_000_000_000,
    )
    .expect_err("empty pocket after advance must refuse");
    assert!(err.contains("moved across the advance") || err.contains("no part"), "{err}");
    assert_eq!(advancer.advanced, vec![16]);
}

#[test]
fn teach_feeder_refuses_an_electric_feeder() {
    let guard = lock_guard();
    let Some((router, _zmc)) = router_with(&guard, MockZmc::new(0.0, 0.0)) else { return };
    let mut measurer = MockMeasurer::new(vec![Ok((-99.7, -400.2)), Ok((-99.7, -400.2))]);
    let mut advancer = MockAdvancer { advanced: Vec::new(), refuse: true };
    let err = teach_feeder(
        &router,
        &mut measurer,
        &mut advancer,
        &slot(16, Some("R4K7"), Some("0201"), -100.0, -400.0),
        &FeederTeachConfig::default(),
        1_700_000_000_000,
    )
    .expect_err("electric feeder must refuse");
    assert!(err.contains("electric"), "{err}");
}

#[test]
fn pick_depth_teaches_with_vacuum() {
    let guard = lock_guard();
    let Some((router, _zmc)) = router_with(&guard, MockZmc::new(0.0, 0.0)) else { return };
    let job = JobPlan::parse(INTERLEAVED.as_bytes()).expect("parses");
    let feeder = job.feeders.get(16).expect("feeder 16");
    let position = Arc::new(Mutex::new(0_i64));
    let mut axis = MockStepAxis::new(position.clone(), (-5000, 5000));
    // The pocket holds a part at the calibrated pick point.
    let mut measurer = MockMeasurer::new(vec![Ok((-99.7, -400.2))]);
    let mut tip = MockTipChecker { grip_after_calls: usize::MAX, calls: 0 };
    let mut valves = MockValves { events: Vec::new() };
    let clock = FakeClock::default();
    let switch = VacuumSwitch { acquisition_grace: DurationNs::from_millis(50) };
    let mut probe = MockVacuumProbe { position: position.clone(), grip_at_or_below: -50 };
    let seam = VacuumSeam {
        switch: &switch,
        probe: &mut probe,
        now_ns: &|| clock.now_ns.get(),
        sleep: &|d| {
            clock.now_ns.set(
                clock.now_ns.get() + u64::try_from(d.as_nanos()).unwrap_or(u64::MAX),
            );
        },
    };
    let correction = smt_calibration::FeederCorrection {
        feeder: 16,
        dx_mm: 0.3,
        dy_mm: -0.2,
        part: "R4K7".to_owned(),
        package: "0201".to_owned(),
        measured_at_unix_ms: 1_700_000_000_000,
        measured_by: "teach-feeder".to_owned(),
    };
    let outcome = teach_pick_depth(PickDepthTeach {
        router: &router,
        axis: &mut axis,
        measurer: &mut measurer,
        tip: &mut tip,
        valves: &mut valves,
        vacuum: Some(seam),
        head: NozzleIndex::new(4).unwrap(),
        head_id: HeadId(4),
        feeder,
        correction: Some(&correction),
        nozzle_id: Some(NozzleId(503)),
        camera_station: None,
        safe_z_steps: 0,
        config: &PickDepthConfig { require_camera: false, ..PickDepthConfig::default() },
        now_unix_ms: 1_700_000_000_001,
    })
    .expect("vacuum teach succeeds");
    // The vacuum asserts once the nozzle reaches -50: the first gripping
    // depth is -50 (safe 0, down is decreasing, 10-step increments).
    assert_eq!(outcome.depth.pick_z_steps, -50);
    assert_eq!(outcome.depth.feeder, 16);
    assert_eq!(outcome.depth.head, 4);
    assert_eq!(outcome.depth.nozzle_id, Some(503));
    assert_eq!(outcome.depth.safe_z_steps, 0);
    assert!(outcome.vacuum_verified);
    assert!(!outcome.camera_verified);
    assert_eq!(
        outcome.depth.verified_by,
        smt_calibration::PickVerification::Vacuum
    );
    // Cleanup: the head retracted to safe, and the last axis move was the
    // retract — not a deeper descent.
    assert_eq!(*position.lock().unwrap(), 0);
    assert_eq!(axis.moves.last(), Some(&0));
    // The gantry went to the calibrated pick point (-99.7, -400.2) and stayed
    // there (no camera station in this run).
    assert_eq!(*_zmc.position.lock().unwrap(), (-99.7, -400.2));
    // The valve opened once per candidate and closed after each miss; the
    // final close is the cleanup after the seat at -50. Never left open.
    let vacuum_valve = HeadValve::new(ValveBankId::Vacuum, NozzleIndex::new(4).unwrap());
    assert_eq!(valves.events.len(), 10);
    assert!(valves.events.iter().all(|(v, _)| *v == vacuum_valve));
    assert_eq!(
        valves.events.iter().filter(|(_, s)| *s == ValveSignal::OPEN).count(),
        5
    );
    assert_eq!(
        valves.events.iter().filter(|(_, s)| *s == ValveSignal::CLOSED).count(),
        5
    );
    assert_eq!(valves.events.last(), Some(&(vacuum_valve, ValveSignal::CLOSED)));
}

#[test]
fn pick_depth_teaches_with_camera_only() {
    let guard = lock_guard();
    let Some((router, _zmc)) = router_with(&guard, MockZmc::new(0.0, 0.0)) else { return };
    let job = JobPlan::parse(INTERLEAVED.as_bytes()).expect("parses");
    let feeder = job.feeders.get(16).expect("feeder 16");
    let position = Arc::new(Mutex::new(0_i64));
    let mut axis = MockStepAxis::new(position.clone(), (-5000, 5000));
    let mut measurer = MockMeasurer::new(vec![Ok((-100.0, -400.0))]);
    // The tip check finds nothing for the first seven candidates (-10..-70)
    // and finds the part at -80.
    let mut tip = MockTipChecker { grip_after_calls: 7, calls: 0 };
    let mut valves = MockValves { events: Vec::new() };
    let outcome = teach_pick_depth(PickDepthTeach {
        router: &router,
        axis: &mut axis,
        measurer: &mut measurer,
        tip: &mut tip,
        valves: &mut valves,
        vacuum: None,
        head: NozzleIndex::new(4).unwrap(),
        head_id: HeadId(4),
        feeder,
        correction: None,
        nozzle_id: Some(NozzleId(503)),
        camera_station: Some((-300.0, -351.4)),
        safe_z_steps: 0,
        config: &PickDepthConfig::default(),
        now_unix_ms: 1_700_000_000_001,
    })
    .expect("camera-only teach succeeds");
    assert_eq!(outcome.depth.pick_z_steps, -80);
    assert!(!outcome.vacuum_verified);
    assert!(outcome.camera_verified);
    assert_eq!(
        outcome.depth.verified_by,
        smt_calibration::PickVerification::Camera
    );
    assert_eq!(*position.lock().unwrap(), 0, "retracted to safe");
    assert_eq!(tip.calls, 8, "one tip check per candidate");
    assert!(valves.events.is_empty(), "no vacuum, no valve use");
}

#[test]
fn pick_depth_refuses_when_nothing_grips() {
    let guard = lock_guard();
    let Some((router, _zmc)) = router_with(&guard, MockZmc::new(0.0, 0.0)) else { return };
    let job = JobPlan::parse(INTERLEAVED.as_bytes()).expect("parses");
    let feeder = job.feeders.get(16).expect("feeder 16");
    let position = Arc::new(Mutex::new(0_i64));
    let mut axis = MockStepAxis::new(position.clone(), (-5000, 5000));
    let mut measurer = MockMeasurer::new(vec![Ok((-100.0, -400.0))]);
    let mut tip = MockTipChecker { grip_after_calls: usize::MAX, calls: 0 };
    let mut valves = MockValves { events: Vec::new() };
    let clock = FakeClock::default();
    let switch = VacuumSwitch { acquisition_grace: DurationNs::from_millis(50) };
    // The vacuum never asserts: the nozzle never reaches a part.
    let mut probe = MockVacuumProbe { position: position.clone(), grip_at_or_below: -100 };
    let seam = VacuumSeam {
        switch: &switch,
        probe: &mut probe,
        now_ns: &|| clock.now_ns.get(),
        sleep: &|d| {
            clock.now_ns.set(
                clock.now_ns.get() + u64::try_from(d.as_nanos()).unwrap_or(u64::MAX),
            );
        },
    };
    let err = teach_pick_depth(PickDepthTeach {
        router: &router,
        axis: &mut axis,
        measurer: &mut measurer,
        tip: &mut tip,
        valves: &mut valves,
        vacuum: Some(seam),
        head: NozzleIndex::new(4).unwrap(),
        head_id: HeadId(4),
        feeder,
        correction: None,
        nozzle_id: None,
        camera_station: None,
        safe_z_steps: 0,
        config: &PickDepthConfig {
            max_descent_steps: 30,
            require_camera: false,
            ..PickDepthConfig::default()
        },
        now_unix_ms: 1_700_000_000_001,
    })
    .expect_err("no grip at any depth must refuse");
    assert!(err.contains("no pick"), "{err}");
    assert_eq!(*position.lock().unwrap(), 0, "retracted to safe even on refusal");
    assert_eq!(axis.moves, vec![0, -10, -20, -30, 0], "park, three probes, retract");
    // Three candidates, each opened and closed: the valve is not left open
    // on a refusal either.
    assert_eq!(valves.events.len(), 6);
    assert_eq!(
        valves.events.iter().filter(|(_, s)| *s == ValveSignal::OPEN).count(),
        3
    );
    assert_eq!(
        valves.events.iter().filter(|(_, s)| *s == ValveSignal::CLOSED).count(),
        3
    );
}

#[test]
fn pick_depth_refuses_contradictory_evidence() {
    let guard = lock_guard();
    let Some((router, _zmc)) = router_with(&guard, MockZmc::new(0.0, 0.0)) else { return };
    let job = JobPlan::parse(INTERLEAVED.as_bytes()).expect("parses");
    let feeder = job.feeders.get(16).expect("feeder 16");
    let position = Arc::new(Mutex::new(0_i64));
    let mut axis = MockStepAxis::new(position.clone(), (-5000, 5000));
    let mut measurer = MockMeasurer::new(vec![Ok((-100.0, -400.0))]);
    // Vacuum says seated, the tip check never finds a part: contradictory.
    let mut tip = MockTipChecker { grip_after_calls: usize::MAX, calls: 0 };
    let mut valves = MockValves { events: Vec::new() };
    let clock = FakeClock::default();
    let switch = VacuumSwitch { acquisition_grace: DurationNs::from_millis(50) };
    let mut probe = MockVacuumProbe { position: position.clone(), grip_at_or_below: -50 };
    let seam = VacuumSeam {
        switch: &switch,
        probe: &mut probe,
        now_ns: &|| clock.now_ns.get(),
        sleep: &|d| {
            clock.now_ns.set(
                clock.now_ns.get() + u64::try_from(d.as_nanos()).unwrap_or(u64::MAX),
            );
        },
    };
    let err = teach_pick_depth(PickDepthTeach {
        router: &router,
        axis: &mut axis,
        measurer: &mut measurer,
        tip: &mut tip,
        valves: &mut valves,
        vacuum: Some(seam),
        head: NozzleIndex::new(4).unwrap(),
        head_id: HeadId(4),
        feeder,
        correction: None,
        nozzle_id: None,
        camera_station: Some((-300.0, -351.4)),
        safe_z_steps: 0,
        config: &PickDepthConfig::default(),
        now_unix_ms: 1_700_000_000_001,
    })
    .expect_err("contradictory evidence must refuse");
    assert!(err.contains("contradictory"), "{err}");
    // The cleanup closed the valve even on the contradictory refusal.
    assert_eq!(valves.events.last().map(|(_, s)| *s), Some(ValveSignal::CLOSED));
}

#[test]
fn pick_depth_refuses_a_safe_height_outside_the_limits() {
    let guard = lock_guard();
    let Some((router, _zmc)) = router_with(&guard, MockZmc::new(0.0, 0.0)) else { return };
    let job = JobPlan::parse(INTERLEAVED.as_bytes()).expect("parses");
    let feeder = job.feeders.get(16).expect("feeder 16");
    let position = Arc::new(Mutex::new(0_i64));
    // Soft limits (0, 100): the safe height 500 is outside them.
    let mut axis = MockStepAxis::new(position.clone(), (0, 100));
    let mut measurer = MockMeasurer::new(vec![Ok((-100.0, -400.0))]);
    let mut tip = MockTipChecker { grip_after_calls: 0, calls: 0 };
    let mut valves = MockValves { events: Vec::new() };
    let err = teach_pick_depth(PickDepthTeach {
        router: &router,
        axis: &mut axis,
        measurer: &mut measurer,
        tip: &mut tip,
        valves: &mut valves,
        vacuum: None,
        head: NozzleIndex::new(4).unwrap(),
        head_id: HeadId(4),
        feeder,
        correction: None,
        nozzle_id: None,
        camera_station: Some((-300.0, -351.4)),
        safe_z_steps: 500,
        config: &PickDepthConfig::default(),
        now_unix_ms: 1_700_000_000_001,
    })
    .expect_err("safe height outside the soft limits must refuse");
    assert!(err.contains("safe Z"), "{err}");
    assert!(axis.moves.is_empty(), "the axis never moved");
}

fn stored_correction(feeder: u8, dx: f64, dy: f64, part: &str, package: &str) -> smt_calibration::FeederCorrection {
    smt_calibration::FeederCorrection {
        feeder,
        dx_mm: dx,
        dy_mm: dy,
        part: part.to_owned(),
        package: package.to_owned(),
        measured_at_unix_ms: 1_700_000_000_000,
        measured_by: "teach-feeder".to_owned(),
    }
}

fn stored_depth(
    feeder: u8,
    head: u8,
    pick_z_steps: i64,
    part: &str,
    package: &str,
) -> smt_calibration::PickDepth {
    smt_calibration::PickDepth {
        feeder,
        head,
        nozzle_id: Some(503),
        pick_z_steps,
        safe_z_steps: 0,
        verified_by: smt_calibration::PickVerification::Vacuum,
        part: part.to_owned(),
        package: package.to_owned(),
        measured_at_unix_ms: 1_700_000_000_001,
        measured_by: "teach-depth".to_owned(),
    }
}

fn temp_store(name: &str) -> (CalibrationStore, std::path::PathBuf) {
    let dir = std::env::temp_dir().join(format!(
        "smt-calibration-test-{}-{name}",
        std::process::id()
    ));
    std::fs::create_dir_all(&dir).unwrap();
    let path = dir.join("calibration.json");
    let _ = std::fs::remove_file(&path);
    let _ = std::fs::remove_file(format!("{}.audit.jsonl", path.display()));
    let store = CalibrationStore::open(&path).expect("fresh store opens");
    (store, dir)
}

#[test]
fn apply_calibration_fills_calibrated_picks_and_refuses_the_rest() {
    let (mut store, dir) = temp_store("apply");
    store
        .record_feeder_correction(stored_correction(16, 0.3, -0.2, "R4K7", "0201"), "test")
        .unwrap();
    store
        .record_feeder_correction(stored_correction(18, 0.0, 0.1, "C1uF", "0201"), "test")
        .unwrap();
    // Feeder 16 has a depth; feeder 18 does not.
    store.record_pick_depth(stored_depth(16, 4, -50, "R4K7", "0201"), "test").unwrap();

    let job = JobPlan::parse(INTERLEAVED.as_bytes()).expect("parses");
    let seq = FileOrder.plan(&job);
    assert_eq!(seq.steps.len(), 4);
    let calibrated = apply_calibration(&job, seq, &store, None);
    assert!(calibrated.calibrated);
    assert_eq!(calibrated.refused_picks, 2, "both feeder-18 picks refuse");
    // R1, R2 (feeder 16): table + delta, taught depth.
    for step in calibrated.steps.iter().filter(|s| s.feeder == 16) {
        assert_eq!(step.pick_x_mm, Some(-99.7), "{}", step.refdes);
        assert_eq!(step.pick_y_mm, Some(-400.2), "{}", step.refdes);
        assert_eq!(step.pick_z_steps, Some(-50), "{}", step.refdes);
    }
    // C1, C2 (feeder 18): refused — all three pick fields None, step kept.
    for step in calibrated.steps.iter().filter(|s| s.feeder == 18) {
        assert_eq!(step.pick_x_mm, None, "{}", step.refdes);
        assert_eq!(step.pick_y_mm, None, "{}", step.refdes);
        assert_eq!(step.pick_z_steps, None, "{}", step.refdes);
    }
    assert_eq!(calibrated.steps.len(), 4, "refused steps are kept, not dropped");
    let _ = std::fs::remove_dir_all(dir);
}

#[test]
fn apply_calibration_invalidates_on_part_change() {
    let (mut store, dir) = temp_store("part-change");
    store
        .record_feeder_correction(stored_correction(16, 0.3, -0.2, "R4K7", "0201"), "test")
        .unwrap();
    store.record_pick_depth(stored_depth(16, 4, -50, "R4K7", "0201"), "test").unwrap();

    // The same feeder now loads R9K9: the correction and the depth were
    // measured for R4K7 and must not be used.
    let changed = INTERLEAVED.replace("0201/R4K7", "0201/R9K9");
    let job = JobPlan::parse(changed.as_bytes()).expect("parses");
    let seq = FileOrder.plan(&job);
    let calibrated = apply_calibration(&job, seq, &store, None);
    assert_eq!(calibrated.refused_picks, 4, "every pick refuses on a part change");
    assert!(calibrated.steps.iter().all(|s| s.pick_x_mm.is_none()));
    let diagnosis = diagnose(&job, &store, None);
    assert_eq!(diagnosis.len(), 2);
    assert_eq!(diagnosis[0].status, CalibrationStatus::PartChanged);
    assert_eq!(diagnosis[0].feeder, 16);
    // Feeder 18 has no correction recorded in this test at all.
    assert_eq!(diagnosis[1].status, CalibrationStatus::FeederUnmeasured);
    assert_eq!(diagnosis[1].feeder, 18);
    let _ = std::fs::remove_dir_all(dir);
}

#[test]
fn diagnose_reports_statuses() {
    let (mut store, dir) = temp_store("diagnose");
    store
        .record_feeder_correction(stored_correction(16, 0.3, -0.2, "R4K7", "0201"), "test")
        .unwrap();
    store.record_pick_depth(stored_depth(16, 4, -50, "R4K7", "0201"), "test").unwrap();
    store
        .record_feeder_correction(stored_correction(18, 0.0, 0.1, "C1uF", "0201"), "test")
        .unwrap();
    let job = JobPlan::parse(INTERLEAVED.as_bytes()).expect("parses");
    let diagnosis = diagnose(&job, &store, None);
    assert_eq!(diagnosis.len(), 2, "one entry per (feeder, head) pair");
    assert_eq!(diagnosis[0].feeder, 16);
    assert_eq!(diagnosis[0].head, 4);
    assert_eq!(diagnosis[0].status, CalibrationStatus::Calibrated);
    assert_eq!(diagnosis[1].feeder, 18);
    assert_eq!(diagnosis[1].status, CalibrationStatus::DepthUntaught);
    let _ = std::fs::remove_dir_all(dir);
}

#[test]
fn store_round_trip_and_refuses_corrupt_files() {
    let (mut store, dir) = temp_store("store");
    store
        .record_feeder_correction(stored_correction(16, 0.3, -0.2, "R4K7", "0201"), "test")
        .unwrap();
    store.record_pick_depth(stored_depth(16, 4, -50, "R4K7", "0201"), "test").unwrap();
    let path = store.path().to_owned();
    drop(store);

    let reopened = CalibrationStore::open(&path).expect("reopens");
    assert_eq!(reopened.feeder_correction_count(), 1);
    assert_eq!(reopened.pick_depth_count(), 1);
    assert_eq!(reopened.feeder_correction(16).unwrap().dx_mm, 0.3);
    assert_eq!(reopened.pick_depth(16, 4).unwrap().pick_z_steps, -50);
    // The audit log holds one line per mutation.
    let audit = std::fs::read_to_string(reopened.audit_path()).unwrap();
    assert_eq!(audit.lines().count(), 2);
    assert!(audit.contains("feeder_correction"));
    assert!(audit.contains("pick_depth"));

    // A wrong version is refused, never migrated silently.
    std::fs::write(
        &path,
        serde_json::json!({"format": "smt-calibration", "version": 2, "feeders": [], "pick_depths": []}).to_string(),
    )
    .unwrap();
    let err = CalibrationStore::open(&path).expect_err("version 2 must refuse");
    assert!(err.to_string().contains("version"), "{err}");

    // A duplicate (feeder, head) depth is refused.
    std::fs::write(
        &path,
        serde_json::json!({"format": "smt-calibration", "version": 1, "feeders": [], "pick_depths": [
            stored_depth(16, 4, -50, "R4K7", "0201"),
            stored_depth(16, 4, -60, "R4K7", "0201"),
        ]}).to_string(),
    )
    .unwrap();
    let err = CalibrationStore::open(&path).expect_err("duplicate depth must refuse");
    assert!(err.to_string().contains("duplicate"), "{err}");

    // A feeder outside 1..=80 is refused.
    std::fs::write(
        &path,
        serde_json::json!({"format": "smt-calibration", "version": 1, "feeders": [
            stored_correction(99, 0.0, 0.0, "R4K7", "0201"),
        ], "pick_depths": []}).to_string(),
    )
    .unwrap();
    let err = CalibrationStore::open(&path).expect_err("feeder 99 must refuse");
    assert!(err.to_string().contains("outside"), "{err}");
    let _ = std::fs::remove_dir_all(dir);
}

/// A fake head board: answers `z,<steps>,s` telemetry for the steps it was
/// commanded, so the `RouterStepAxis` settle wait can be exercised on
/// loopback. It replies only to head-lift datagrams (`00<steps><letter>`).
struct FakeHeadBoard {
    received: Arc<Mutex<Vec<Vec<u8>>>>,
    stop: Arc<AtomicBool>,
    handle: Option<std::thread::JoinHandle<()>>,
}

impl FakeHeadBoard {
    fn start() -> Option<Self> {
        let sock = UdpSocket::bind((Ipv4Addr::new(127, 0, 0, 1), 2000)).ok()?;
        sock.set_read_timeout(Some(Duration::from_millis(100))).ok()?;
        let received = Arc::new(Mutex::new(Vec::new()));
        let stop = Arc::new(AtomicBool::new(false));
        let received_thread = received.clone();
        let stop_thread = stop.clone();
        let handle = std::thread::spawn(move || {
            let mut buf = [0u8; 256];
            while !stop_thread.load(Ordering::Relaxed) {
                match sock.recv_from(&mut buf) {
                    Ok((n, from)) => {
                        let datagram = buf[..n].to_vec();
                        received_thread.lock().unwrap().push(datagram.clone());
                        // `00<steps><letter>`: reply with the commanded steps
                        // as the board's measured position.
                        if datagram.len() >= 4 && datagram.starts_with(b"00") {
                            let body = &datagram[2..datagram.len() - 1];
                            if let Ok(text) = std::str::from_utf8(body) {
                                if let Ok(steps) = text.parse::<i64>() {
                                    let reply = format!("z,{steps},s");
                                    let _ = sock.send_to(reply.as_bytes(), from);
                                }
                            }
                        }
                    }
                    Err(_) => {}
                }
            }
        });
        Some(Self { received, stop, handle: Some(handle) })
    }
}

impl Drop for FakeHeadBoard {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::Relaxed);
        if let Some(handle) = self.handle.take() {
            let _ = handle.join();
        }
    }
}

#[test]
fn router_step_axis_moves_and_settles_against_a_fake_head_board() {
    if !udp_send_works() { return; }
    let guard = lock_guard();
    let Some(board) = FakeHeadBoard::start() else { return };
    let Some((router, _zmc)) = router_with(&guard, MockZmc::new(0.0, 0.0)) else { return };
    let mut axis = RouterStepAxis::new(
        &router,
        NozzleIndex::new(1).unwrap(),
        -5000,
        5000,
        0,
        5,
        Duration::from_secs(5),
    )
    .expect("limits valid");
    // A move inside the limits: the board is commanded `00-300A` and answers
    // `z,-300,s`, so the settle wait succeeds.
    axis.move_to_step_and_settle(-300).expect("move settles");
    std::thread::sleep(Duration::from_millis(150));
    let received = board.received.lock().unwrap();
    assert!(
        received.iter().any(|d| d == b"00-300A"),
        "head lift datagram sent: {received:?}"
    );
    drop(received);
    // A move outside the limits is refused before anything is sent.
    let before = board.received.lock().unwrap().len();
    let err = axis.move_to_step_and_settle(99_999).expect_err("outside the limits");
    assert!(err.contains("outside soft limits"), "{err}");
    assert_eq!(
        board.received.lock().unwrap().len(),
        before,
        "no datagram for a refused move"
    );
}
