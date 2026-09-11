//! [`JobPlan`]: the whole board program, assembled and cross-checked.
//!
//! [`JobPlan::parse`] decodes the file, splits it into its four sections, parses each,
//! and then does the one check the file itself cannot: it resolves every enabled
//! placement's feeder number against the embedded feeder table, recording each
//! disagreement as a [`JobDefect`]. A placement that points at an absent or empty
//! feeder, or at a feeder loaded with a different part, is a real production hazard —
//! the machine would pick nothing, or the wrong thing — so it is surfaced as data, not
//! swallowed.

use core::fmt;

use smt_migration::encoding::{decode, DecodeError};
use smt_migration::record::FieldError;

use crate::board::OtherData;
use crate::feeder_map::FeederTable;
use crate::panel::PanelArray;
use crate::placement::ComponentTask;
use crate::raw::{JobSectionKind, RawJob};

/// A cross-check failure found while assembling a [`JobPlan`]. These do not stop
/// parsing; they are collected so the operator sees every problem at once.
#[derive(Debug, Clone, PartialEq)]
pub enum JobDefect {
    /// An enabled placement names a feeder number that is not in the feeder table.
    FeederNotFound {
        /// The placement's sequence index.
        seq: i64,
        /// The placement's reference designator.
        refdes: String,
        /// The feeder number that could not be resolved.
        feeder: i64,
    },
    /// An enabled placement names a feeder slot that has no part loaded.
    FeederEmpty {
        /// The placement's sequence index.
        seq: i64,
        /// The placement's reference designator.
        refdes: String,
        /// The empty feeder number.
        feeder: i64,
    },
    /// An enabled placement's part disagrees with the part loaded in its feeder. Both
    /// parts were present and non-empty and did not match (case-insensitively).
    PartMismatch {
        /// The placement's sequence index.
        seq: i64,
        /// The placement's reference designator.
        refdes: String,
        /// The feeder number.
        feeder: i64,
        /// The part the placement expects.
        placement_part: String,
        /// The part the feeder is loaded with.
        feeder_part: String,
    },
    /// A section header was present that the job layer does not recognise.
    UnknownSection {
        /// The unrecognised header text.
        header: String,
    },
}

impl fmt::Display for JobDefect {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            JobDefect::FeederNotFound { seq, refdes, feeder } => write!(
                f,
                "placement #{seq} ({refdes}) references feeder {feeder}, which is not in the feeder table"
            ),
            JobDefect::FeederEmpty { seq, refdes, feeder } => write!(
                f,
                "placement #{seq} ({refdes}) references feeder {feeder}, which has no part loaded"
            ),
            JobDefect::PartMismatch { seq, refdes, feeder, placement_part, feeder_part } => write!(
                f,
                "placement #{seq} ({refdes}) expects {placement_part:?} but feeder {feeder} is loaded with {feeder_part:?}"
            ),
            JobDefect::UnknownSection { header } => {
                write!(f, "unrecognised section header {header:?}")
            }
        }
    }
}

/// Why a job file could not be parsed at all. Distinct from a [`JobDefect`], which is a
/// content problem in a file that did parse.
#[derive(Debug, Clone, PartialEq)]
pub enum JobParseError {
    /// The bytes could not be decoded to text.
    Decode(DecodeError),
    /// A required numeric field was missing or malformed.
    Field(FieldError),
    /// A structurally required section was absent. The placement list and the feeder
    /// table are both required; a file lacking either is not a runnable job.
    MissingSection(JobSectionKind),
}

impl fmt::Display for JobParseError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            JobParseError::Decode(e) => write!(f, "decode failed: {e:?}"),
            JobParseError::Field(e) => write!(f, "{e}"),
            JobParseError::MissingSection(kind) => {
                write!(f, "required section {kind:?} is missing")
            }
        }
    }
}

impl std::error::Error for JobParseError {}

impl From<FieldError> for JobParseError {
    fn from(e: FieldError) -> Self {
        JobParseError::Field(e)
    }
}

/// A complete, cross-checked board program.
#[derive(Debug, Clone, PartialEq)]
pub struct JobPlan {
    /// The placement list, in file order (enabled and disabled rows both kept).
    pub tasks: Vec<ComponentTask>,
    /// The feeder table that the placements' feeder numbers resolve against.
    pub feeders: FeederTable,
    /// The panel array. May be empty or single-board.
    pub panels: PanelArray,
    /// The scrubbed `其他数据` trailer.
    pub other: OtherData,
    /// Cross-check failures found while assembling the plan. Empty means every enabled
    /// placement resolved cleanly to a loaded feeder of the right part.
    pub defects: Vec<JobDefect>,
}

