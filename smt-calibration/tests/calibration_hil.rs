//! HIL-style tests for `smt-calibration`: the teach routines against in-memory
//! fakes (the `vision_hil.rs` mock pattern), the bank store against temp
//! SQLite files, and the `RouterStepAxis` against a fake head board on
//! loopback UDP.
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
    apply_bounce_event, apply_calibration, diagnose, gate_job, record_pick_result, teach_feeder,
    teach_pick_depth, BankStore, CalibrationStatus, FeederAdvancer, FeederTeachConfig,
    PickDepthConfig, PickDepthTeach, PositionMeasurer, RouterStepAxis, TipChecker, VacuumProbe,
    VacuumSeam, ValveControl,
};
use smt_contract::feeder_bank::{FeederBank, FeederSlotState, PickDepth};
use smt_contract::pneumatic::{HeadId, VacuumSwitch};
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
fn router_with(_guard: &MutexGuard<'_, ()>, zmc: MockZmc) -> Option<(MachineRouter, Arc<MockZmc>)> {
    let link =
        MachineLink::connect(Ipv4Addr::new(127, 0, 0, 1), Ipv4Addr::new(127, 0, 0, 1)).ok()?;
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
        self.script.get(idx).cloned().ok_or_else(|| "mock measurer script exhausted".to_owned())?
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
        legacy_pick_z_mm: -25.0,
        pick_angle_deg: 0.0,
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
fn teach_feeder_records_the_measured_pick_point() {
    let guard = lock_guard();
    let Some((router, _zmc)) = router_with(&guard, MockZmc::new(0.0, 0.0)) else { return };
    // Table (-100, -400); the camera measures (-99.7, -400.2): the tape sits
    // 0.3 mm right and 0.2 mm low of its stored position.
    let mut measurer =
        MockMeasurer::new(vec![Ok((-99.7, -400.2)), Ok((-99.7, -400.2)), Ok((-99.7, -400.2))]);
    let mut advancer = MockAdvancer { advanced: Vec::new(), refuse: false };
    let measured = teach_feeder(
        &router,
        &mut measurer,
        &mut advancer,
        &slot(16, Some("R4K7"), Some("0201"), -100.0, -400.0),
        &FeederTeachConfig::default(),
        1_700_000_000_000,
    )
    .expect("teach succeeds");
    assert_eq!(measured.feeder, 16);
    assert!((measured.pick_x_mm - -99.7).abs() < 1e-9, "x {}", measured.pick_x_mm);
    assert!((measured.pick_y_mm - -400.2).abs() < 1e-9, "y {}", measured.pick_y_mm);
    assert_eq!(measured.part, "R4K7");
    assert_eq!(measured.package, "0201");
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
            clock.now_ns.set(clock.now_ns.get() + u64::try_from(d.as_nanos()).unwrap_or(u64::MAX));
        },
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
        pick_point: (-99.7, -400.2),
        camera_station: None,
        safe_z_steps: 0,
        config: &PickDepthConfig { require_camera: false, ..PickDepthConfig::default() },
        now_unix_ms: 1_700_000_000_001,
    })
    .expect("vacuum teach succeeds");
    // The vacuum asserts once the nozzle reaches -50: the first gripping
    // depth is -50 (safe 0, down is decreasing, 10-step increments).
    assert!(
        matches!(
            &outcome.depth,
            PickDepth::TaughtSteps {
                baseline_steps: -50,
                deepest_safe_steps: -50,
                vacuum_verified: true,
                ..
            }
        ),
        "depth {:?}",
        outcome.depth
    );
    assert_eq!(outcome.verified_by, smt_calibration::PickVerification::Vacuum);
    assert!(outcome.vacuum_verified);
    assert!(!outcome.camera_verified);
    // No operator ceiling was given, so the taught depth itself is the
    // ceiling: nothing may ever descend deeper than the measured grip point.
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
    assert_eq!(valves.events.iter().filter(|(_, s)| *s == ValveSignal::OPEN).count(), 5);
    assert_eq!(valves.events.iter().filter(|(_, s)| *s == ValveSignal::CLOSED).count(), 5);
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
        pick_point: (-100.0, -400.0),
        camera_station: Some((-300.0, -351.4)),
        safe_z_steps: 0,
        config: &PickDepthConfig::default(),
        now_unix_ms: 1_700_000_000_001,
    })
    .expect("camera-only teach succeeds");
    assert!(
        matches!(&outcome.depth, PickDepth::TaughtSteps { baseline_steps: -80, .. }),
        "depth {:?}",
        outcome.depth
    );
    assert!(!outcome.vacuum_verified);
    assert!(outcome.camera_verified);
    assert_eq!(outcome.verified_by, smt_calibration::PickVerification::Camera);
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
            clock.now_ns.set(clock.now_ns.get() + u64::try_from(d.as_nanos()).unwrap_or(u64::MAX));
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
        pick_point: (-100.0, -400.0),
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
    assert_eq!(valves.events.iter().filter(|(_, s)| *s == ValveSignal::OPEN).count(), 3);
    assert_eq!(valves.events.iter().filter(|(_, s)| *s == ValveSignal::CLOSED).count(), 3);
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
            clock.now_ns.set(clock.now_ns.get() + u64::try_from(d.as_nanos()).unwrap_or(u64::MAX));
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
        pick_point: (-100.0, -400.0),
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
        pick_point: (-100.0, -400.0),
        camera_station: Some((-300.0, -351.4)),
        safe_z_steps: 500,
        config: &PickDepthConfig::default(),
        now_unix_ms: 1_700_000_000_001,
    })
    .expect_err("safe height outside the soft limits must refuse");
    assert!(err.contains("safe Z"), "{err}");
    assert!(axis.moves.is_empty(), "the axis never moved");
}

