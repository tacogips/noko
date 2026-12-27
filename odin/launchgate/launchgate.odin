package launchgate

// The decision gate of one authenticated workflow launch listener
// (docs/migration/noko-graphql-launch.md, "Checked invariant and failure").
//
// Pure and import-free. The host feeds measured facts. There is no caller
// supplied allow bit: a commit is allowed only when the gate's own state holds
// a live published right with an authenticated, admitted borrow and every
// measured fact is true. Commit means permission to attempt the durable create.
// The runhost claim still decides whether a run exists.
//
// Every transition returns whether it was accepted. A refused transition leaves
// the value unchanged, with two named exceptions that are the point of the
// design. A commit with a failed fact invalidates the right forever, and a
// create that loses the store claim settles the listener without a start.

Phase :: enum u8 {
	New,
	Prepared,
	Published,
	Committed,
	Invalidated,
	Settled,
	Dead,
}

Gate :: struct {
	phase:            Phase,
	rights:           int, // live published rights, 0 or 1
	published:        bool,
	borrow:           bool, // a transport call is live
	authenticated:    bool,
	admitted:         bool,
	attempts:         int, // the one transport attempt, 0 or 1
	stop:             bool,
	claimed:          bool, // a store entry exists, ours or a contender's
	starts:           int, // durable creates won by this listener
	rival_starts:     int, // creates won by a contender
	releases:         int,
	ever_committed:   bool,
	ever_invalidated: bool,
}

// Facts measured by the host at the last check before the durable create.
Facts :: struct {
	intent: bool, // frozen and observed pins, source, grants and policy are equal
	owner:  bool, // the ordinary runstore owner is live and covers this root
	unused: bool, // both store entries are definitely absent
	live:   bool, // no expiry, stop or lost authority was observed
}

lg_init :: proc "contextless" (g: ^Gate) {
	g^ = {}
}

// The intent was prepared. A failed preparation settles with no right.
lg_prepare :: proc "contextless" (g: ^Gate, ok: bool) -> bool {
	if g.phase != .New { return false }
	g.phase = .Prepared if ok else .Settled
	return true
}

// The announcement succeeded. Only then is one right published. A failed
// announcement invalidates the unpublished intent.
lg_publish :: proc "contextless" (g: ^Gate, ok: bool) -> bool {
	if g.phase != .Prepared { return false }
	if !ok {
		g.phase = .Invalidated
		g.ever_invalidated = true
		return true
	}
	g.phase = .Published
	g.rights = 1
	g.published = true
	return true
}

// Reserve the one transport attempt. It is spent even when identification fails.
lg_begin :: proc "contextless" (g: ^Gate) -> bool {
	if g.phase != .Published || g.rights != 1 || g.stop || g.attempts != 0 { return false }
	g.attempts = 1
	g.borrow = true
	g.authenticated, g.admitted = false, false
	return true
}

lg_identify :: proc "contextless" (g: ^Gate, ok: bool) -> bool {
	if !g.borrow || g.authenticated || !ok { return false }
	g.authenticated = true
	return true
}

lg_admit :: proc "contextless" (g: ^Gate, ok: bool) -> bool {
	if !g.borrow || !g.authenticated || g.admitted || !ok { return false }
	g.admitted = true
	return true
}

// The last check, serialized with invalidation. Accepted only for a live
// published right with the exact authenticated, admitted borrow and every
// measured fact true. A failure at this point invalidates the right forever.
lg_commit :: proc "contextless" (g: ^Gate, f: Facts) -> bool {
	if g.phase != .Published || g.rights != 1 || !g.borrow || !g.authenticated || !g.admitted { return false }
	if g.stop || g.claimed || !f.intent || !f.owner || !f.unused || !f.live {
		g.phase = .Invalidated
		g.rights = 0
		g.ever_invalidated = true
		return false
	}
	g.phase = .Committed
	g.rights = 0
	g.ever_committed = true
	return true
}

// Independent facts specific to a launcher-selected catalog head.
Catalog_Facts :: struct {
	read, source, launch: bool,
	owner_pair, current_key, active: bool,
	revision, instance, request: bool,
}

