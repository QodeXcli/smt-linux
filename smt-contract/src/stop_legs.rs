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
//! * [`LegOutcome::NotSent`] means nothing reached that controller from this host, for the
//!   reason the leg carries.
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
    /// Nothing reached this controller from this host.
    NotSent,
}

impl LegOutcome {
    /// The words a line of text uses.
    #[must_use]
    pub const fn label(self) -> &'static str {
        match self {
            LegOutcome::Acknowledged => "ACKNOWLEDGED",
            LegOutcome::SentNotConfirmed => "SENT, NOT CONFIRMED",
            LegOutcome::NotSent => "NOT SENT",
        }
    }

    /// The value the server's `stop_legs` uses for the same outcome (no comma).
    #[must_use]
    pub const fn st(self) -> &'static str {
        match self {
            LegOutcome::Acknowledged => "ACKNOWLEDGED",
            LegOutcome::SentNotConfirmed => "SENT NOT CONFIRMED",
            LegOutcome::NotSent => "NOT SENT",
        }
    }

    /// Did the stop leave this host on this leg (acknowledged or not)?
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

/// Why a set of legs cannot be built.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum StopLegsError {
    /// The gantry board was given the outcome `Acknowledged`. The vendor gantry board
    /// acknowledges nothing on any topology (`docs/HEAD-BACKEND.md` section 6.1), so an
    /// acknowledgement from it is not a thing that can have happened.
    GantryBoardCannotAcknowledge,
}

/// The three legs of one software stop.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct StopLegs {
    motion_controller: StopLeg,
    gantry_board: StopLeg,
    head: StopLeg,
}

impl StopLegs {
    /// The number of controllers a stop has to reach.
    pub const TOTAL: usize = 3;

    /// Build the legs of a stop.
    ///
    /// # Errors
    /// [`StopLegsError::GantryBoardCannotAcknowledge`] if the gantry board's leg is
    /// `Acknowledged`: the board acknowledges nothing, so the claim is refused rather
    /// than counted.
    pub fn new(
        motion_controller: StopLeg,
        gantry_board: StopLeg,
        head: StopLeg,
    ) -> Result<Self, StopLegsError> {
        if gantry_board.outcome() == LegOutcome::Acknowledged {
            return Err(StopLegsError::GantryBoardCannotAcknowledge);
        }
        Ok(Self { motion_controller, gantry_board, head })
    }

    /// A stop that left this host on no leg, for the reason given. It cannot fail, so a
    /// caller that has gone wrong building its legs can still say, in the pessimistic
    /// direction, that nothing was sent.
    #[must_use]
    pub fn none_sent(why: &str) -> Self {
        let leg = || StopLeg::new(LegOutcome::NotSent, why);
        Self { motion_controller: leg(), gantry_board: leg(), head: leg() }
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

    /// How many legs the stop left this host on, acknowledged or not.
    #[must_use]
    pub fn sent(&self) -> usize {
        StopLegId::ALL.iter().filter(|id| self.leg(**id).outcome().left_this_host()).count()
    }

    /// The legs nothing reached, in report order.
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

    fn legs(m: LegOutcome, g: LegOutcome, h: LegOutcome) -> StopLegs {
        StopLegs::new(leg(m), leg(g), leg(h)).unwrap()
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
        let l = StopLegs::none_sent("the legs could not be built");
        assert_eq!(l.sent(), 0);
        assert_eq!(l.acknowledged(), 0);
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
        let r = StopLegs::new(
            leg(LegOutcome::NotSent),
            leg(LegOutcome::Acknowledged),
            leg(LegOutcome::NotSent),
        );
        assert_eq!(r, Err(StopLegsError::GantryBoardCannotAcknowledge));
        // The other two legs may be acknowledged: the ZMC returns codes, the head PLC
        // reads its latch back.
        assert!(StopLegs::new(
            leg(LegOutcome::Acknowledged),
            leg(LegOutcome::SentNotConfirmed),
            leg(LegOutcome::Acknowledged)
        )
        .is_ok());
    }

    #[test]
    fn each_leg_is_read_back_from_its_own_slot() {
        let l = StopLegs::new(
            StopLeg::new(LegOutcome::NotSent, "zmc why"),
            StopLeg::new(LegOutcome::SentNotConfirmed, "gantry why"),
            StopLeg::new(LegOutcome::Acknowledged, "head why"),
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
        assert_eq!(LegOutcome::SentNotConfirmed.label(), "SENT, NOT CONFIRMED");
        assert_eq!(LegOutcome::NotSent.label(), "NOT SENT");
        // The server's stop_legs values carry no comma.
        assert_eq!(LegOutcome::SentNotConfirmed.st(), "SENT NOT CONFIRMED");
        assert_eq!(LegOutcome::NotSent.st(), "NOT SENT");
        assert_eq!(LegOutcome::Acknowledged.st(), "ACKNOWLEDGED");
    }

    #[test]
    fn the_summary_names_every_leg_and_never_says_stopped() {
        let l = legs(LegOutcome::NotSent, LegOutcome::SentNotConfirmed, LegOutcome::NotSent);
        let s = l.summary();
        assert_eq!(
            s,
            "0 of 3 acknowledged, 1 of 3 sent; motion controller: NOT SENT; \
             gantry board: SENT, NOT CONFIRMED; head: NOT SENT"
        );
        assert!(!s.to_lowercase().contains("stopped"));
    }
}