#[test]
fn pick_depth_refuses_above_deepest_safe_steps() {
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
    // The vacuum asserts at -50, but the operator's ceiling is -40: the
    // grip depth is deeper than the ceiling permits, so the teach must
    // refuse rather than record a depth the gate would never admit.
    let mut probe = MockVacuumProbe { position: position.clone(), grip_at_or_below: -50 };
    let seam = VacuumSeam {
        switch: &switch,
        probe: &mut probe,
        now_ns: &|| clock.now_ns.get(),
        sleep: &|d| {
            clock.now_ns.set(clock.now_ns.get() + u64::try_from(d.as_nanos()).unwrap_or(u64::MAX));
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
        pick_point: (-100.0, -400.0),
        camera_station: None,
        safe_z_steps: 0,
        config: &PickDepthConfig {
            deepest_safe_steps: Some(-40),
            require_camera: false,
            ..PickDepthConfig::default()
        },
        now_unix_ms: 1_700_000_000_001,
    })
    .expect_err("a grip below the ceiling must refuse");
    assert!(err.contains("no pick"), "{err}");
    // The search stopped at the ceiling: the axis never went below -40,
    // and it retracted to safe.
    assert!(axis.moves.iter().all(|m| *m >= -40), "moves {:?}", axis.moves);
    assert_eq!(*position.lock().unwrap(), 0, "retracted to safe even on refusal");
}

#[test]
fn pick_depth_refuses_a_wrong_signed_ceiling_before_any_motion() {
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
    let mut probe = MockVacuumProbe { position: position.clone(), grip_at_or_below: -50 };
    let seam = VacuumSeam {
        switch: &switch,
        probe: &mut probe,
        now_ns: &|| clock.now_ns.get(),
        sleep: &|d| {
            clock.now_ns.set(clock.now_ns.get() + u64::try_from(d.as_nanos()).unwrap_or(u64::MAX));
        },
    };
    // A positive ceiling with descend_sign -1 is a sign error (a forgotten
    // minus in --deepest-safe-z-steps, or a focus_z_steps value pasted as a
    // ceiling): the teach must refuse BEFORE any motion, not clamp it and
    // not probe toward an inverted bound.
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
        pick_point: (-100.0, -400.0),
        camera_station: None,
        safe_z_steps: 0,
        config: &PickDepthConfig {
            deepest_safe_steps: Some(60),
            require_camera: false,
            ..PickDepthConfig::default()
        },
        now_unix_ms: 1_700_000_000_001,
    })
    .expect_err("a positive ceiling must refuse before any motion");
    assert!(err.contains("wrong sign"), "{err}");
    assert!(err.contains("deepest-safe-z-steps"), "{err}");
    assert!(axis.moves.is_empty(), "the axis never moved: {:?}", axis.moves);
    assert_eq!(*position.lock().unwrap(), 0, "never left safe");
}

