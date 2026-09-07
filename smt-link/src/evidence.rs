//! Producing the contract's [`EvidenceProof`]: the health of the placement-record
//! archive. Axiom A7 — a placement whose provenance was not durably recorded is not
//! qualifiable — so the runtime contract refuses to run when the last write failed, and
//! degrades when records back up.
//!
//! This tracks the two facts the proof needs — how many records are queued but not yet
//! durably persisted, and whether the last durable write succeeded. The actual archive
//! sink (a file, a database) calls [`EvidenceCounters::queued`] / [`flushed`] /
//! [`write_failed`]; keeping the counters separate from the sink makes them, and the
//! proof, testable with no I/O.
//!
//! [`flushed`]: EvidenceCounters::flushed

use smt_contract::runtime_contract::EvidenceProof;

/// Tracks placement-record archive health for [`EvidenceProof`].
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct EvidenceCounters {
    pending: u32,
    last_write_succeeded: bool,
}

impl Default for EvidenceCounters {
    fn default() -> Self {
        Self::new()
    }
}

impl EvidenceCounters {
    /// A fresh archive: nothing pending, and no failed write yet.
    #[must_use]
    pub fn new() -> Self {
        Self { pending: 0, last_write_succeeded: true }
    }

    /// A record was produced and queued, not yet durably written.
    pub fn queued(&mut self) {
        self.pending = self.pending.saturating_add(1);
    }

    /// A durable write of `n` queued records succeeded.
    pub fn flushed(&mut self, n: u32) {
        self.pending = self.pending.saturating_sub(n);
        self.last_write_succeeded = true;
    }

    /// A durable write failed. The records stay pending, and — per Axiom A7 — the proof
    /// now says the last write did not succeed, which the contract reads as a refusal to
    /// run until evidence can be recorded again.
    pub fn write_failed(&mut self) {
        self.last_write_succeeded = false;
    }

    /// The number of records queued but not yet durably persisted.
    #[must_use]
    pub fn pending(&self) -> u32 {
        self.pending
    }

    /// Produce the [`EvidenceProof`] for this cycle.
    #[must_use]
    pub fn proof(&self) -> EvidenceProof {
        EvidenceProof {
            pending_records: self.pending,
            last_write_succeeded: self.last_write_succeeded,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_fresh_archive_is_healthy_and_empty() {
        let p = EvidenceCounters::new().proof();
        assert_eq!(p.pending_records, 0);
        assert!(p.last_write_succeeded);
    }

    #[test]
    fn queuing_and_flushing_track_the_backlog() {
        let mut e = EvidenceCounters::new();
        e.queued();
        e.queued();
        e.queued();
        assert_eq!(e.pending(), 3);
        e.flushed(2);
        assert_eq!(e.pending(), 1);
        assert!(e.proof().last_write_succeeded);
    }

    #[test]
    fn a_failed_write_is_reported_and_leaves_records_pending() {
        let mut e = EvidenceCounters::new();
        e.queued();
        e.write_failed();
        let p = e.proof();
        assert_eq!(p.pending_records, 1);
        assert!(!p.last_write_succeeded);

        e.flushed(1); // recovery clears the flag and the backlog
        assert!(e.proof().last_write_succeeded);
        assert_eq!(e.proof().pending_records, 0);
    }

    #[test]
    fn flush_does_not_underflow() {
        let mut e = EvidenceCounters::new();
        e.flushed(5); // more than pending
        assert_eq!(e.pending(), 0);
    }
}
