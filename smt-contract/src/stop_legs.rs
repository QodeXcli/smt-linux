//! The legs of a software stop, and how many of them the stop reached.
//!
//! A software stop on this machine is not one message to one controller. It is a message
//! to each of three independent controllers over three independent links: the motion
//! controller that drives X, Y1 and Y2, the vendor gantry board, and the head (the vendor
//! head board, or the head PLC under a PLC backend). Until this module existed the Rust
//! side modelled nothing about "a stop accepted by two of three controllers"
//! (`docs/HEAD-BACKEND.md` section 6.1, residual 8), and a stop line that said "both
//! boards" could be true of one and false of the other without any type noticing.
//!
//! This is the Rust counterpart of the table in that section and of `New-StopLegs` in the
//! server. The two are separate writers of one idea and are **not** checked against each
//! other. It performs no I/O, per Axiom A0.
//!
//! # ⚠ What a leg's outcome does and does not say
//!
//! * [`LegOutcome::Acknowledged`] is a controller's word that it took the stop command.
//!   It is **not** a measurement that an axis stopped, a nozzle rose or a part was held.
//! * [`LegOutcome::SentNotConfirmed`] means the datagram or write left this host. The
//!   vendor boards acknowledge nothing, so for them it is the best outcome there is.
//! * [`LegOutcome::NotSent`] means the stop did not complete on that leg from this host:
//!   either no frame left, or not all of the leg's frames did, for the reason the leg
//!   carries. A leg that was only partly sent is `NotSent` too (the server's `stop_legs`
//!   has the same three values and lists the unsent frames beside a `NOT SENT`), so the
//!   count of legs that left this host counts whole legs only and can understate. That is
//!   the cautious direction.
//! * The count of reached legs is a count of messages. It is not a safety function, and
//!   the E-stop, which is single-channel, has no external device monitoring and no guard
//!   interlock and needs a person, is still the only stop known to reach all three.

/// One of the three controllers a stop has to reach.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum StopLegId {
    /// The motion controller (the ZMC) that drives X, Y1 and Y2.
    MotionController,
    /// The vendor gantry board: the feeders, the conveyor and its clamp, the vacuum pump.
    GantryBoard,
    /// The head: the vendor head board, or the head PLC under a PLC backend.
    Head,
}

impl StopLegId {
    /// The three legs, in the order a stop report lists them.
    pub const ALL: [StopLegId; 3] =
        [StopLegId::MotionController, StopLegId::GantryBoard, StopLegId::Head];

    /// The name a line of text uses.
    #[must_use]
    pub const fn name(self) -> &'static str {
        match self {
            StopLegId::MotionController => "motion controller",
            StopLegId::GantryBoard => "gantry board",
            StopLegId::Head => "head",
        }
    }

    /// The key a machine-readable report uses; the server's `stop_legs` uses the same
    /// three (`zmc`, `gantry`, `head`).
    #[must_use]
    pub const fn key(self) -> &'static str {
        match self {
            StopLegId::MotionController => "zmc",
            StopLegId::GantryBoard => "gantry",
            StopLegId::Head => "head",
        }
    }
}

/// What became of the stop on one leg.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum LegOutcome {
    /// The controller said it took the stop. ⚠ Not a measurement that anything stopped.
    Acknowledged,
    /// The stop left this host and nothing came back, or nothing can come back.
    SentNotConfirmed,
    /// The stop did not complete on this leg from this host: no frame left, or not all of
    /// the leg's frames did (the reason says which). ⚠ A partly sent leg is reported here,
    /// so [`StopLegs::sent`] counts whole legs only and can understate how much left.
    NotSent,
}

impl LegOutcome {
    /// The words a line of text uses: the same word on every surface, which is the wire
    /// word [`LegOutcome::st`] returns (no comma). A comma form, "SENT, NOT CONFIRMED",
    /// appeared in the design document's templates and in this function until the
    /// combined review (item g1-32); no code but this one emitted it, and a search for
    /// the wire word missed it.
    #[must_use]
    pub const fn label(self) -> &'static str {
        self.st()
    }

    /// The value the server's `stop_legs` uses for the same outcome (no comma). The
    /// shared vector file `testdata/stop_leg_words.txt` lists these words and is read by
    /// this crate's test and by `scripts/test_stop_leg_words.ps1`.
    #[must_use]
    pub const fn st(self) -> &'static str {
        match self {
            LegOutcome::Acknowledged => "ACKNOWLEDGED",
            LegOutcome::SentNotConfirmed => "SENT NOT CONFIRMED",
            LegOutcome::NotSent => "NOT SENT",
        }
    }

    /// Did the stop leave this host on this leg, whole (acknowledged or not)? A partly
    /// sent leg is `NotSent` and answers `false`.
    #[must_use]
    pub const fn left_this_host(self) -> bool {
        !matches!(self, LegOutcome::NotSent)
    }
}

