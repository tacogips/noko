// The read-only model that every screen of the Noko app shares: a worker thread
// runs each screen's source and hands finished, immutable snapshots to the main
// thread. docs/migration/noko-app-shell.md, section 6.2.
package appmodel

import "core:mem"
import "core:mem/virtual"
import "core:sync"

import appservice "../appservice"

MAX_SECTIONS :: 16
MAX_ACTIONS :: 16 // queued + running + undelivered
MAX_PROBLEM :: 160

MUTANT :: #config(APPMODEL_MUTANT, "") // test only

MIN_PERIOD_MS :: 100
MAX_PERIOD_MS :: 3_600_000

// home is borrowed and outlives the hub.
Env :: struct {
	home: string,
	desktop: ^Desktop_Runtime, // lifetime: main owns through service shutdown
	desktop_hub: ^Hub, // assigned by hub_create when desktop is present
	local_work: rawptr, // optional, owned by the native executable through source shutdown
	workflow_authoring: bool, // the native app opts in
	authoring_hub: ^Hub, // set by hub_create, borrowed by the source
	topic_disclosure: rawptr, // optional Topics owner, valid through source shutdown
	connections: rawptr, // optional local Settings controller, outlives the hub
}

Problem :: struct {
	text: [MAX_PROBLEM]u8,
	n:    int,
}

problem_set :: proc "contextless" (p: ^Problem, text: string) {
	p.n = copy(p.text[:], text)
}

problem_text :: proc "contextless" (p: ^Problem) -> string {
	return string(p.text[:p.n])
}

ACTION_VALUE_MAX :: 32

Action :: struct {
	ticket:  u64,
	section: int,
	verb:    u8,
	key:     u64,
	value:   [ACTION_VALUE_MAX]u8,
	value_n: u8,
	desktop: Desktop_Key,
	selection: Desktop_Stamp, // fences ordinary queued mutations as well as desktop actions
}

// Posts a bounded value with the action under the same queue lock as hub_post.
hub_post_value :: proc(h: ^Hub, section: int, verb: u8, key: u64, value: []u8, expected := Desktop_Stamp{}) -> (ticket: u64, ok: bool) {
	if section < 0 || section >= h.count || len(value) == 0 || len(value) > ACTION_VALUE_MAX {return 0, false}
	{
		sync.mutex_lock(&h.mutex)
		defer sync.mutex_unlock(&h.mutex)
		stamp := desktop_observe(h.env.desktop)
		if h.stopped || h.next_ticket == max(u64) || (expected != {} && stamp != expected) {return 0, false}
		used := h.queued + h.running + h.outcome_count
		when MUTANT == "queue_room" {
			used = h.queued
		}
		if used >= h.room || h.queued >= MAX_ACTIONS {return 0, false}
		h.next_ticket += 1
		ticket = h.next_ticket
		action := Action{ticket = ticket, section = section, verb = verb, key = key, selection = stamp}
		action.value_n = u8(copy(action.value[:], value))
		h.queue[(h.queue_first + h.queued) % MAX_ACTIONS] = action
		h.queued += 1
	}
	appservice.signal_notify(&h.signal)
	return ticket, true
}

Outcome :: struct {
	ticket:  u64,
	section: int,
	code:    u8,
	desktop: Desktop_Outcome,
	selection: Desktop_Stamp,
	key:     u64,
}

Read_Status :: enum u8 {
	Unchanged, // nothing to publish
	Published,
	More, // publish, then read again at once
	Failed, // problem is set; the previous snapshot stays
	// As Failed, and the same data would give the same answer: a refresh that
	// finds it is done and is not tried again.
	Damaged,
}

// Everything allocated for a snapshot comes from allocator (an arena).
Draft :: struct {
	allocator: mem.Allocator,
	data:      rawptr,
	type:      typeid,
}

draft_new :: proc(d: ^Draft, $T: typeid) -> (^T, bool) {
	value, err := new(T, d.allocator)
	if err != nil {return nil, false}
	d.data = value
	d.type = T
	return value, true
}

// All four run on the worker thread. state is owned by the source.
Source :: struct {
	id:                    string, // static, unique
	open:                  proc(env: Env, a: mem.Allocator) -> (state: rawptr, ok: bool),
	read:                  proc(state: rawptr, full: bool, stop: ^appservice.Signal, draft: ^Draft, problem: ^Problem) -> Read_Status,
	act:                   proc(state: rawptr, action: Action, stop: ^appservice.Signal) -> (code: u8), // may be nil
	selection_changed:     proc(state: rawptr), // optional reset in place on profile change
	desktop_act:           proc(state: rawptr, action: Action, stop: ^appservice.Signal) -> Desktop_Outcome,
	close:                 proc(state: rawptr),
	visible_ms, hidden_ms: int, // MIN_PERIOD_MS to MAX_PERIOD_MS
}

CODE_UNSUPPORTED :: u8(255) // act is nil or the source is not open
CODE_STOPPED :: u8(254) // the app stopped before the action started

Health :: struct {
	failed:  bool,
	problem: Problem,
	// The newest action of this section that had finished when this read did: the
	// read ran after it and after every earlier one. 0: none yet.
	acted:   u64,
	// Survives coalescing a failed read with a later successful read.
	failures: u64,
}

Sections :: bit_set[0 ..< MAX_SECTIONS; u16]

// One finished read. Owned by exactly one place: the draft of the worker,
// Hub.pending or Model.current. The arena must not move, so it is allocated with
// new.
@(private)
Snapshot :: struct {
	arena:    virtual.Arena,
	data:     rawptr,
	type:     typeid,
	revision: u64,
	selection: Desktop_Stamp,
}