lg_catalog_commit :: proc "contextless" (g: ^Gate, base: Facts, catalog: Catalog_Facts) -> bool {
	f := base
	f.intent = f.intent && catalog.read && catalog.source && catalog.launch &&
		catalog.owner_pair && catalog.current_key && catalog.active &&
		catalog.revision && catalog.instance && catalog.request
	return lg_commit(g, f)
}

// The durable create under the runhost claim. Accepted means this listener
// started the run. A lost claim settles without a start and never restores the
// right.
lg_create :: proc "contextless" (g: ^Gate) -> bool {
	if g.phase != .Committed || g.starts != 0 { return false }
	if g.claimed {
		g.phase = .Settled
		return false
	}
	g.claimed = true
	g.starts = 1
	return true
}

// A contender created the entry first. Only an unclaimed store admits it.
lg_rival :: proc "contextless" (g: ^Gate) -> bool {
	if g.claimed { return false }
	g.claimed = true
	g.rival_starts = 1
	return true
}

// Disconnect, expiry or drift observed before commit. After commit it cannot
// restore or withdraw the right and is refused.
lg_invalidate :: proc "contextless" (g: ^Gate) -> bool {
	if g.phase != .Published { return false }
	g.phase = .Invalidated
	g.rights = 0
	g.ever_invalidated = true
	return true
}

// A stop before commit invalidates. A stop after commit only stops new work.
lg_stop :: proc "contextless" (g: ^Gate) -> bool {
	if g.stop || g.phase == .Dead || g.phase == .Settled { return false }
	g.stop = true
	if g.phase == .Published {
		g.phase = .Invalidated
		g.rights = 0
		g.ever_invalidated = true
	}
	return true
}

// The transport call returned.
lg_finish :: proc "contextless" (g: ^Gate) -> bool {
	if !g.borrow { return false }
	g.borrow = false
	return true
}

// Settle after the create outcome is known or the right is gone. Refused while
// the borrow is live.
lg_settle :: proc "contextless" (g: ^Gate) -> bool {
	if g.borrow { return false }
	if g.phase != .Committed && g.phase != .Invalidated { return false }
	g.phase = .Settled
	return true
}

// One orderly release of the owner, listener and token. Refused while borrowed.
lg_release :: proc "contextless" (g: ^Gate) -> bool {
	if g.borrow || g.phase != .Settled || g.releases != 0 { return false }
	g.releases = 1
	return true
}

// Abstract process death. No right survives and no release is counted.
lg_hard_exit :: proc "contextless" (g: ^Gate) -> bool {
	if g.phase == .Dead || g.releases != 0 { return false }
	g.phase = .Dead
	g.rights = 0
	g.borrow = false
	g.stop = true
	return true
}

// The invariants asserted after every step by tests and replay.
lg_invariant :: proc "contextless" (g: ^Gate) -> bool {
	if g.rights < 0 || g.rights > 1 { return false }
	if g.rights == 1 && (g.phase != .Published || !g.published) { return false }
	if g.attempts < 0 || g.attempts > 1 || g.releases < 0 || g.releases > 1 { return false }
	if g.starts < 0 || g.rival_starts < 0 || g.starts + g.rival_starts > 1 { return false }
	if g.starts == 1 && (!g.ever_committed || !g.claimed) { return false }
	if g.ever_committed && (g.ever_invalidated || !g.published || !g.authenticated || !g.admitted || g.attempts != 1) { return false }
	if g.phase == .Committed && !g.ever_committed { return false }
	if g.phase == .Invalidated && (g.rights != 0 || g.starts != 0) { return false }
	if g.admitted && !g.authenticated { return false }
	if g.authenticated && g.attempts != 1 { return false }
	if g.borrow && g.attempts != 1 { return false }
	if g.phase == .Dead && (g.rights != 0 || g.borrow) { return false }
	if g.releases == 1 && (g.phase != .Settled || g.borrow) { return false }
	return true
}