/// One leg: its outcome and the reason in words.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct StopLeg {
    outcome: LegOutcome,
    why: String,
}

impl StopLeg {
    /// A leg with its outcome and the reason for it. The reason is for the operator and
    /// the evidence log; it is never parsed.
    #[must_use]
    pub fn new(outcome: LegOutcome, why: impl Into<String>) -> Self {
        Self { outcome, why: why.into() }
    }

    /// What became of the stop on this leg.
    #[must_use]
    pub const fn outcome(&self) -> LegOutcome {
        self.outcome
    }

    /// Why, in words.
    #[must_use]
    pub fn why(&self) -> &str {
        &self.why
    }
}

/// What the head leg is talking to. The two differ in the one thing a leg's outcome
/// depends on: the vendor head board acknowledges nothing, the head PLC can be read back.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum HeadKind {
    /// The vendor head board (`vendor-udp`): a datagram goes out and nothing comes back.
    VendorBoard,
    /// The head PLC (`plc-*`): its stop latch can be read back, so an acknowledgement is
    /// a thing that can have happened.
    Plc,
}

/// Why a set of legs cannot be built.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum StopLegsError {
    /// The gantry board was given the outcome `Acknowledged`. The vendor gantry board
    /// acknowledges nothing on any topology (`docs/HEAD-BACKEND.md` section 6.1), so an
    /// acknowledgement from it is not a thing that can have happened.
    GantryBoardCannotAcknowledge,
    /// The head leg is the vendor head board and was given the outcome `Acknowledged`.
    /// The vendor head board acknowledges nothing either (section 6.1), so the claim is
    /// refused rather than counted. A head PLC leg may be acknowledged.
    VendorHeadCannotAcknowledge,
    /// A leg was `Acknowledged` with a blank reason. An acknowledgement is a controller's
    /// word, and the reason is what says whose and how it was read back; a claim that
    /// cannot say that is refused.
    AcknowledgedWithoutReason(StopLegId),
}

/// The three legs of one software stop.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct StopLegs {
    motion_controller: StopLeg,
    gantry_board: StopLeg,
    head: StopLeg,
    head_kind: HeadKind,
}

impl StopLegs {
    /// The number of controllers a stop has to reach.
    pub const TOTAL: usize = 3;

    /// Build the legs of a stop. `head_kind` says what the head leg talks to.
    ///
    /// # Errors
    /// * [`StopLegsError::GantryBoardCannotAcknowledge`] if the gantry board's leg is
    ///   `Acknowledged`: the board acknowledges nothing, so the claim is refused rather
    ///   than counted.
    /// * [`StopLegsError::VendorHeadCannotAcknowledge`] if `head_kind` is the vendor head
    ///   board and the head leg is `Acknowledged`, for the same reason.
    /// * [`StopLegsError::AcknowledgedWithoutReason`] if any leg is `Acknowledged` with a
    ///   blank reason.
    pub fn new(
        motion_controller: StopLeg,
        gantry_board: StopLeg,
        head: StopLeg,
        head_kind: HeadKind,
    ) -> Result<Self, StopLegsError> {
        if gantry_board.outcome() == LegOutcome::Acknowledged {
            return Err(StopLegsError::GantryBoardCannotAcknowledge);
        }
        if head_kind == HeadKind::VendorBoard && head.outcome() == LegOutcome::Acknowledged {
            return Err(StopLegsError::VendorHeadCannotAcknowledge);
        }
        for (id, leg) in [
            (StopLegId::MotionController, &motion_controller),
            (StopLegId::GantryBoard, &gantry_board),
            (StopLegId::Head, &head),
        ] {
            if leg.outcome() == LegOutcome::Acknowledged && leg.why().trim().is_empty() {
                return Err(StopLegsError::AcknowledgedWithoutReason(id));
            }
        }
        Ok(Self { motion_controller, gantry_board, head, head_kind })
    }

    /// A stop that left this host on no leg, for the reason given. It cannot fail, so a
    /// caller that has gone wrong building its legs can still say, in the pessimistic
    /// direction, that nothing was sent.
    #[must_use]
    pub fn none_sent(why: &str, head_kind: HeadKind) -> Self {
        let leg = || StopLeg::new(LegOutcome::NotSent, why);
        Self { motion_controller: leg(), gantry_board: leg(), head: leg(), head_kind }
    }

