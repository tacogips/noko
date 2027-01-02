#+build darwin
package main

// The loop of `noko send --serve`: what it claims, when it gives up and when it
// returns. Everything it touches is behind Serve_Ops; delegate_darwin.odin has
// the real one.

import delegate "../../delegate"
import dstore "../../delegate/store"

// What one attempt on a queued drone did.
@(private)
Serve_Claim :: enum u8 {
	Started, // a slot owns it
	Settled, // the launch failed and that is recorded
	Unrecorded, // the launch failed and could not be recorded
	Contended, // another process holds it or has already moved it
	Failed, // its lock or the store cannot be used
}

// A one-shot host makes this many passes in a row without progress, POLL apart,
// before it gives up. A continuous host keeps trying.
@(private)
SERVE_RETRIES :: 50

// Everything the host loop touches, so that a test can script it.
@(private)
Serve_Ops :: struct {
	data:      rawptr, // lifetime: borrowed for the call of serve_loop
	cancelled: proc(data: rawptr) -> bool,
	observe:   proc(data: rawptr),
	queued:    proc(data: rawptr) -> (string, dstore.Status),
	claim:     proc(data: rawptr, slot: int, id: string) -> Serve_Claim,
	tick:      proc(data: rawptr, slot: int, stop: bool) -> (finished, recorded: bool),
	pause:     proc(data: rawptr),
}

@(private)
Serve_Cause :: enum u8 {
	None,
	Queue_Unreadable,
	Held_Elsewhere,
	Unclaimable,
}

@(private)
Serve_End :: struct {
	gave_up:    bool,
	cause:      Serve_Cause, // of the last attempt that made no progress
	unrecorded: bool, // some outcome could not be written
}

@(private)
serve_cause :: proc(c: Serve_Cause) -> string {
	switch c {
	case .None: return "no progress"
	case .Queue_Unreadable: return "the queue cannot be read"
	case .Held_Elsewhere: return "a queued drone stays held by another process"
	case .Unclaimable: return "a queued drone cannot be claimed"
	}
	return "no progress"
}

// Returns only when it owns no drone: after a signal, or, once, when the queue is
// empty or no progress is possible.
@(private)
serve_loop :: proc(ops: Serve_Ops, once: bool) -> (end: Serve_End) {
	held: [delegate.MAX_ACTIVE]bool
	stopping := false
	misses := 0
	for {
		stopping = stopping || ops.cancelled(ops.data)
		ops.observe(ops.data)
		busy := 0
		for &owned, i in held {
			if !owned {continue}
			finished, recorded := ops.tick(ops.data, i, stopping)
			if !recorded {end.unrecorded = true}
			if finished {owned = false} else {busy += 1}
		}
		// Whether a drone may still wait in the queue.
		queued := false
		if !stopping && !end.gave_up {
			cause := Serve_Cause.None
			for &owned, i in held {
				if owned {continue}
				id, status := ops.queued(ops.data)
				if status == .Not_Found {
					misses, queued = 0, false
					break
				}
				queued = true
				if status != .Ok {
					cause = .Queue_Unreadable
					break
				}
				switch ops.claim(ops.data, i, id) {
				case .Started:
					owned = true
					busy += 1
					misses, queued = 0, false
				case .Settled:
					misses = 0
				case .Unrecorded:
					misses = 0
					end.unrecorded = true
				case .Contended:
					cause = .Held_Elsewhere
				case .Failed:
					cause = .Unclaimable
				}
				if cause != .None {break}
			}
			if cause != .None {
				end.cause = cause
				misses += 1
				// Claim nothing more; the owned drones still run to their end.
				end.gave_up = once && misses >= SERVE_RETRIES
			}
		}
		if busy == 0 && (stopping || end.gave_up || (once && !queued)) {return}
		ops.pause(ops.data)
	}
}