impl JobPlan {
    /// Parse a job file's raw bytes into a cross-checked plan.
    ///
    /// # Errors
    /// [`JobParseError`] if the bytes cannot be decoded, a required numeric field is
    /// malformed, or the placement / feeder section is absent. Content problems that do
    /// not prevent parsing (a placement pointing at a missing feeder) are returned as
    /// [`JobDefect`]s in the plan, not as errors.
    pub fn parse(bytes: &[u8]) -> Result<Self, JobParseError> {
        let decoded = decode(bytes).map_err(JobParseError::Decode)?;
        let raw = RawJob::parse(&decoded.text);

        let placement_section = raw
            .section(JobSectionKind::Placement)
            .ok_or(JobParseError::MissingSection(JobSectionKind::Placement))?;
        let feeder_section = raw
            .section(JobSectionKind::FeederTable)
            .ok_or(JobParseError::MissingSection(JobSectionKind::FeederTable))?;

        let mut tasks = Vec::with_capacity(placement_section.rows().len());
        for (line, record) in placement_section.rows() {
            tasks.push(ComponentTask::parse_row(*line, record)?);
        }

        let feeders = FeederTable::parse_section(feeder_section)?;

        let panels = match raw.section(JobSectionKind::PanelArray) {
            Some(s) => PanelArray::parse_section(s)?,
            None => PanelArray::default(),
        };

        let other = match raw.section(JobSectionKind::OtherData) {
            Some(s) => OtherData::parse_section(s),
            None => OtherData::default(),
        };

        let mut defects = Vec::new();
        for header in raw.unknown_headers() {
            defects.push(JobDefect::UnknownSection { header: header.to_owned() });
        }
        cross_check(&tasks, &feeders, &mut defects);

        Ok(JobPlan { tasks, feeders, panels, other, defects })
    }

    /// The enabled placements only, in file order.
    pub fn enabled_tasks(&self) -> impl Iterator<Item = &ComponentTask> {
        self.tasks.iter().filter(|t| t.enabled())
    }

    /// The number of enabled placements.
    #[must_use]
    pub fn enabled_count(&self) -> usize {
        self.enabled_tasks().count()
    }

    /// The total number of physical placements: enabled placements multiplied by the
    /// number of panel copies. A single-board or empty panel counts as one copy, so the
    /// count never collapses to zero just because the panel section was absent.
    #[must_use]
    pub fn total_placements(&self) -> usize {
        let copies = self.panels.len().max(1);
        self.enabled_count() * copies
    }

    /// Resolve a placement's feeder to its assignment, or `None` if unknown.
    #[must_use]
    pub fn feeder_for(&self, task: &ComponentTask) -> Option<&crate::feeder_map::FeederAssignment> {
        self.feeders.get(task.feeder)
    }
}