    /// What the head leg talks to.
    #[must_use]
    pub const fn head_kind(&self) -> HeadKind {
        self.head_kind
    }

    /// One leg.
    #[must_use]
    pub const fn leg(&self, id: StopLegId) -> &StopLeg {
        match id {
            StopLegId::MotionController => &self.motion_controller,
            StopLegId::GantryBoard => &self.gantry_board,
            StopLegId::Head => &self.head,
        }
    }

    /// How many legs were acknowledged. ⚠ A controller's word, not a stopped axis.
    #[must_use]
    pub fn acknowledged(&self) -> usize {
        StopLegId::ALL
            .iter()
            .filter(|id| self.leg(**id).outcome() == LegOutcome::Acknowledged)
            .count()
    }

    /// How many legs the stop left this host on, whole, acknowledged or not. ⚠ A leg that
    /// was only partly sent is `NotSent` and is not counted, so this can understate.
    #[must_use]
    pub fn sent(&self) -> usize {
        StopLegId::ALL.iter().filter(|id| self.leg(**id).outcome().left_this_host()).count()
    }

    /// The legs whose stop did not complete from this host (no frame left, or not all did),
    /// in report order. A partly sent leg is in this list too; see the leg's reason.
    #[must_use]
    pub fn not_sent(&self) -> Vec<StopLegId> {
        StopLegId::ALL.into_iter().filter(|id| !self.leg(*id).outcome().left_this_host()).collect()
    }

    /// Did the stop leave this host on every leg? ⚠ This says nothing about whether any
    /// controller acted on it.
    #[must_use]
    pub fn all_sent(&self) -> bool {
        self.sent() == Self::TOTAL
    }

