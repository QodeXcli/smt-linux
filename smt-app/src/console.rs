//! The operator console's backend: what each control is, and what it is allowed to do.
//!
//! `smt-ui` renders and routes; every decision about whether an action may run is here.
//!
//! ## ⚠⚠ Safety — this is the surface an operator touches
//!
//! Single-channel safety wiring, no external device monitoring, no guard interlock, and
//! **the E-stop needs a person**. `SafetyResidual::AS_BUILT` is unchanged by this file,
//! which adds a way to *reach* the machine and no way to make it safer. The console
//! renders those residuals in its footer on every page.
//!
//! Four rules this file keeps:
//!
//! - ⚠ **Nothing here moves the machine today.** Every control that would energise, pulse
//!   or actuate is reported `Availability::Blocked` with the precise thing that is
//!   missing. That is the machine's real state, not caution for its own sake: no UDP link
//!   is configured, the pulses/mm scale is unmeasured, and `LivePermit` refuses.
//! - ⚠ **A disabled button is a courtesy, never a guard.** `MachineConsole::act` is the
//!   guard, and it refuses by action name whatever the page rendered.
//! - ⚠ **The stop is never gated**, is attempted against all three controllers whatever
//!   any one of them does, and reports a failed send as *unknown* rather than as "did not
//!   stop" — `smt_link::stop`.
//! - ✓ **The camera panes are live** as of 2026-10-05, through `smt-mvs-ffi`. ⚠ A pane
//!   that is *not* live still says why — a missing MVS runtime, a camera that did not
//!   enumerate, or a serial nobody has configured. ⚠⚠ And a pane is bound to a camera by
//!   **serial number only**: the two cameras point in opposite directions and swapping
//!   them would invert every placement correction, so an unconfigured pane reports that
//!   rather than taking the first camera it finds. See `crate::config::CamerasConfig`.

use std::collections::HashMap;
use std::net::{Ipv4Addr, SocketAddr, UdpSocket};
use std::sync::Mutex;
use std::time::Duration;

use smt_link::stop::{fan_out, StopTarget};
use smt_link::udp::encode_soft_stop_all;
use smt_link::zmc::gantry::MoveProfile;
use smt_ui::state::{
    ActionOutcome, Availability, ConsoleState, Control, ControlGroup, NextStep, ProgramView,
};
use smt_ui::{ConsoleBackend, FrameSource};

use crate::config::AppConfig;
use crate::gates;
use crate::pipeline::{self, Strategy};
use crate::zmc_probe;
use crate::zmc_run;

/// How long the console waits for a stop datagram to leave the socket.
const STOP_SEND_TIMEOUT: Duration = Duration::from_millis(300);

/// What the console has computed so far. Everything in here is derived; nothing is state
/// the machine holds.
#[derive(Debug, Default)]
struct Cache {
    job: Option<crate::report::JobSummary>,
    plan: Option<crate::report::PlanSummary>,
    placed: u64,
    production_ready: bool,
    commanded_motion_s: Option<f64>,
    throughput: Option<String>,
    last: Option<ActionOutcome>,
}

/// The console's backend.
pub struct MachineConsole {
    cfg: AppConfig,
    cache: Mutex<Cache>,
    cameras: Vec<Box<dyn FrameSource>>,
}

impl MachineConsole {
    /// Build a console over this configuration.
    ///
    /// Nothing is loaded here: the first `program.reload` does that, so a console opens
    /// even when the job file is missing and says so rather than failing to start.
    #[must_use]
    pub fn new(cfg: AppConfig) -> Self {
        // ✓ The panes come from the real MVS binding as of 2026-10-05. Each one is live
        // where the camera is reachable and its serial is configured, and otherwise is a
        // panel of text naming exactly what is missing — a missing SDK, a camera that did
        // not enumerate, or a serial nobody has set. ⚠ `smt_mvs_ffi::panes` never guesses
        // which camera is which; see `crate::config::CamerasConfig`.
        let cameras = smt_mvs_ffi::panes(&cfg.cameras.binding());
        MachineConsole { cfg, cache: Mutex::new(Cache::default()), cameras }
    }

