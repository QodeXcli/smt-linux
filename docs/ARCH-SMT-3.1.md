# ARCH-SMT-3.1 — Industrial SMT Motion Platform, v3.1 Hardened Candidate Freeze

> NOTE (added during Phase 0): this document assumes EtherCAT + CiA-402 CSP +
> 4kHz cycle + dual-channel hardware STO. The actual machine this project targets
> does NOT have that hardware (see docs/legacy-system-report.md and CLAUDE.md for
> the real hardware and the adaptations already decided). Read this document for
> the AXIOMS and design philosophy, not as literal hardware requirements.

Document status: Architecture Candidate Freeze (not Final Production Freeze)
Target class: Tier-1 industrial motion / multi-head placement platform
Cycle rate (ORIGINAL, EtherCAT-based — not achievable on actual hardware): 4 kHz
Control mode (ORIGINAL): CiA-402 CSP over EtherCAT with DC synchronization
Safety posture (ORIGINAL): Independent Safety Domain; STO dual-channel — NOT PRESENT on actual hardware
Language of record: English contracts + Rust type-level state machines

## 0. Architectural axioms

A0 Contracts before silicon — no command is issued until MachineState, SafetyState,
FaultPolicy, RuntimeContract and FrozenMachineProfile exist as typed artifacts.

A1 No authority inversion — UI cannot command Safety. Vision cannot bypass the
Constraint Engine. Motion cannot bypass Safety. Profile cannot override Hardware
Identity. Software cannot override hardware STO (where hardware STO exists — on
this machine, treat "software cannot silently claim safety authority it doesn't
have" as the operative reading). The fault handler cannot clear a Safety fault.

A2 Fault code is authoritative — caller-supplied severity is never authoritative.
Policy maps FaultCode -> severity, response, latch, isolation, reset.

A3 Reset != fault clear — a sensor may go healthy while the machine still has no
right to re-enter production. Reset requires operator identity, authorization,
timestamp, machine state and safety state.

A4 Determinism over percentiles — WCET is a bounded worst case under a defined
execution model. Percentiles are evidence, not the bound.

A5 Fault response is a function of the fault set — arbitration is not
max(severity). Combinations change the response.

A6 Physical truth is typed — every physical scalar is a PhysicalParameter<T> with
value, unit, min, max, uncertainty, source, validation and evidence. Identifiers
and hashes are not physical scalars.

A7 Evidence is a product feature — every placement carries a Placement Provenance
Record. Qualification is a first-class domain, not a spreadsheet after the fact.

A8 One-way dependency graph — contracts sit at the bottom. Runtime, motion,
perception, fieldbus, safety, fault and evidence depend inward. UI and supervisor
depend outward. Cycles are architecture defects.

A9 Degraded mode has invariants — quarantine of an axis or head is a contract, not
a flag. No command may depend on a quarantined axis. Recovery is prohibited until
stated conditions are met.

## 1. System context and product intent

The commercial differentiator is not "it moves." It is that every millimetre of
motion, every correction and every stop is reconstructable from evidence under a
frozen profile and a frozen software build.

## 3. Runtime Contract (P0)

A structured proof object produced every cycle. Never a single bool. On this
machine, the fieldbus proof surface is a serial-link proof, not an EtherCAT proof
— see smt-contract/src/runtime_contract.rs.

## 4. Fault engine (P0)

Policy is the only severity authority. Latch is a state machine, not an enum
comment. Arbitration is over the active fault set, not highest_severity().

## 9. Machine Profile compiler (P0)

Typed parameter kinds: PhysicalParameter<T> (with envelope), DerivedParameter<T>,
StructuralParameter<T> (range/enum only), Identifier (no envelope), CalibrationArtifact
(hash + validity window + residual sigma).

## 10. Evidence and Placement Provenance

PlacementProvenanceRecord { placement_id, software build hash, profile hash,
hardware identity hash, calibration hash, cycle_id/time, motion commanded/measured,
vision frame/trigger/centroid/sigma, correction requested/applied/rejected, fault,
result X/Y/Theta error }.

## 11. Degraded-mode contract and startup state machine

NORMAL -> DEGRADED: reduced velocity/acceleration policy factor, restricted
workspace, affected head/axis disabled, recovery prohibited until conditions AND
ResetRequest are satisfied. No command may depend on a quarantined axis.

Supervisory state machine (adapted for this machine, no EtherCAT-specific stages):
POWER_OFF -> BOOT -> SELF_TEST -> HARDWARE_IDENTIFIED -> PROFILE_VALIDATED ->
CALIBRATION_VALIDATED -> SAFETY_READY -> LINK_ESTABLISHED -> RT_READY -> SAFE_IDLE
-> ARMED -> PRODUCTION.

Illegal by construction: PROFILE_VALIDATED -> PRODUCTION; SAFE_IDLE -> PRODUCTION
(must pass ARMED); any state -> PRODUCTION if RuntimeContract != Valid; software ->
STO_CLEAR (n/a — no hardware STO on this machine, treat as: software cannot assert
"safe" on behalf of a safety input it doesn't have).

## 12. Crate architecture and dependency law

One-way dependency graph. smt-contract has no I/O. Runtime/motion/vision/fieldbus/
safety/fault/evidence all depend on smt-contract. Forbidden: motion -> ui,
vision -> supervisor -> motion -> vision.

(Full original document, including EtherCAT-specific timing budgets, vision
optical-exposure contracts, and the ACS/Beckhoff-era hardware binding tables from
earlier planning discussion, is available on request — this file keeps the
axioms and domain philosophy that transfer to the real hardware, per CLAUDE.md.)