    /// One line: the counts and each leg's outcome. It never says that anything stopped.
    #[must_use]
    pub fn summary(&self) -> String {
        let legs: Vec<String> = StopLegId::ALL
            .iter()
            .map(|id| format!("{}: {}", id.name(), self.leg(*id).outcome().label()))
            .collect();
        format!(
            "{} of {} acknowledged, {} of {} sent; {}",
            self.acknowledged(),
            Self::TOTAL,
            self.sent(),
            Self::TOTAL,
            legs.join("; ")
        )
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn leg(o: LegOutcome) -> StopLeg {
        StopLeg::new(o, "test")
    }

    /// The legs of a stop whose head is the head PLC (the kind that may be acknowledged).
    fn legs(m: LegOutcome, g: LegOutcome, h: LegOutcome) -> StopLegs {
        StopLegs::new(leg(m), leg(g), leg(h), HeadKind::Plc).unwrap()
    }

    /// The legs of a stop whose head is the vendor head board.
    fn vendor_legs(m: LegOutcome, g: LegOutcome, h: LegOutcome) -> Result<StopLegs, StopLegsError> {
        StopLegs::new(leg(m), leg(g), leg(h), HeadKind::VendorBoard)
    }

    #[test]
    fn the_total_is_three_and_the_ids_are_the_three_controllers() {
        assert_eq!(StopLegs::TOTAL, 3);
        assert_eq!(StopLegId::ALL.len(), StopLegs::TOTAL);
        let keys: Vec<&str> = StopLegId::ALL.iter().map(|i| i.key()).collect();
        assert_eq!(keys, ["zmc", "gantry", "head"]);
    }

    #[test]
    fn nothing_sent_counts_as_zero_of_three() {
        let l = legs(LegOutcome::NotSent, LegOutcome::NotSent, LegOutcome::NotSent);
        assert_eq!(l.acknowledged(), 0);
        assert_eq!(l.sent(), 0);
        assert!(!l.all_sent());
        assert_eq!(l.not_sent(), StopLegId::ALL.to_vec());
    }

    #[test]
    fn none_sent_is_zero_of_three_for_the_reason_given() {
        let l = StopLegs::none_sent("the legs could not be built", HeadKind::VendorBoard);
        assert_eq!(l.sent(), 0);
        assert_eq!(l.acknowledged(), 0);
        assert_eq!(l.head_kind(), HeadKind::VendorBoard);
        assert_eq!(
            StopLegs::none_sent("x", HeadKind::Plc).head_kind(),
            HeadKind::Plc,
            "the kind is the one given, not a default"
        );
        for id in StopLegId::ALL {
            assert_eq!(l.leg(id).outcome(), LegOutcome::NotSent);
            assert_eq!(l.leg(id).why(), "the legs could not be built");
        }
    }

    #[test]
    fn acknowledged_and_sent_are_counted_apart() {
        // The best a vendor-udp stop can do (section 6.1): the ZMC acknowledged, the two
        // boards were sent and acknowledge nothing.
        let l = legs(
            LegOutcome::Acknowledged,
            LegOutcome::SentNotConfirmed,
            LegOutcome::SentNotConfirmed,
        );
        assert_eq!(l.acknowledged(), 1);
        assert_eq!(l.sent(), 3);
        assert!(l.all_sent());
        assert!(l.not_sent().is_empty());
    }

    #[test]
    fn a_stop_that_reached_two_of_three_says_which_one_it_missed() {
        // The case residual 8 names: accepted by two of three controllers.
        let l = legs(LegOutcome::Acknowledged, LegOutcome::SentNotConfirmed, LegOutcome::NotSent);
        assert_eq!(l.sent(), 2);
        assert!(!l.all_sent());
        assert_eq!(l.not_sent(), vec![StopLegId::Head]);
    }

    #[test]
    fn the_gantry_board_cannot_be_given_an_acknowledgement() {
        for kind in [HeadKind::VendorBoard, HeadKind::Plc] {
            let r = StopLegs::new(
                leg(LegOutcome::NotSent),
                leg(LegOutcome::Acknowledged),
                leg(LegOutcome::NotSent),
                kind,
            );
            assert_eq!(r, Err(StopLegsError::GantryBoardCannotAcknowledge), "{kind:?}");
        }
        // The other two legs may be acknowledged: the ZMC returns codes, the head PLC
        // reads its latch back.
        assert!(StopLegs::new(
            leg(LegOutcome::Acknowledged),
            leg(LegOutcome::SentNotConfirmed),
            leg(LegOutcome::Acknowledged),
            HeadKind::Plc
        )
        .is_ok());
    }

    #[test]
    fn the_vendor_head_board_cannot_be_given_an_acknowledgement_but_the_head_plc_can() {
        // Combined review, item r1-49: the vendor head board acknowledges nothing either
        // (section 6.1), and the type used to take its word for it.
        let r = vendor_legs(
            LegOutcome::NotSent,
            LegOutcome::SentNotConfirmed,
            LegOutcome::Acknowledged,
        );
        assert_eq!(r, Err(StopLegsError::VendorHeadCannotAcknowledge));
        for ok in [LegOutcome::SentNotConfirmed, LegOutcome::NotSent] {
            let l = vendor_legs(LegOutcome::NotSent, LegOutcome::SentNotConfirmed, ok).unwrap();
            assert_eq!(l.head_kind(), HeadKind::VendorBoard);
        }
        let l = legs(LegOutcome::NotSent, LegOutcome::SentNotConfirmed, LegOutcome::Acknowledged);
        assert_eq!(l.head_kind(), HeadKind::Plc);
        assert_eq!(l.acknowledged(), 1);
    }

    #[test]
    fn an_acknowledged_leg_must_say_whose_word_it_is() {
        // Combined review, item r1-49: an Acknowledged leg with an empty reason is a
        // claim that cannot say where it came from.
        for blank in ["", "   ", "\t\n"] {
            let ack = || StopLeg::new(LegOutcome::Acknowledged, blank);
            let other = || StopLeg::new(LegOutcome::SentNotConfirmed, "sent");
            assert_eq!(
                StopLegs::new(ack(), other(), other(), HeadKind::Plc),
                Err(StopLegsError::AcknowledgedWithoutReason(StopLegId::MotionController)),
                "{blank:?}"
            );
            assert_eq!(
                StopLegs::new(other(), other(), ack(), HeadKind::Plc),
                Err(StopLegsError::AcknowledgedWithoutReason(StopLegId::Head)),
                "{blank:?}"
            );
        }
        // A reason makes the same leg acceptable, and a blank reason is fine on a leg that
        // claims nothing.
        let said = StopLeg::new(LegOutcome::Acknowledged, "RAPIDSTOP(2) returned 0");
        let blank_ok = StopLeg::new(LegOutcome::NotSent, "");
        assert!(StopLegs::new(said, blank_ok.clone(), blank_ok, HeadKind::Plc).is_ok());
    }

    #[test]
    fn a_partly_sent_leg_is_not_sent_and_is_not_counted() {
        // Combined review, item r1-49: NotSent is documented as "did not complete", and a
        // leg that is not whole is not counted as having left this host.
        let l = StopLegs::new(
            StopLeg::new(LegOutcome::NotSent, "no link"),
            StopLeg::new(LegOutcome::NotSent, "1 of 3 gantry board frames did not leave this PC"),
            StopLeg::new(LegOutcome::SentNotConfirmed, "the head board frame left this PC"),
            HeadKind::VendorBoard,
        )
        .unwrap();
        assert!(!l.leg(StopLegId::GantryBoard).outcome().left_this_host());
        assert_eq!(l.sent(), 1);
        assert_eq!(l.not_sent(), vec![StopLegId::MotionController, StopLegId::GantryBoard]);
    }

    #[test]
    fn each_leg_is_read_back_from_its_own_slot() {
        let l = StopLegs::new(
            StopLeg::new(LegOutcome::NotSent, "zmc why"),
            StopLeg::new(LegOutcome::SentNotConfirmed, "gantry why"),
            StopLeg::new(LegOutcome::Acknowledged, "head why"),
            HeadKind::Plc,
        )
        .unwrap();
        assert_eq!(l.leg(StopLegId::MotionController).why(), "zmc why");
        assert_eq!(l.leg(StopLegId::GantryBoard).why(), "gantry why");
        assert_eq!(l.leg(StopLegId::Head).why(), "head why");
        assert_eq!(l.leg(StopLegId::Head).outcome(), LegOutcome::Acknowledged);
    }

    #[test]
    fn the_labels_are_the_servers_words() {
        assert_eq!(LegOutcome::Acknowledged.label(), "ACKNOWLEDGED");
        assert_eq!(LegOutcome::SentNotConfirmed.label(), "SENT NOT CONFIRMED");
        assert_eq!(LegOutcome::NotSent.label(), "NOT SENT");
        // The server's stop_legs values carry no comma, and neither does the label: one
        // spelling on every surface (combined review, item g1-32).
        assert_eq!(LegOutcome::SentNotConfirmed.st(), "SENT NOT CONFIRMED");
        assert_eq!(LegOutcome::NotSent.st(), "NOT SENT");
        assert_eq!(LegOutcome::Acknowledged.st(), "ACKNOWLEDGED");
    }

    /// The variant name the shared vector file uses. Exhaustive, so a new outcome cannot be
    /// added without this function, and so the vector file, being looked at.
    fn variant_name(o: LegOutcome) -> &'static str {
        match o {
            LegOutcome::Acknowledged => "Acknowledged",
            LegOutcome::SentNotConfirmed => "SentNotConfirmed",
            LegOutcome::NotSent => "NotSent",
        }
    }