    /// A console whose panes are given rather than discovered — for tests, and for a
    /// host that should not touch the cameras at all.
    #[must_use]
    pub fn with_cameras(cfg: AppConfig, cameras: Vec<Box<dyn FrameSource>>) -> Self {
        MachineConsole { cfg, cache: Mutex::new(Cache::default()), cameras }
    }

    /// Load the job and build the plan.
    fn reload_program(&self) -> ActionOutcome {
        let job = match pipeline::load_job(&self.cfg.job_file) {
            Ok(j) => j,
            Err(e) => {
                return ActionOutcome::refused("program.reload", "برنامه خوانده نشد")
                    .with_detail([e.to_string()])
            }
        };
        let summary = pipeline::summarize_job(&job);
        let planned = match pipeline::build_plan(&self.cfg, &job, Strategy::GroupByFeeder) {
            Ok(p) => p,
            Err(e) => {
                return ActionOutcome::refused("program.reload", "برنامه‌ریزی مسیر ممکن نشد")
                    .with_detail([e.to_string()])
            }
        };
        let placed = planned.plan.placed as u64;
        let ready = planned.plan.is_production_ready();
        let defects = summary.defects.len();

        let mut cache = self.cache.lock().unwrap_or_else(|e| e.into_inner());
        cache.job = Some(summary);
        cache.plan = Some(planned.summary.clone());
        cache.placed = placed;
        cache.production_ready = ready;

        ActionOutcome::ok(
            "program.reload",
            format!("برنامه خوانده شد: {placed} نشاندن، {defects} ایراد"),
        )
    }

    /// Cost the plan's X/Y path against the simulated controller.
    fn dry_run(&self) -> ActionOutcome {
        let job = match pipeline::load_job(&self.cfg.job_file) {
            Ok(j) => j,
            Err(e) => {
                return ActionOutcome::refused("zmc.dry-run", "برنامه خوانده نشد")
                    .with_detail([e.to_string()])
            }
        };
        let planned = match pipeline::build_plan(&self.cfg, &job, Strategy::GroupByFeeder) {
            Ok(p) => p,
            Err(e) => {
                return ActionOutcome::refused("zmc.dry-run", "برنامه‌ریزی مسیر ممکن نشد")
                    .with_detail([e.to_string()])
            }
        };
        let placed = planned.plan.placed as u64;
        let profile = MoveProfile { speed_mm_s: 400.0, accel_mm_s2: 4000.0, decel_mm_s2: 4000.0 };
        let summary =
            zmc_run::zmc_dry_run(&planned.plan.program, placed, zmc_run::as_built_config(profile));

        let mut detail: Vec<String> = Vec::new();
        detail.push(format!("مقیاس: {}", summary.scale));
        detail.push(format!(
            "{} حرکت از {} پذیرفته شد، {} فرمان",
            summary.moves_accepted, summary.moves_requested, summary.commands
        ));
        detail.extend(summary.errors.iter().cloned());
        detail.push(String::from("--- رونوشت فرمان‌ها ---"));
        detail.extend(summary.transcript_head.iter().cloned());

        let motion = summary.commanded_motion_s;
        let throughput = summary.predicted_throughput.clone();
        {
            let mut cache = self.cache.lock().unwrap_or_else(|e| e.into_inner());
            cache.commanded_motion_s = Some(motion);
            cache.throughput = Some(throughput);
            cache.placed = placed;
        }

        ActionOutcome::ok(
            "zmc.dry-run",
            format!("اجرای خشک تمام شد: {:.1} ثانیه حرکت فرمان‌داده‌شده", motion),
        )
        .with_detail(detail)
    }

