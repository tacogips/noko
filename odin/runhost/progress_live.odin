package runhost

// Live state of one monitored worker (R3-F1). The worker thread owns only the
// bounded evidence ring and the one-shot started token. Every other field is
// written by the coordinator alone. Nothing here holds prompt text, a response,
// a credential or a raw provider event, only typed classes and byte counts.

import fr "../flowrun"
import rp "../runprogress"
import rs "../runstate"
import st "../runstore"
import sr "../sessionreport"
import sv "../sessionview"
import "base:intrinsics"
import "core:time"

// Bounds of the live monitor. The ring holds evidence between two coordinator
// passes. A flood fills it and then closes admission instead of growing.
PROGRESS_RING :: 64
PROGRESS_BATCH :: 32
PROGRESS_DRAIN_CAP_MS :: 5000
PROGRESS_START_TRIES :: 50

// Decision codes carried by evidence entries. DECISION_REPLACE is owned by
// runstore. A zero code is a host-only entry.
DECISION_CLAIM :: 1
DECISION_START :: 2
DECISION_PROGRESS :: 3
DECISION_TICK :: 4
DECISION_STOP_CONFIRMED :: 5
DECISION_COMPLETE :: 6

Ring_Entry :: struct {
	kind:       rp.Kind,
	generation: u64,
	key:        rs.Key,
	seq:        u64,
	text_len:   u64,
	watch_stamp: rp.Watch_Ingress_Stamp,
	at:         sv.Event_Time, // local UTC receipt of the backend callback
}

// The producer clock. Tests inject their own.
Event_Clock :: #type proc() -> sv.Event_Time

// Single producer (the worker thread), single consumer (the coordinator).
Evidence_Ring :: struct {
	entries:    [PROGRESS_RING]Ring_Entry,
	head, tail: u32, // atomic counters, consumer and producer
	lost:       u32, // atomic, set once the ring was full
	started:    u64, // atomic, the job token of the one Started event
	generation: u64, // bound at launch, read by the producer
	key:        rs.Key,
	seq:        u64, // producer only
	clock:      Event_Clock, // set at reset, read by the producer
}

// The engine decision that rides on the next journal record. The image bytes
// stay in the session's export buffer until the entry is published.
Attach :: struct {
	active:      bool,
	op:          rs.Operation, // the record that owns the engine step
	key:         rs.Key, // record.event.key that the record must carry
	engine_key:  rs.Key, // key of the entry, zero for a replacement (fresh key)
	decision:    u32,
	charge:      u32,
	request:     st.Digest,
	image:       st.Digest,
	image_size:  u32,
	engine_head: u64,
	// The trailing Usage step of a paired entry (RC3).
	paired:      bool,
	usage:       st.Usage_Step,
}

// The pending classes of one attempt as frozen with their owning record.
@(private)
Event_Batch :: struct {
	key:    rs.Key,
	last:   u64,
	recent: sr.Recent,
}

// The one live worker of a monitored run.
Live :: struct {
	active:          bool,
	slot:            int,
	job:             ^fr.Job,
	token:           u64,
	env:             Envelope,
	bound:           rp.Bound,
	start_committed: bool,
	stopping:        bool,
	closed:          bool, // admission stopped by a gap or an overflow
	pending_output:  bool,
	next_tick_ms:    u64,
	live_ms:         u64, // coalesced liveness, never journaled
	// Latest admitted receipt instant not yet published for this attempt.
	pending_at:      sv.Event_Time,
	// Admitted classes not yet published for this attempt and the sequence of
	// the newest one.
	pending_events:  sr.Recent,
	pending_seq:     u64,
}

@(private)
ring_reset :: proc(r: ^Evidence_Ring, generation: u64, key: rs.Key) {
	r^ = {}
	r.generation = generation
	r.key = key
	r.clock = utc_event_time
}

// Current UTC as a checked millisecond.
@(private)
utc_event_time :: proc() -> sv.Event_Time {
	return sv.event_time_from_unix_nanos(time.time_to_unix_nano(time.now()))
}

// Producer side with explicit binding. The sink calls it with the ring's own
// binding. A stale producer is rejected by the consumer, never by the ring.
@(private)
ring_push :: proc(r: ^Evidence_Ring, e: Ring_Entry) -> bool {
	tail := intrinsics.atomic_load_explicit(&r.tail, .Relaxed)
	head := intrinsics.atomic_load_explicit(&r.head, .Acquire)
	if tail - head >= PROGRESS_RING {
		intrinsics.atomic_store_explicit(&r.lost, 1, .Release)
		return false
	}
	r.entries[tail % PROGRESS_RING] = e
	intrinsics.atomic_store_explicit(&r.tail, tail + 1, .Release)
	return true
}

@(private)
ring_pop :: proc(r: ^Evidence_Ring) -> (e: Ring_Entry, ok: bool) {
	head := intrinsics.atomic_load_explicit(&r.head, .Relaxed)
	tail := intrinsics.atomic_load_explicit(&r.tail, .Acquire)
	if head == tail {
		return {}, false
	}
	e = r.entries[head % PROGRESS_RING]
	intrinsics.atomic_store_explicit(&r.head, head + 1, .Release)
	return e, true
}

@(private)
ring_lost :: proc(r: ^Evidence_Ring) -> bool {
	return intrinsics.atomic_load_explicit(&r.lost, .Acquire) != 0
}

@(private)
ring_started :: proc(r: ^Evidence_Ring, token: u64) -> bool {
	return token != 0 && intrinsics.atomic_load_explicit(&r.started, .Acquire) == token
}

// Worker side of the per-slot evidence sink. Only the class and the byte count
// are kept, and the sequence is assigned here in arrival order.
@(private)
progress_emit_evidence :: proc(ctx: rawptr, token: u64, class: fr.Event_Class, text_len: u64) {
	r := (^Evidence_Ring)(ctx)
	if r == nil || token == 0 {
		return
	}
	// Sampled at callback receipt, before the ring publication.
	at: sv.Event_Time
	if r.clock != nil {
		at = r.clock()
	}
	kind := rp.Kind.Other
	switch class {
	case .Output: kind = .Output
	case .Snapshot: kind = .Snapshot
	case .Warning: kind = .Warning
	case .Usage: kind = .Usage
	case .Other: kind = .Other
	}
	if r.seq == max(u64) {
		intrinsics.atomic_store_explicit(&r.lost, 1, .Release)
		return
	}
	next := r.seq + 1
	if ring_push(r, {kind = kind, generation = r.generation, key = r.key, seq = next, text_len = text_len, at = at}) {
		r.seq = next
	}
}

// Worker side of the one Started event. It never records dispatch.
@(private)
progress_emit_start :: proc(ctx: rawptr, token: u64) {
	r := (^Evidence_Ring)(ctx)
	if r != nil && token != 0 {
		intrinsics.atomic_store_explicit(&r.started, token, .Release)
	}
}