    #[test]
    fn every_outcome_has_one_word_and_it_is_the_one_in_the_shared_vector_file() {
        // `testdata/stop_leg_words.txt` is also read by scripts/test_stop_leg_words.ps1,
        // which requires the same words in the server and in the page (item g1-32).
        let file = include_str!("../testdata/stop_leg_words.txt");
        let mut rows: Vec<(&str, &str)> = Vec::new();
        for line in file.lines().map(str::trim_end) {
            if line.is_empty() || line.starts_with('#') {
                continue;
            }
            let (name, word) = line.split_once('|').expect("a row is name|word");
            rows.push((name, word));
        }
        let all = [LegOutcome::Acknowledged, LegOutcome::SentNotConfirmed, LegOutcome::NotSent];
        assert_eq!(rows.len(), all.len(), "one row per outcome: {rows:?}");
        for o in all {
            let found: Vec<&(&str, &str)> =
                rows.iter().filter(|(n, _)| *n == variant_name(o)).collect();
            assert_eq!(found.len(), 1, "{o:?} must be listed exactly once: {rows:?}");
            let word = found.first().expect("listed once").1;
            assert_eq!(o.st(), word, "{o:?}: st() against the vector file");
            assert_eq!(o.label(), word, "{o:?}: label() against the vector file");
            assert!(!word.contains(','), "{o:?}: the wire word has no comma: {word:?}");
            assert_eq!(word, word.to_uppercase(), "{o:?}: the wire word is upper case");
        }
        // The three words are different words.
        let mut words: Vec<&str> = rows.iter().map(|(_, w)| *w).collect();
        words.sort_unstable();
        words.dedup();
        assert_eq!(words.len(), all.len());
    }

    #[test]
    fn the_summary_names_every_leg_and_never_says_stopped() {
        let l = legs(LegOutcome::NotSent, LegOutcome::SentNotConfirmed, LegOutcome::NotSent);
        let s = l.summary();
        assert_eq!(
            s,
            "0 of 3 acknowledged, 1 of 3 sent; motion controller: NOT SENT; \
             gantry board: SENT NOT CONFIRMED; head: NOT SENT"
        );
        assert!(!s.contains("SENT, NOT"), "the comma spelling is gone: {s}");
        assert!(!s.to_lowercase().contains("stopped"));
    }
}