    /// Read the controller over the real library, commanding nothing.
    fn probe(&self) -> ActionOutcome {
        let address = smt_zmc_ffi::DEFAULT_ZMC_ADDRESS;
        let summary = match smt_zmc_ffi::ZmcLiveConsole::open(
            address,
            smt_zmc_ffi::ZmcLiveConsole::DEFAULT_TIMEOUT,
            smt_zmc_ffi::ZmcLiveConsole::DEFAULT_SETTLE,
        ) {
            Ok(mut console) => zmc_probe::probe(address, &mut console),
            Err(e) => zmc_probe::not_linked(address, e.to_string()),
        };

        if !summary.linked {
            return ActionOutcome::refused("zmc.probe", "ارتباط با کنترلر برقرار نشد")
                .with_detail([summary.link_error.unwrap_or_default()]);
        }
        let mut detail: Vec<String> =
            summary.transcript.iter().map(|l| format!("{} -> {}", l.sent, l.got)).collect();
        detail.extend(summary.notes.iter().cloned());
        ActionOutcome::ok(
            "zmc.probe",
            format!(
                "کنترلر پاسخ داد: {}",
                summary.version.unwrap_or_else(|| String::from("بدون نسخه"))
            ),
        )
        .with_detail(detail)
    }

    /// One stop, fanned out to all three controllers.
    ///
    /// ⚠ Never gated, and never refused. A target this build cannot reach comes back as
    /// **unknown**, which is what `smt_link::stop` renders, and the operator is told to
    /// use the E-stop.
    fn stop(&self) -> ActionOutcome {
        let fanout = fan_out(|target| match target {
            StopTarget::MotionController => stop_zmc(),
            StopTarget::GantryBoard => stop_vendor_board(Ipv4Addr::new(192, 168, 1, 116), 1000),
            StopTarget::HeadBoard => stop_vendor_board(Ipv4Addr::new(192, 168, 2, 116), 2000),
        });

        // ⚠ The word matters. A send that left the socket is **sent**, not *arrived*:
        // the vendor boards speak UDP and acknowledge nothing, and the ZMC's reply covers
        // only its own link. Saying "رسید" ("arrived") on a stop would be the exact kind
        // of false safety claim this project refuses elsewhere.
        let summary = if fanout.is_complete() {
            String::from("ایست به هر سه کنترلر فرستاده شد")
        } else {
            format!(
                "ایست فقط به {} کنترلر از ۳ فرستاده شد — بقیه نامعلوم. دکمه قرمز را بزنید.",
                fanout.accepted_count()
            )
        };
        let mut detail = fanout.operator_lines();
        detail.push(String::from(
            "⚠ دو برد وندور روی UDP هستند و هیچ تأییدی برنمی‌گردانند: «فرستاده شد» یعنی دیتاگرام از \
             سوکت بیرون رفت، نه اینکه دستگاه ایستاد. تنها ایستِ قطعی، دکمه قرمز روی خود دستگاه است.",
        ));
        let outcome = if fanout.is_complete() {
            ActionOutcome::ok("machine.stop", summary)
        } else {
            ActionOutcome::refused("machine.stop", summary)
        };
        outcome.with_detail(detail)
    }

    /// The gates, as the report renders them.
    fn readiness(&self) -> ActionOutcome {
        let cache = self.cache.lock().unwrap_or_else(|e| e.into_inner());
        let inputs = gates::GateInputs {
            limits_authoritative: self.cfg.limits.is_some(),
            cycle_params_consistent: pipeline::cycle_params(&self.cfg.cycle).is_ok(),
            profile_blockers: None,
            plan_ready: cache.plan.as_ref().map(|_| cache.production_ready),
            acknowledgement: None,
            transport_configured: !self.cfg.serial.port.is_empty(),
        };
        drop(cache);

        let verdicts = gates::evaluate(&inputs);
        let failed = verdicts.iter().filter(|v| !v.passed).count();
        let lines: Vec<String> = verdicts
            .iter()
            .map(|v| {
                format!("[{}] {}: {}", if v.passed { "PASS" } else { "FAIL" }, v.gate, v.detail)
            })
            .collect();
        let summary = if failed == 0 {
            String::from("همه شرط‌های تولید برقرار است")
        } else {
            format!("{failed} شرط تولید هنوز برقرار نیست")
        };
        if failed == 0 {
            ActionOutcome::ok("machine.readiness", summary).with_detail(lines)
        } else {
            ActionOutcome::refused("machine.readiness", summary).with_detail(lines)
        }
    }
}