/// A bank with feeder 16 fully calibrated (measured pick point + taught
/// depth, ceiling -100) and feeder 18 measured only (no depth).
fn calibrated_bank() -> FeederBank {
    let mut bank = FeederBank::default();
    bank.upsert(FeederSlotState::seeded(16, Some((-100.0, -400.0)), Some("R4K7".to_owned())));
    bank.upsert(FeederSlotState::seeded(18, Some((-200.0, -400.0)), Some("C1uF".to_owned())));
    assert!(bank.record_measurement(16, -99.7, -400.2, 1_700_000_000_000, "teach-feeder"));
    assert!(bank.record_measurement(18, -200.0, -399.9, 1_700_000_000_000, "teach-feeder"));
    assert!(bank.record_depth(
        16,
        PickDepth::TaughtSteps {
            baseline_steps: -50,
            deepest_safe_steps: -100,
            per_head_trim_steps: Default::default(),
            vacuum_verified: true,
        },
        1_700_000_000_001,
    ));
    bank
}

/// Both feeders fully calibrated — the bank a job arms against.
fn fully_calibrated_bank() -> FeederBank {
    let mut bank = calibrated_bank();
    assert!(bank.record_depth(
        18,
        PickDepth::TaughtSteps {
            baseline_steps: -55,
            deepest_safe_steps: -100,
            per_head_trim_steps: Default::default(),
            vacuum_verified: true,
        },
        1_700_000_000_001,
    ));
    bank
}

