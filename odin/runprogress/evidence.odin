package runprogress

import rc "../recovery"
import rs "../runstate"

Kind :: enum u8 {Other, Output, Heartbeat, Snapshot, Warning, Usage}

// Typed evidence from the per-slot sink. Text never appears here.
Evidence :: struct {
	kind: Kind,
	generation: u64,
	key: rs.Key,
	seq: u64,
	text_len: u64,
}

// The coordinator's view of the one live worker slot.
Bound :: struct {
	live: bool,
	dispatched: bool,
	started: bool,
	generation: u64,
	key: rs.Key,
	last_seq: u64,
}

Admit :: enum u8 {
	Progress, Liveness, Ignored, Inactive, Stale_Generation, Stale_Key, Bad_Sequence,
}

// Admit one envelope against the bound slot. Only nonempty Output from the
// authenticated generation, key and exact next sequence becomes Progress.
// Heartbeats become liveness only. Snapshots, warnings and usage never move
// progress. Stale or repeated envelopes are rejected before a sequence is used.
admit :: proc(b: Bound, ev: Evidence, id: u64) -> (req: rc.Request, a: Admit) {
	if !b.live || !b.dispatched || !b.started {return {}, .Inactive}
	if ev.generation != b.generation {return {}, .Stale_Generation}
	if ev.key != b.key {return {}, .Stale_Key}
	if b.last_seq == max(u64) || ev.seq != b.last_seq + 1 {return {}, .Bad_Sequence}
	switch ev.kind {
	case .Output:
		if ev.text_len == 0 {return {}, .Ignored}
		return rc.Request{id = id, op = .Progress, key = b.key, seq = ev.seq, progress = .Output}, .Progress
	case .Heartbeat:
		return rc.Request{id = id, op = .Heartbeat, key = b.key, seq = ev.seq}, .Liveness
	case .Snapshot, .Warning, .Usage, .Other:
		return {}, .Ignored
	}
	return {}, .Ignored
}