/// Send the ZMC's `RAPIDSTOP(2)`.
fn stop_zmc() -> Result<(), String> {
    use smt_link::zmc::zbasic::{StopMode, ZmcCommand, ZmcConsole};
    let mut console = smt_zmc_ffi::ZmcLiveConsole::open(
        smt_zmc_ffi::DEFAULT_ZMC_ADDRESS,
        STOP_SEND_TIMEOUT,
        Duration::ZERO,
    )
    .map_err(|e| e.to_string())?;
    console
        .execute(&ZmcCommand::RapidStop { mode: StopMode::CurrentAndBuffer })
        .map(|_| ())
        .map_err(|e| e.to_string())
}

/// Send the vendor soft stop to one board.
///
/// ⚠ A datagram that left the socket is not a machine that stopped: UDP is unacknowledged
/// and the vendor firmware sends nothing back for this payload. `Ok` here means *sent*,
/// which is why `smt_link::stop` words its report the way it does.
fn stop_vendor_board(ip: Ipv4Addr, port: u16) -> Result<(), String> {
    let sock = UdpSocket::bind((Ipv4Addr::UNSPECIFIED, 0)).map_err(|e| e.to_string())?;
    sock.set_write_timeout(Some(STOP_SEND_TIMEOUT)).map_err(|e| e.to_string())?;
    let target = SocketAddr::from((ip, port));
    for step in encode_soft_stop_all() {
        let bytes = step.payload.as_bytes();
        let n = sock.send_to(bytes, target).map_err(|e| e.to_string())?;
        if n != bytes.len() {
            return Err(String::from("یک دیتاگرام ناقص فرستاده شد"));
        }
    }
    Ok(())
}

impl ConsoleBackend for MachineConsole {
    fn snapshot(&self) -> ConsoleState {
        let cache = self.cache.lock().unwrap_or_else(|e| e.into_inner());
        let job = cache.job.clone();
        let program = ProgramView {
            job_file: self.cfg.job_file.display().to_string(),
            tasks: job.as_ref().map_or(0, |j| j.tasks),
            enabled: job.as_ref().map_or(0, |j| j.enabled),
            total_placements: job.as_ref().map_or(0, |j| j.total_placements),
            feeders_loaded: job.as_ref().map_or(0, |j| j.feeders_loaded),
            defects: job.as_ref().map(|j| j.defects.clone()).unwrap_or_default(),
            placed: cache.placed as usize,
            commanded_motion_s: cache.commanded_motion_s,
            throughput: cache.throughput.clone(),
            production_ready: cache.production_ready,
        };
        let loaded = cache.job.is_some();
        let last = cache.last.clone();
        drop(cache);

        ConsoleState {
            headline: String::from(
                "دستگاه آماده اجرای واقعی نیست. این کنسول فقط می‌خواند و شبیه‌سازی می‌کند.",
            ),
            cameras: Vec::new(),
            groups: control_groups(loaded),
            program,
            next_steps: next_steps(loaded),
            residuals: gates::residual_lines(),
            last_action: last,
        }
    }

    fn act(&self, action: &str, _params: &HashMap<String, String>) -> ActionOutcome {
        let outcome = match action {
            "machine.stop" => self.stop(),
            "program.reload" => self.reload_program(),
            "zmc.dry-run" => self.dry_run(),
            "zmc.probe" => self.probe(),
            "machine.readiness" => self.readiness(),
            // Every other control the page draws is blocked, and is refused here too —
            // the browser is never the thing deciding.
            other => ActionOutcome::refused(
                other,
                "این دستور در این نسخه اجرا نمی‌شود؛ دلیلش کنار همان دکمه نوشته شده است.",
            ),
        };
        let mut cache = self.cache.lock().unwrap_or_else(|e| e.into_inner());
        cache.last = Some(outcome.clone());
        outcome
    }

