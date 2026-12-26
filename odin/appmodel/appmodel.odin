// The read-only model that every screen of the Noko app shares: a worker thread
// runs each screen's source and hands finished, immutable snapshots to the main
// thread. docs/migration/noko-app-shell.md, section 6.2.
package appmodel

import "core:mem"
import "core:mem/virtual"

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

Action :: struct {
	ticket:  u64,
	section: int,
	verb:    u8,
	key:     u64,
}

Outcome :: struct {
	ticket:  u64,
	section: int,
	code:    u8,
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
}