/// Cross-check enabled placements against the feeder table. Disabled placements are not
/// checked: they will not pick, and their feeder may legitimately be cleared.
fn cross_check(tasks: &[ComponentTask], feeders: &FeederTable, defects: &mut Vec<JobDefect>) {
    for task in tasks.iter().filter(|t| t.enabled()) {
        let Some(slot) = feeders.get(task.feeder) else {
            defects.push(JobDefect::FeederNotFound {
                seq: task.seq,
                refdes: task.refdes.clone(),
                feeder: task.feeder,
            });
            continue;
        };
        if !slot.is_loaded() {
            defects.push(JobDefect::FeederEmpty {
                seq: task.seq,
                refdes: task.refdes.clone(),
                feeder: task.feeder,
            });
            continue;
        }
        // A part cross-check is only possible when both sides name a part. The feeder
        // may carry only an abbreviated package label with no `/part` suffix (feeder 27
        // is just `SOT-363`); that is a loaded slot we simply cannot part-check, not a
        // mismatch to invent. Likewise an empty placement part is a "don't know".
        if let Some(feeder_part) = slot.part.as_deref() {
            if !task.part.is_empty() && !task.part.eq_ignore_ascii_case(feeder_part) {
                defects.push(JobDefect::PartMismatch {
                    seq: task.seq,
                    refdes: task.refdes.clone(),
                    feeder: task.feeder,
                    placement_part: task.part.clone(),
                    feeder_part: feeder_part.to_owned(),
                });
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    // A minimal but structurally complete job: one enabled placement on feeder 16,
    // which the feeder table loads with the matching part; a panel of two copies.
    const CLEAN: &str = "===***贴放文件***===\r\n\
        1,0201/R4K7,-1.24,-1.46,90,16,4,2,3,运行,试贴,读取,删除,上移,下移,False,R1,\r\n\
        ===***飞达坐标数据***===\r\n\
        16,0201/R4K7,0201,-334.89,-403.73,0,-25,50,False,False,运行,打开,校正,模板,4,\r\n\
        ===***拼板数据***===\r\n\
        1,-118.56,-192.62,修改,False,\r\n\
        2,-101.06,-192.59,修改,False,\r\n\
        ===***其他数据***===\r\n\
        100,100,False\r\n";

    #[test]
    fn a_clean_job_has_no_defects() {
        let job = JobPlan::parse(CLEAN.as_bytes()).expect("parses");
        assert_eq!(job.tasks.len(), 1);
        assert_eq!(job.enabled_count(), 1);
        assert_eq!(job.panels.len(), 2);
        assert_eq!(job.total_placements(), 2, "1 placement x 2 panel copies");
        assert!(job.defects.is_empty(), "clean job: {:?}", job.defects);
    }

    #[test]
    fn a_placement_on_a_missing_feeder_is_a_defect() {
        let text = "===***贴放文件***===\r\n\
            1,0201/R4K7,-1.24,-1.46,90,99,4,2,3,运行,试贴,读取,删除,上移,下移,False,R1,\r\n\
            ===***飞达坐标数据***===\r\n\
            16,0201/R4K7,0201,-334.89,-403.73,0,-25,50,False,False,运行,打开,校正,模板,4,\r\n";
        let job = JobPlan::parse(text.as_bytes()).expect("parses");
        assert_eq!(
            job.defects,
            vec![JobDefect::FeederNotFound { seq: 1, refdes: "R1".into(), feeder: 99 }]
        );
    }

    #[test]
    fn a_wrong_part_in_the_feeder_is_a_defect() {
        let text = "===***贴放文件***===\r\n\
            1,0201/R4K7,-1.24,-1.46,90,16,4,2,3,运行,试贴,读取,删除,上移,下移,False,R1,\r\n\
            ===***飞达坐标数据***===\r\n\
            16,0201/C1uF,0201,-334.89,-403.73,0,-25,50,False,False,运行,打开,校正,模板,4,\r\n";
        let job = JobPlan::parse(text.as_bytes()).expect("parses");
        assert_eq!(
            job.defects,
            vec![JobDefect::PartMismatch {
                seq: 1,
                refdes: "R1".into(),
                feeder: 16,
                placement_part: "R4K7".into(),
                feeder_part: "C1uF".into(),
            }]
        );
    }

    #[test]
    fn a_package_only_feeder_is_loaded_not_empty() {
        // Feeder 27 in the real file is labelled just "SOT-363" (package, no /part). A
        // placement on it must not be flagged empty, and cannot be part-checked.
        let text = "===***贴放文件***===\r\n\
            1,SOT-363-6_L2.0/L2N7002DW1T1G,-1.24,-1.46,90,27,4,2,3,运行,试贴,读取,删除,上移,下移,False,U4,\r\n\
            ===***飞达坐标数据***===\r\n\
            27,SOT-363,SOT-363,-82.65,-404.20,0,-25,50,False,False,运行,打开,校正,模板,4,\r\n";
        let job = JobPlan::parse(text.as_bytes()).expect("parses");
        assert!(job.defects.is_empty(), "package-only feeder is loaded: {:?}", job.defects);
    }

    #[test]
    fn a_skipped_placement_is_not_cross_checked() {
        // 不贴片 = True: the row is skipped, and it points at empty feeder 99. A row the
        // operator excluded must NOT raise a feeder defect.
        let text = "===***贴放文件***===\r\n\
            1,0201/R4K7,-1.24,-1.46,90,99,4,2,3,运行,试贴,读取,删除,上移,下移,True,R1,\r\n\
            ===***飞达坐标数据***===\r\n\
            16,0201/R4K7,0201,-334.89,-403.73,0,-25,50,False,False,运行,打开,校正,模板,4,\r\n";
        let job = JobPlan::parse(text.as_bytes()).expect("parses");
        assert!(job.defects.is_empty());
        assert_eq!(job.enabled_count(), 0);
        assert_eq!(job.total_placements(), 0);
    }

    #[test]
    fn a_missing_placement_section_is_a_parse_error() {
        let text = "===***飞达坐标数据***===\r\n\
            16,0201/R4K7,0201,-334.89,-403.73,0,-25,50,False,False,运行,打开,校正,模板,4,\r\n";
        let e = JobPlan::parse(text.as_bytes()).expect_err("no placement section");
        assert_eq!(e, JobParseError::MissingSection(JobSectionKind::Placement));
    }

    #[test]
    fn single_board_job_counts_one_copy() {
        let text = "===***贴放文件***===\r\n\
            1,0201/R4K7,-1.24,-1.46,90,16,4,2,3,运行,试贴,读取,删除,上移,下移,False,R1,\r\n\
            ===***飞达坐标数据***===\r\n\
            16,0201/R4K7,0201,-334.89,-403.73,0,-25,50,False,False,运行,打开,校正,模板,4,\r\n";
        let job = JobPlan::parse(text.as_bytes()).expect("parses");
        assert!(job.panels.is_empty());
        assert_eq!(job.total_placements(), 1, "no panel section => one board");
    }
}