    fn cameras(&self) -> &[Box<dyn FrameSource>] {
        &self.cameras
    }
}

/// The reason the gantry cannot be moved from here, in one sentence.
const WHY_NO_MOTION: &str = "مقیاس پالس بر میلی‌متر اندازه‌گیری نشده، نقشه محورها تأیید نشده، \
     و گیربکس دو درایو Y اثبات نشده که یکسان است. تا آن موقع هر حرکتی رد می‌شود.";

/// The reason the vendor boards cannot be commanded from here, in one sentence.
const WHY_NO_VENDOR_LINK: &str =
    "لینک UDP به این برد در فایل تنظیمات پیکربندی نشده است. تا آن موقع این کنسول چیزی به آن نمی‌فرستد.";

/// Build the control groups.
fn control_groups(program_loaded: bool) -> Vec<ControlGroup> {
    vec![
        ControlGroup {
            title: String::from("گانتری X و Y"),
            why: String::from(
                "حرکت افقی سر دستگاه. از ۲۶ شهریور این محورها روی کنترلر حرکتی رفته‌اند، نه برد وندور.",
            ),
            controller: String::from("ZMC304X-1 — 192.168.0.11"),
            controls: vec![
                Control {
                    action: String::from("zmc.probe"),
                    title: String::from("خواندن کنترلر"),
                    why: String::from(
                        "به کنترلر وصل می‌شود و فقط می‌خواند: نسخه، نوع محور، موقعیت، محدوده‌های نرم. \
                         هیچ فرمان حرکتی نمی‌فرستد.",
                    ),
                    state: Availability::Ready,
                    moves_something: None,
                },
                Control {
                    action: String::from("zmc.dry-run"),
                    title: String::from("اجرای خشک برنامه"),
                    why: String::from(
                        "کل مسیر X/Y برنامه را روی یک کنترلر شبیه‌سازی‌شده اجرا می‌کند و زمان و \
                         نرخ قطعه بر ساعت را می‌دهد. چیزی حرکت نمی‌کند.",
                    ),
                    state: Availability::Ready,
                    moves_something: None,
                },
                Control {
                    action: String::from("zmc.home"),
                    title: String::from("هوم کردن"),
                    why: String::from(
                        "محورها را به نقطه صفرشان می‌برد. بدون این، هیچ مختصاتی معنی ندارد.",
                    ),
                    state: Availability::Blocked {
                        reason: String::from(
                            "هیچ ورودی‌ای روی کنترلر به‌عنوان کلید هوم تعریف نشده است. هوم کردن \
                             بدون آن یعنی راندن محور تا انتهای مسیرش با سرعت کامل.",
                        ),
                    },
                    moves_something: Some(String::from("هر سه موتور گانتری را حرکت می‌دهد")),
                },
                Control {
                    action: String::from("zmc.move"),
                    title: String::from("حرکت به مختصات"),
                    why: String::from("گانتری را به یک نقطه مشخص می‌برد."),
                    state: Availability::Blocked { reason: String::from(WHY_NO_MOTION) },
                    moves_something: Some(String::from("هر سه موتور گانتری را حرکت می‌دهد")),
                },
            ],
        },
        ControlGroup {
            title: String::from("فیدرها، نوار نقاله و پمپ خلأ"),
            why: String::from(
                "تغذیه قطعه، ورود و خروج برد، گیره نگه‌دارنده، پمپ خلأ و عرض ریل — همه روی برد وندور گانتری.",
            ),
            controller: String::from("برد وندور گانتری — 192.168.1.116:1000"),
            controls: vec![
                Control {
                    action: String::from("feeder.advance"),
                    title: String::from("جلو بردن فیدر"),
                    why: String::from("یک قطعه از فیدر انتخاب‌شده جلو می‌آورد."),
                    state: Availability::Blocked { reason: String::from(WHY_NO_VENDOR_LINK) },
                    moves_something: Some(String::from("موتور فیدر را می‌چرخاند")),
                },
                Control {
                    action: String::from("conveyor.board-in"),
                    title: String::from("ورود برد"),
                    why: String::from("یک برد را از بخش ورودی به بخش نشاندن می‌آورد."),
                    state: Availability::Blocked { reason: String::from(WHY_NO_VENDOR_LINK) },
                    moves_something: Some(String::from("نوار نقاله را می‌چرخاند")),
                },
                Control {
                    action: String::from("vacuum.pump"),
                    title: String::from("پمپ خلأ"),
                    why: String::from(
                        "پمپی که مکش نازل‌ها را تأمین می‌کند. بدون آن هیچ قطعه‌ای برداشته نمی‌شود.",
                    ),
                    state: Availability::Blocked { reason: String::from(WHY_NO_VENDOR_LINK) },
                    moves_something: Some(String::from("پمپ را روشن یا خاموش می‌کند")),
                },
                Control {
                    action: String::from("rail.width"),
                    title: String::from("عرض ریل"),
                    why: String::from(
                        "فاصله دو ریل نوار نقاله را به اندازه برد تنظیم می‌کند. ⚠ این فرمان \
                         «جابه‌جایی» است نه «عرض مطلق».",
                    ),
                    state: Availability::Blocked { reason: String::from(WHY_NO_VENDOR_LINK) },
                    moves_something: Some(String::from("ریل متحرک را جابه‌جا می‌کند")),
                },
            ],
        },
        ControlGroup {
            title: String::from("سر دستگاه: ۱۲ نازل"),
            why: String::from(
                "بالا و پایین رفتن نازل‌ها، چرخش قطعه، ۲۴ شیر (۱۲ خلأ و ۱۲ فوت) و عملیات پرژ.",
            ),
            controller: String::from("برد وندور سر — 192.168.2.116:2000"),
            controls: vec![
                Control {
                    action: String::from("head.vacuum"),
                    title: String::from("خلأ نازل"),
                    why: String::from("شیر خلأ یک نازل را باز یا بسته می‌کند."),
                    state: Availability::Blocked { reason: String::from(WHY_NO_VENDOR_LINK) },
                    moves_something: Some(String::from("یک شیر پنوماتیک را فرمان می‌دهد")),
                },
                Control {
                    action: String::from("head.purge"),
                    title: String::from("پرژ (فوت کردن)"),
                    why: String::from(
                        "با فشار هوا نازل را تمیز می‌کند یا قطعه را رها می‌کند. ⚠ زمان فوت یک عدد \
                         است که هم به برد فرستاده می‌شود و هم میزبان همان را نگه می‌دارد.",
                    ),
                    state: Availability::Blocked { reason: String::from(WHY_NO_VENDOR_LINK) },
                    moves_something: Some(String::from("هوای فشرده را رها می‌کند")),
                },
                Control {
                    action: String::from("head.z"),
                    title: String::from("بالا/پایین نازل"),
                    why: String::from(
                        "نازل را به سمت برد پایین می‌برد. ⚠ مقیاس این محور (۱۰۰ پالس بر میلی‌متر) \
                         فقط از فایل تنظیمات خوانده شده و با هیچ اندازه‌گیری تأیید نشده.",
                    ),
                    state: Availability::Blocked { reason: String::from(WHY_NO_VENDOR_LINK) },
                    moves_something: Some(String::from("نازل را به سمت برد پایین می‌برد")),
                },
            ],
        },
        ControlGroup {
            title: String::from("برنامه و گزارش"),
            why: String::from("خواندن برنامه نشاندن، بررسی شرط‌های تولید، و گزارش وضعیت."),
            controller: String::from("میزبان — همین کامپیوتر"),
            controls: vec![
                Control {
                    action: String::from("program.reload"),
                    title: String::from("خواندن دوباره برنامه"),
                    why: String::from(
                        "فایل برنامه را از نو می‌خواند و مسیر را برنامه‌ریزی می‌کند. اگر فایل را \
                         بیرون عوض کردید، این را بزنید.",
                    ),
                    state: Availability::Ready,
                    moves_something: None,
                },
                Control {
                    action: String::from("machine.readiness"),
                    title: String::from("بررسی شرط‌های تولید"),
                    why: String::from(
                        "همه شرط‌هایی که باید برقرار باشند تا اجرای واقعی مجاز شود، با دلیل هر کدام.",
                    ),
                    state: if program_loaded {
                        Availability::Ready
                    } else {
                        Availability::Blocked {
                            reason: String::from("اول برنامه را بخوانید."),
                        }
                    },
                    moves_something: None,
                },
            ],
        },
    ]
}

