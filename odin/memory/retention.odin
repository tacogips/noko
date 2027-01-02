// Snapshot, freshness and collection decisions of R5 memory retention.
//
// Like the rest of the package this file has no files, SQLite, clocks or CLI.
// It names the facts a store observes inside one transaction and decides from
// them alone. Nothing here deletes. Age is not an input.
package memory

import "core:crypto/sha2"

// Seeded defects for the negative controls. Empty in production, when none of
// the branches exist.
RETENTION_MUTANT :: #config(RETENTION_MUTANT, "")

// Framed hashing. Every field is length delimited so no two field lists
// frame to the same bytes.
Frame :: struct {
	ctx: sha2.Context_256,
}

frame_start :: proc(label: string) -> Frame {
	f: Frame
	sha2.init_256(&f.ctx)
	frame_text(&f, label)
	return f
}

frame_u64 :: proc(f: ^Frame, v: u64) {
	b: [8]u8
	for i in 0 ..< 8 {
		b[i] = u8(v >> u64(56 - 8 * i))
	}
	sha2.update(&f.ctx, b[:])
}

frame_bytes :: proc(f: ^Frame, data: []u8) {
	frame_u64(f, u64(len(data)))
	sha2.update(&f.ctx, data)
}

frame_text :: proc(f: ^Frame, s: string) {
	frame_bytes(f, transmute([]u8)s)
}

frame_digest :: proc(f: ^Frame, d: Digest) {
	dd := d
	frame_bytes(f, dd[:])
}

frame_final :: proc(f: ^Frame) -> Digest {
	out: Digest
	sha2.final(&f.ctx, out[:])
	return out
}

// One member of a snapshot, the head of one key at capture time.
Member :: struct {
	key:     string,
	version: u64,
	state:   State,
	digest:  Digest,
}

// Open a seal over (scope, id, count). Members follow in binary key order.
seal_start :: proc(scope, id: string, count: u64) -> Frame {
	f := frame_start("noko.memory.snapshot.v1")
	frame_text(&f, scope)
	frame_text(&f, id)
	frame_u64(&f, count)
	return f
}

seal_member :: proc(f: ^Frame, m: Member) {
	frame_text(f, m.key)
	frame_u64(f, m.version)
	frame_u64(f, u64(m.state))
	frame_digest(f, m.digest)
}

Capture :: enum u8 {
	Create, // no snapshot holds the pair yet
	Replay, // the same capture again, the seal is the answer
	Conflict, // the pair is bound to a different manifest
}

// A snapshot pair binds one manifest forever.
decide_capture :: proc(exists: bool, stored, computed: Digest) -> Capture {
	if !exists {
		return .Create
	}
	when RETENTION_MUTANT == "overwrite_snapshot" {
		// A changed recapture replaces the stored manifest.
		if stored != computed {
			return .Create
		}
	}
	if stored == computed {
		return .Replay
	}
	return .Conflict
}

Output_State :: enum u8 {
	None,
	Active,
	Released,
}

Output :: struct {
	state:  Output_State,
	digest: Digest,
}

Stage :: enum u8 {
	Publish, // bytes and active root commit together
	Replay, // identical active retry
	Conflict, // released ID or different bytes
}

decide_stage :: proc(o: Output, digest: Digest) -> Stage {
	switch o.state {
	case .None:
		return .Publish
	case .Active:
		return .Replay if o.digest == digest else .Conflict
	case .Released:
		return .Conflict
	}
	return .Conflict
}

Release :: enum u8 {
	End, // the active root ends and the ID stays reserved
	Replay, // already released
	Missing, // the ID was never staged
}

decide_release :: proc(o: Output) -> Release {
	switch o.state {
	case .None:
		return .Missing
	case .Active:
		return .End
	case .Released:
		return .Replay
	}
	return .Missing
}

// The count and framed SHA-256 of every revision of the database.
Mark :: struct {
	count:  u64,
	digest: Digest,
}

// The persisted watermark of the head projection.
Index :: struct {
	present: bool,
	valid:   bool,
	mark:    Mark,
}

// A query may answer only from a present valid projection whose watermark
// equals the mark recomputed from committed revisions and whose rows equal
// the verified heads in both directions.
fresh :: proc(ix: Index, computed: Mark, rows_equal: bool) -> bool {
	when RETENTION_MUTANT == "admit_stale_index" {
		return ix.present
	}
	return ix.present && ix.valid && ix.mark == computed && rows_equal
}

// An append clears validity in its own commit.
after_append :: proc(ix: Index) -> Index {
	when RETENTION_MUTANT == "keep_valid" {
		return ix
	}
	out := ix
	out.valid = false
	return out
}

Root :: enum u8 {
	Head, // the current head of a stream in the primary scope
	Historical, // a superseded or tombstoned revision
	Snapshot, // member of an unpinned snapshot
	Pinned, // member of a pinned snapshot
	Active, // an active staged output
	Pending, // bytes of a write that has not committed
}
Roots :: bit_set[Root;u8]

// What one scan learned about one blob row. local holds roots in the primary
// scope, the smallest scope holding a revision of the digest. others holds
// roots in every other scope, and all roots of bytes with no revision.
Evidence :: struct {
	local:    Roots,
	others:   Roots,
	verified: bool, // stored size, bytes and digest agree
	owned:    bool, // every referencing row names a valid scope and owner
	complete: bool, // every root query ran to its end
	dated:    bool, // a creation time exists and is not in the future
}

protected :: proc(e: Evidence) -> bool {
	local, others := e.local, e.others
	when RETENTION_MUTANT == "ignore_historical" {
		local -= {.Historical}
		others -= {.Historical}
	} else when RETENTION_MUTANT == "ignore_others" {
		others = {}
	} else when RETENTION_MUTANT == "ignore_pinned" {
		local -= {.Pinned}
		others -= {.Pinned}
	} else when RETENTION_MUTANT == "ignore_active" {
		local -= {.Active}
		others -= {.Active}
	} else when RETENTION_MUTANT == "ignore_pending" {
		local -= {.Pending}
		others -= {.Pending}
	}
	return local != {} || others != {}
}

// Collectable only when verified, owned, complete, dated and absent from every
// root. A missing, unknown or future time keeps the blob. Age never collects.
collectable :: proc(e: Evidence) -> bool {
	return e.verified && e.owned && e.complete && e.dated && !protected(e)
}

// Apply may delete only when the plan token equals the token replanned under
// the writer lock.
admit :: proc(planned, current: Digest) -> bool {
	when RETENTION_MUTANT == "admit_stale_plan" {
		return true
	}
	return planned == current
}
