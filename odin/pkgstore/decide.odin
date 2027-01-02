// Package pkgstore owns the pure decisions of the local package store: command
// admission, pin replay, database sync and dependency order. It performs no
// filesystem, process or database effect. pkgstore/local calls these same
// procedures, and so does the replay runner of model.qnt. The same rules are
// proved in proofs/Pkgstore.lean.
package pkgstore

// PKGSTORE_MUTANT compiles one broken decision so the replay must reject it.
MUTANT :: #config(PKGSTORE_MUTANT, "")
MUTANT_STALE_PIN :: "stale_pin"
MUTANT_UNSYNCED_RUN :: "unsynced_run"
MUTANT_ANY_REVISION :: "any_revision"

Verb :: enum u8 {
	Install,
	Ci,
	Update,
	Remove,
	Checkout,
	Sync,
	Run,
	Temp_Run,
}

Outcome :: enum u8 {
	Refused,
	Committed, // the store or the database changes
	Unchanged, // nothing needs writing
	Planned, // dry run
	Admitted, // read-only work or execution may proceed
}

Reason :: enum u8 {
	None,
	Invalid_Lock,
	Pending_Transaction,
	Not_Installed,
	Already_Installed,
	Missing_Dependency,
	Dependency_Cycle,
	Has_Dependents,
	Stale_Pin,
	Unsynced,
	Generation_Exhausted,
}

// What the caller observed before any write.
Facts :: struct {
	verb:                Verb,
	lock_valid:          bool,
	pending:             bool,
	installed:           bool, // the named package is in the lockfile
	overwrite:           bool,
	dry_run:             bool,
	dependencies_present: bool,
	has_dependents:      bool,
	pin_matches:         bool,
	synced:              bool, // the database digest equals the lock digest
	rows_match:          bool,
}

decide :: proc "contextless" (f: Facts) -> (Outcome, Reason) {
	// An ephemeral run never reads the store, lockfile or main database.
	if f.verb == .Temp_Run {return .Admitted, .None}
	if !f.lock_valid {return .Refused, .Invalid_Lock}
	if f.pending {return .Refused, .Pending_Transaction}
	switch f.verb {
	case .Install:
		if !f.dependencies_present {return .Refused, .Missing_Dependency}
		if f.installed && !f.overwrite {return .Refused, .Already_Installed}
		return .Committed, .None
	case .Ci:
		if !f.installed {return .Refused, .Not_Installed}
		if !f.pin_matches {return .Refused, .Stale_Pin}
		return .Committed, .None
	case .Update:
		if !f.installed {return .Refused, .Not_Installed}
		if !f.dependencies_present {return .Refused, .Missing_Dependency}
		if f.dry_run {return .Planned, .None}
		return .Committed, .None
	case .Remove:
		if !f.installed {return .Refused, .Not_Installed}
		if f.has_dependents {return .Refused, .Has_Dependents}
		return .Committed, .None
	case .Checkout:
		if !f.installed {return .Refused, .Not_Installed}
		if !f.pin_matches {return .Refused, .Stale_Pin}
		return .Admitted, .None
	case .Sync:
		if !f.pin_matches {return .Refused, .Stale_Pin}
		if f.synced && f.rows_match {return .Unchanged, .None}
		return .Committed, .None
	case .Run:
		if !f.installed {return .Refused, .Not_Installed}
		when MUTANT != MUTANT_UNSYNCED_RUN {
			if !f.synced {return .Refused, .Unsynced}
		}
		return .Admitted, .None
	case .Temp_Run:
	}
	return .Admitted, .None
}

// How far the lockfile rename, the commit point, got.
Publication :: enum u8 {
	Unpublished,
	Visible, // renamed, but the directory sync failed
	Durable,
}

Finish :: enum u8 {
	Undo, // restore the previous trees and receipts
	Keep_Pending, // keep the journal and backups; never undo a visible lockfile
	Complete,
}

publication_finish :: proc "contextless" (p: Publication) -> Finish {
	switch p {
	case .Unpublished: return .Undo
	case .Visible: return .Keep_Pending
	case .Durable: return .Complete
	}
	return .Keep_Pending
}

// The identity one locked package is replayed against.
Pin :: struct {
	name, version, digest: string,
	source_kind:           string,
	reference:             string,
	revision:              string, // the commit of a GitHub source, "" otherwise
}

pin_matches :: proc(locked, observed: Pin) -> bool {
	when MUTANT == MUTANT_STALE_PIN {
		return true
	} else when MUTANT == MUTANT_ANY_REVISION {
		a, b := locked, observed
		a.revision, b.revision = "", ""
		return a == b
	} else {
		return locked == observed
	}
}

Sync_State :: struct {
	present:    bool,
	digest:     string, // borrowed
	generation: i64,
}

is_synced :: proc(s: Sync_State, lock_digest: string) -> bool {
	return s.present && s.digest == lock_digest
}

// The generation never decreases. An unchanged state is not rewritten.
plan_sync :: proc(prior: Sync_State, lock_digest: string, rows_match: bool) -> (next: Sync_State, write: bool, reason: Reason) {
	if is_synced(prior, lock_digest) && rows_match {return prior, false, .None}
	generation := prior.generation if prior.present else 0
	if generation < 0 || generation == max(i64) {return prior, false, .Generation_Exhausted}
	return Sync_State{true, lock_digest, generation + 1}, true, .None
}