/// The ordered list the operator works down.
fn next_steps(program_loaded: bool) -> Vec<NextStep> {
    vec![
        NextStep {
            step: String::from("برنامه نشاندن را بخوانید"),
            why: String::from("بدون برنامه، نه مسیری هست و نه نرخی."),
            done: program_loaded,
            needs_a_person: false,
        },
        NextStep {
            step: String::from("«خواندن کنترلر» را بزنید و خروجی را با ترمینال ZDevelop مقایسه کنید"),
            why: String::from(
                "گرامر فرمان‌های این نرم‌افزار از مستندات عمومی Zmotion درآمده، نه از دفترچه‌ای که \
                 اینجا باشد. این مقایسه، چکِ قبل از اولین فرمان واقعی است.",
            ),
            done: false,
            needs_a_person: true,
        },
        NextStep {
            step: String::from("پالس بر میلی‌متر را با خط‌کش اندازه بگیرید"),
            why: String::from(
                "عدد فعلی (۱۰۰ پالس بر میلی‌متر) از نرم‌افزار قدیمی آمده و با گیربکس کارخانه‌ای \
                 درایو صد برابر اختلاف دارد. تا اندازه‌گیری نشود، هر مختصاتی در واحدی است که این \
                 پروژه ضمانتش نمی‌کند.",
            ),
            done: false,
            needs_a_person: true,
        },
        NextStep {
            step: String::from("گیربکس الکترونیکی دو درایو Y را یکسان کنید و ثبت کنید"),
            why: String::from(
                "اختلاف بین Y1 و Y2 گانتری را کج می‌کند، و هیچ چیزی در این دستگاه کج‌شدن را تشخیص نمی‌دهد.",
            ),
            done: false,
            needs_a_person: true,
        },
        NextStep {
            step: String::from("کلیدهای حد مسیر و کلید هوم را به ورودی‌های کنترلر وصل کنید"),
            why: String::from(
                "هیچ‌کدام از دو سر مسیر امروز حد سخت‌افزاری ندارد. تا وصل نشوند، هوم کردن یعنی \
                 راندن محور تا ته مسیر.",
            ),
            done: false,
            needs_a_person: true,
        },
        NextStep {
            // ✓ The SDK is no longer the blocker: the binding exists as of 2026-10-05.
            // ⚠ What remains is a question only a person standing at the machine can
            // answer — which of the two cameras looks down at the board — and this
            // project will not guess it. See crate::config::CamerasConfig.
            step: String::from("سریال دو دوربین را در smt.toml بنویسید"),
            why: String::from(
                "دستور mvs-probe سریال دوربین‌ها را نشان می‌دهد؛ آن‌ها را در بخش [cameras] بنویسید. \
                 ⚠ کدام دوربین به پایین نگاه می‌کند حدس زدنی نیست: جابه‌جا بودن دو دوربین \
                 همهٔ اصلاح‌های جای قطعه را برعکس می‌کند و هیچ بخش دیگری جلویش را نمی‌گیرد.",
            ),
            done: false,
            needs_a_person: true,
        },
    ]
}