fn temp_bank(name: &str) -> (BankStore, std::path::PathBuf) {
    let dir =
        std::env::temp_dir().join(format!("smt-calibration-test-{}-{name}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let path = dir.join("calibration.db");
    let _ = std::fs::remove_file(&path);
    let store = BankStore::open(&path).expect("fresh store opens");
    (store, dir)
}

#[test]
fn apply_calibration_fills_calibrated_picks_and_refuses_the_rest() {
    let bank = calibrated_bank();
    let job = JobPlan::parse(INTERLEAVED.as_bytes()).expect("parses");
    let seq = FileOrder.plan(&job);
    assert_eq!(seq.steps.len(), 4);
    let calibrated = apply_calibration(&job, seq, &bank);
    assert!(calibrated.calibrated);
    assert_eq!(calibrated.refused_picks, 2, "both feeder-18 picks refuse");
    // R1, R2 (feeder 16): measured pick point, taught depth.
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
}

#[test]
fn apply_calibration_invalidates_on_part_change() {
    let bank = calibrated_bank();
    // The same feeder now loads R9K9: the measurement and the depth were
    // recorded for R4K7 and must not be used.
    let changed = INTERLEAVED.replace("0201/R4K7", "0201/R9K9");
    let job = JobPlan::parse(changed.as_bytes()).expect("parses");
    let seq = FileOrder.plan(&job);
    let calibrated = apply_calibration(&job, seq, &bank);
    assert_eq!(calibrated.refused_picks, 4, "every pick refuses on a part change");
    assert!(calibrated.steps.iter().all(|s| s.pick_x_mm.is_none()));
    let diagnosis = diagnose(&job, &bank);
    assert_eq!(diagnosis.len(), 2);
    let first = diagnosis.first().expect("two pairs diagnosed");
    assert_eq!(first.status, CalibrationStatus::PartChanged);
    assert_eq!(first.feeder, 16);
    // Feeder 18 has no depth taught in this test at all.
    let second = diagnosis.get(1).expect("two pairs diagnosed");
    assert_eq!(second.status, CalibrationStatus::DepthUntaught);
    assert_eq!(second.feeder, 18);
}

#[test]
fn diagnose_reports_statuses() {
    let bank = calibrated_bank();
    let job = JobPlan::parse(INTERLEAVED.as_bytes()).expect("parses");
    let diagnosis = diagnose(&job, &bank);
    assert_eq!(diagnosis.len(), 2, "one entry per (feeder, head) pair");
    let first = diagnosis.first().expect("two pairs diagnosed");
    assert_eq!(first.feeder, 16);
    assert_eq!(first.head, 4);
    assert_eq!(first.status, CalibrationStatus::Calibrated);
    let second = diagnosis.get(1).expect("two pairs diagnosed");
    assert_eq!(second.feeder, 18);
    assert_eq!(second.status, CalibrationStatus::DepthUntaught);
}

#[test]
fn gate_job_refuses_uncalibrated_slots_and_passes_when_calibrated() {
    let job = JobPlan::parse(INTERLEAVED.as_bytes()).expect("parses");
    // A fresh store seeded from the job: both slots are NotMeasured, so the
    // gate refuses both.
    let (store, dir) = temp_bank("gate-fresh");
    let bank = store.load_bank_for_job(&job, 1_700_000_000_000).expect("seeds from job");
    let refusals = gate_job(&job, &bank);
    assert_eq!(refusals.len(), 2, "both slots refuse: {refusals:?}");
    assert!(refusals.iter().all(|r| !r.describe().is_empty()), "every refusal says why");
    assert_eq!(refusals.first().expect("two refusals").slot(), 16);
    assert_eq!(refusals.get(1).expect("two refusals").slot(), 18);
    let _ = std::fs::remove_dir_all(dir);

    // The same job against the fully calibrated bank arms.
    let bank = fully_calibrated_bank();
    assert!(gate_job(&job, &bank).is_empty(), "calibrated job arms");
}

#[test]
fn swap_reload_bounce_and_failures_invalidate() {
    let job = JobPlan::parse(INTERLEAVED.as_bytes()).expect("parses");
    let mut bank = fully_calibrated_bank();
    assert!(gate_job(&job, &bank).is_empty(), "starts calibrated");

    // A reel reload (same feeder, new part) invalidates the slot; the other
    // slot is untouched.
    bank.notify_slot_loaded(16, None, Some("R9K9".to_owned()), 1_700_000_000_002);
    let refusals = gate_job(&job, &bank);
    assert_eq!(refusals.len(), 1, "only the reloaded slot refuses: {refusals:?}");
    let refusal = refusals.first().expect("one refusal");
    assert_eq!(refusal.slot(), 16);
    assert!(refusal.describe().contains("R9K9"), "{}", refusal.describe());

    // Re-teach the slot — but first the feeder must hold R4K7 again: a
    // re-measured XY does not change what is loaded, and the gate refuses
    // R4K7 picks from a slot holding R9K9.
    bank.notify_slot_loaded(16, None, Some("R4K7".to_owned()), 1_700_000_000_003);
    assert!(bank.record_measurement(16, -99.7, -400.2, 1_700_000_000_004, "teach-feeder"));
    assert!(bank.record_depth(
        16,
        PickDepth::TaughtSteps {
            baseline_steps: -50,
            deepest_safe_steps: -100,
            per_head_trim_steps: Default::default(),
            vacuum_verified: true,
        },
        1_700_000_000_005,
    ));
    assert!(gate_job(&job, &bank).is_empty(), "re-taught slot arms again");
    assert!(apply_bounce_event(&mut bank, 1_700_000_000_006), "bounce invalidated slots");
    assert_eq!(gate_job(&job, &bank).len(), 2, "bounce quarantines every slot");

    // Re-teach again, then three consecutive pick failures quarantine one
    // slot (Axiom A9); two failures and a success do not.
    assert!(bank.record_measurement(16, -99.7, -400.2, 1_700_000_000_007, "teach-feeder"));
    assert!(bank.record_depth(
        16,
        PickDepth::TaughtSteps {
            baseline_steps: -50,
            deepest_safe_steps: -100,
            per_head_trim_steps: Default::default(),
            vacuum_verified: true,
        },
        1_700_000_000_008,
    ));
    assert!(bank.record_measurement(18, -200.0, -399.9, 1_700_000_000_007, "teach-feeder"));
    assert!(bank.record_depth(
        18,
        PickDepth::TaughtSteps {
            baseline_steps: -55,
            deepest_safe_steps: -100,
            per_head_trim_steps: Default::default(),
            vacuum_verified: true,
        },
        1_700_000_000_008,
    ));
    assert!(gate_job(&job, &bank).is_empty(), "both re-taught");
    assert!(!record_pick_result(&mut bank, 16, false, 1_700_000_000_009));
    assert!(!record_pick_result(&mut bank, 16, false, 1_700_000_000_010));
    assert!(
        !record_pick_result(&mut bank, 16, true, 1_700_000_000_011),
        "a success resets the streak"
    );
    assert!(!record_pick_result(&mut bank, 16, false, 1_700_000_000_012));
    assert!(!record_pick_result(&mut bank, 16, false, 1_700_000_000_013));
    assert!(
        record_pick_result(&mut bank, 16, false, 1_700_000_000_014),
        "third consecutive failure quarantines"
    );
    let refusals = gate_job(&job, &bank);
    assert_eq!(refusals.len(), 1, "only the quarantined slot refuses: {refusals:?}");
    assert_eq!(refusals.first().expect("one refusal").slot(), 16);
}

#[test]
fn focus_trims_come_from_bottom_camera_focus_deltas() {
    use smt_vision::settings::{CameraSettings, SettingsRepository};

    let (_store, dir) = temp_bank("focus-trims");
    let path = dir.join("calibration.db");
    // No focus data yet: no trims are invented.
    let store = BankStore::open(&path).expect("opens");
    assert!(store.focus_trims(4).expect("reads").is_empty(), "no focus data, no trims");
    drop(store);

    // Bottom-camera focus per head: head 4 at 600 (the reference), head 5
    // at 615, head 6 at 580.
    let repo = SettingsRepository::open(&path).expect("opens");
    for (head, focus) in [(4_i64, 600_i64), (5, 615), (6, 580)] {
        repo.save(&CameraSettings {
            camera_id: "bottom_component".to_owned(),
            context_id: format!("nozzle:{head}"),
            exposure_us: 4000.0,
            gain_db: 0.0,
            focus_z_steps: focus,
            led_on: true,
            last_focus_score: 1000.0,
            updated_at_unix_ms: 1_700_000_000_000,
            calibrated_by: "test".to_owned(),
        })
        .expect("saves focus");
    }
    drop(repo);

    let store = BankStore::open(&path).expect("reopens");
    let trims = store.focus_trims(4).expect("reads");
    assert_eq!(trims.len(), 2, "heads 5 and 6 only — the reference head's trim is 0");
    assert_eq!(trims.get(&HeadId(5)), Some(&15));
    assert_eq!(trims.get(&HeadId(6)), Some(&-20));
    // A reference head with no focus data yields no trims at all.
    assert!(store.focus_trims(9).expect("reads").is_empty());
    let _ = std::fs::remove_dir_all(dir);
}

#[test]
fn bank_store_round_trip_and_job_seeding() {
    let (mut store, dir) = temp_bank("round-trip");
    let bank = calibrated_bank();
    for slot in bank.slots().map(|s| s.slot).collect::<Vec<u8>>() {
        let state = bank.get(slot).expect("slot present").clone();
        store.save_slot(&state).expect("saves");
    }
    drop(bank);
    drop(store);

    let store = BankStore::open(&dir.join("calibration.db")).expect("reopens");
    let bank = store.load_bank().expect("loads");
    let pick = bank.admits(16, "R4K7", HeadId(4)).expect("feeder 16 admits after reopen");
    assert_eq!(pick.x_mm, -99.7);
    assert_eq!(pick.y_mm, -400.2);
    assert_eq!(pick.z_steps, -50);
    assert!(bank.admits(18, "C1uF", HeadId(4)).is_err(), "feeder 18 still has no depth");

    // Seeding from a job whose slot 16 now loads a different part
    // invalidates it in memory only — the stored bank still admits R4K7.
    let changed = INTERLEAVED.replace("0201/R4K7", "0201/R9K9");
    let job = JobPlan::parse(changed.as_bytes()).expect("parses");
    let seeded = store.load_bank_for_job(&job, 1_700_000_000_002).expect("seeds");
    assert!(seeded.admits(16, "R9K9", HeadId(4)).is_err(), "seeded bank refuses the new part");
    let stored = store.load_bank().expect("reloads stored bank");
    assert!(stored.admits(16, "R4K7", HeadId(4)).is_ok(), "the store itself is untouched");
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
                if let Ok((n, from)) = sock.recv_from(&mut buf) {
                    // `recv_from` guarantees n <= the buffer length.
                    let datagram = buf.get(..n).expect("recv length within buffer").to_vec();
                    received_thread.lock().unwrap().push(datagram.clone());
                    // `00<steps><letter>`: reply with the commanded steps
                    // as the board's measured position.
                    if datagram.len() >= 4 && datagram.starts_with(b"00") {
                        let body = datagram.get(2..datagram.len() - 1).expect("length checked");
                        if let Ok(text) = std::str::from_utf8(body) {
                            if let Ok(steps) = text.parse::<i64>() {
                                let reply = format!("z,{steps},s");
                                let _ = sock.send_to(reply.as_bytes(), from);
                            }
                        }
                    }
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
    if !udp_send_works() {
        return;
    }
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
    assert!(received.iter().any(|d| d == b"00-300A"), "head lift datagram sent: {received:?}");
    drop(received);
    // A move outside the limits is refused before anything is sent.
    let before = board.received.lock().unwrap().len();
    let err = axis.move_to_step_and_settle(99_999).expect_err("outside the limits");
    assert!(err.contains("outside soft limits"), "{err}");
    assert_eq!(board.received.lock().unwrap().len(), before, "no datagram for a refused move");
}