#[cfg(test)]
mod tests {
    use super::*;
    use smt_ui::NoCamera;

    // ⚠ `with_cameras`, not `new`: `new` enumerates the host's real cameras, and a unit
    // test must not depend on what is plugged into the machine it runs on. Which pane is
    // bound to which camera is decided by `smt_mvs_ffi::device::plan_pane`, and that
    // decision is tested there, on every platform.
    fn console() -> MachineConsole {
        MachineConsole::with_cameras(config(), NoCamera::as_built())
    }

    fn config() -> crate::config::AppConfig {
        crate::config::AppConfig {
            params_dir: "params".into(),
            job_file: "job.txt".into(),
            serial: crate::config::SerialConfig::default(),
            cycle: crate::config::CycleConfig {
                safe_z_mm: 5.0,
                pick_z_mm: 0.0,
                place_z_mm: 0.5,
                settle_ms: 0,
                purge_ms: 120,
                profile: String::from("scurve"),
            },
            limits: None,
            checkpoint_dt_s: 0.05,
            cameras: crate::config::CamerasConfig::default(),
        }
    }

    #[test]
    fn every_control_explains_what_it_is_for() {
        for group in control_groups(false) {
            assert!(!group.why.is_empty(), "a group says what it is");
            assert!(!group.controller.is_empty(), "a group names its controller");
            for control in group.controls {
                assert!(!control.why.is_empty(), "{} must explain itself", control.action);
            }
        }
    }

    #[test]
    fn every_control_that_moves_something_is_blocked_today_and_says_why() {
        for group in control_groups(true) {
            for control in group.controls {
                if control.moves_something.is_some() {
                    match control.state {
                        Availability::Ready => {
                            panic!("{} would move the machine and is not gated", control.action)
                        }
                        Availability::Blocked { reason } => assert!(!reason.is_empty()),
                        Availability::NotBuilt { missing } => assert!(!missing.is_empty()),
                    }
                }
            }
        }
    }

    #[test]
    fn an_action_the_page_draws_as_blocked_is_refused_when_posted_anyway() {
        let c = console();
        let outcome = c.act("zmc.move", &HashMap::new());
        assert!(!outcome.ok, "the browser must not be the thing deciding");
    }

    #[test]
    fn an_unknown_action_is_refused_rather_than_silently_ignored() {
        let c = console();
        assert!(!c.act("nonsense", &HashMap::new()).ok);
    }

    #[test]
    fn the_footer_always_carries_the_standing_residuals() {
        let state = console().snapshot();
        assert!(!state.residuals.is_empty());
        assert!(
            state.residuals.iter().any(|r| r.contains("E-stop") || r.contains("Single-channel")),
            "{:?}",
            state.residuals
        );
    }

    #[test]
    fn both_cameras_are_present_and_neither_claims_to_be_live() {
        let c = console();
        assert_eq!(c.cameras().len(), 2);
        for cam in c.cameras() {
            assert!(
                matches!(cam.status(), smt_ui::CameraStatus::Unavailable { .. }),
                "no camera is bound in this build"
            );
        }
    }

    #[test]
    fn the_first_next_step_is_the_one_the_operator_can_actually_do() {
        let steps = next_steps(false);
        assert!(!steps[0].done);
        assert!(!steps[0].needs_a_person, "reading the program is a thing the console does");
        assert!(steps.iter().any(|s| s.needs_a_person), "the rest are at the machine");
    }

    #[test]
    fn the_stop_never_claims_a_datagram_arrived_and_always_names_the_e_stop() {
        let outcome = console().stop();
        assert!(
            !outcome.summary.contains("رسید"),
            "a sent datagram is not an arrival: {}",
            outcome.summary
        );
        assert!(
            outcome.detail.iter().any(|l| l.contains("دکمه قرمز")),
            "the only certain stop is the one a person presses: {:?}",
            outcome.detail
        );
    }

    #[test]
    fn reading_a_missing_program_is_reported_as_a_refusal_not_an_empty_success() {
        let outcome = console().reload_program();
        assert!(!outcome.ok);
        assert!(!outcome.detail.is_empty(), "the operator is told what failed");
    }
}
