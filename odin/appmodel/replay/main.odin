// Replays traces of odin/appmodel/feed.qnt on one thread through the hub
// procedures that hub_run itself uses, and compares the whole state after every
// step, including the first: payloads, revisions, counters, the stop and what it
// settled.
//
// usage: replay [-fail-after=N] <trace.itf.json>...
//
// Exit 3 with "mismatch step=N field=NAME trace=PATH" when production differs
// from a trace; exit 1 when a trace cannot be replayed, also for lack of memory:
// an observation that is incomplete is never compared. -fail-after is a control
// of that rule: the replay's own lists get N allocations and no more.
package main

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"

import appmodel ".."
import appservice "../../appservice"

fail :: proc(where_: string, what: string, args: ..any) -> ! {
	fmt.eprintf("replay %s: ", where_)
	fmt.eprintfln(what, ..args)
	os.exit(1)
}

MISMATCH :: 3

mismatch :: proc(path: string, step: int, field: string) -> ! {
	fmt.eprintfln("mismatch step=%d field=%s trace=%s", step, field, path)
	os.exit(MISMATCH)
}

flag :: proc(where_: string, value: json.Value) -> bool {
	v, ok := value.(json.Boolean)
	if !ok {fail(where_, "not a boolean")}
	return bool(v)
}

integer :: proc(where_: string, value: json.Value) -> int {
	#partial switch v in value {
	case json.Object:
		text, ok := v["#bigint"].(json.String)
		if !ok {break}
		n, parsed := strconv.parse_int(text, 10)
		if parsed {return n}
	case json.Integer:
		return int(v)
	}
	fail(where_, "not a number")
}

// An allocator of the replay's own lists that can run out. left is shared by
// both lists' allocators and is negative when it never does.
Scarce :: struct {
	backing: mem.Allocator,
	left:    ^int, // lifetime: a local of main, which outlives every replay
}

scarce_proc :: proc(
	data: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	location := #caller_location,
) -> ([]byte, mem.Allocator_Error) {
	s := (^Scarce)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if s.left^ == 0 {return nil, .Out_Of_Memory}
		if s.left^ > 0 {s.left^ -= 1}
	}
	return s.backing.procedure(s.backing.data, mode, size, alignment, old_memory, old_size, location)
}

numbers :: proc(where_: string, count: int, a: mem.Allocator) -> []int {
	out, err := make([]int, count, a)
	if err != nil {fail(where_, "out of memory")}
	return out
}

add :: proc(where_: string, list: ^[dynamic]int, values: ..int) {
	n, err := append(list, ..values)
	if err != nil || n != len(values) {fail(where_, "out of memory")}
}

list_of :: proc(where_: string, value: json.Value, a: mem.Allocator) -> []int {
	items, ok := value.(json.Array)
	if !ok {fail(where_, "not a list")}
	out := numbers(where_, len(items), a)
	for item, i in items {
		out[i] = integer(where_, item)
	}
	return out
}

open_dummy :: proc(env: appmodel.Env, a: mem.Allocator) -> (rawptr, bool) {return nil, true}
read_dummy :: proc(state: rawptr, full: bool, stop: ^appservice.Signal, draft: ^appmodel.Draft, problem: ^appmodel.Problem) -> appmodel.Read_Status {
	return .Unchanged
}
close_dummy :: proc(state: rawptr) {}

equal :: proc(a, b: []int) -> bool {
	if len(a) != len(b) {return false}
	for v, i in a {
		if v != b[i] {return false}
	}
	return true
}

// history holds what lasts for a trace, scratch what one step observes.
play :: proc(path: string, states: json.Array, history, scratch: mem.Allocator) -> int {
	source := appmodel.Source {
		id         = "s",
		open       = open_dummy,
		read       = read_dummy,
		close      = close_dummy,
		visible_ms = 100,
		hidden_ms  = 100,
	}
	hub, ok := appmodel.hub_create({}, []appmodel.Source{source}, context.allocator)
	if !ok {fail(path, "cannot create a hub")}
	hub.room = 2
	model := appmodel.Model{hub = hub}

	held: ^type_of(hub.pending[0]^)
	draft: appmodel.Draft
	draft_value := 0
	revisions := 0
	action: appmodel.Action
	delivered, delivered_err := make([dynamic]int, history)
	dropped, dropped_err := make([dynamic]int, history) // delivered with CODE_STOPPED
	if delivered_err != nil || dropped_err != nil {fail(path, "out of memory")}
	defer delete(delivered)
	defer delete(dropped)
	accepted := false // the answer to the last post

	steps := 0
	for item, n in states {
		state, _ := item.(json.Object)
		name, _ := state["lastAction"].(json.String)
		where_ := fmt.tprintf("%s step %d %s", path, n, name)
		// The model's current before this step.
		previous := 0
		if model.current[0] != nil {previous = int(model.current[0].revision)}
		if n > 0 {
			switch name {
			case "build":
				begun: bool
				held, draft, begun = appmodel.snapshot_begin(hub)
				if !begun {fail(where_, "no snapshot")}
				value, made := appmodel.draft_new(&draft, int)
				if !made {fail(where_, "no draft")}
				revisions += 1
				value^ = revisions
				draft_value = revisions
			case "publish":
				appmodel.hub_publish(hub, 0, held, draft)
				held, draft, draft_value = nil, {}, 0
			case "take":
				appmodel.model_take(&model)
			case "post":
				_, accepted = appmodel.hub_post(hub, 0, 0, 0)
			case "start":
				begun: bool
				action, begun = appmodel.hub_begin_action(hub)
				if !begun {mismatch(path, n, "running")}
			case "finish":
				appmodel.hub_finish_action(hub, action, 0)
			case "deliver":
				outcome, got := appmodel.model_outcome(&model)
				if !got {mismatch(path, n, "delivered")}
				add(where_, &delivered, int(outcome.ticket))
				if outcome.code == appmodel.CODE_STOPPED {add(where_, &dropped, int(outcome.ticket))}
			case "stop":
				appmodel.hub_stop(hub)
			case:
				fail(where_, "unknown action")
			}
			steps += 1
		}
		pending, pending_revision := 0, 0
		if hub.pending[0] != nil {
			pending = (^int)(hub.pending[0].data)^
			pending_revision = int(hub.pending[0].revision)
		}
		current, current_revision := 0, 0
		if value, has := appmodel.model_data(&model, "s", int); has {current = value^}
		if model.current[0] != nil {current_revision = int(model.current[0].revision)}
		queue := numbers(where_, hub.queued, scratch)
		for i in 0 ..< hub.queued {
			queue[i] = int(hub.queue[(hub.queue_first + i) % appmodel.MAX_ACTIONS].ticket)
		}
		outcomes := numbers(where_, hub.outcome_count, scratch)
		settled, settled_err := make([dynamic]int, 0, len(dropped) + hub.outcome_count, scratch)
		if settled_err != nil {fail(where_, "out of memory")}
		add(where_, &settled, ..dropped[:])
		for i in 0 ..< hub.outcome_count {
			outcome := hub.outcomes[(hub.outcome_first + i) % appmodel.MAX_ACTIONS]
			outcomes[i] = int(outcome.ticket)
			if outcome.code == appmodel.CODE_STOPPED {add(where_, &settled, int(outcome.ticket))}
		}
		running := int(action.ticket) if hub.running == 1 else 0
		// The model reserves a revision when it builds; the hub counts at publish.
		reserved := 1 if held != nil else 0

		want_queue := list_of(where_, state["queue"], scratch)
		want_outcomes := list_of(where_, state["outcomes"], scratch)
		want_delivered := list_of(where_, state["delivered"], scratch)
		want_dropped := list_of(where_, state["dropped"], scratch)

		want :: proc(where_: string, state: json.Object, name: string) -> int {
			return integer(where_, state[name])
		}
		if draft_value != want(where_, state, "draft") {mismatch(path, n, "draft")}
		if pending != want(where_, state, "pending") {mismatch(path, n, "pending")}
		if pending_revision != want(where_, state, "pending") {mismatch(path, n, "pendingRevision")}
		if current != want(where_, state, "current") {mismatch(path, n, "current")}
		if current_revision != want(where_, state, "current") {mismatch(path, n, "currentRevision")}
		if previous != want(where_, state, "previous") {mismatch(path, n, "previous")}
		if running != want(where_, state, "running") {mismatch(path, n, "running")}
		if !equal(queue, want_queue) {mismatch(path, n, "queue")}
		if !equal(outcomes, want_outcomes) {mismatch(path, n, "outcomes")}
		if !equal(delivered[:], want_delivered) {mismatch(path, n, "delivered")}
		if accepted != flag(where_, state["accepted"]) {mismatch(path, n, "accepted")}
		if int(hub.revision) + 1 + reserved != want(where_, state, "nextRevision") {mismatch(path, n, "nextRevision")}
		if int(hub.next_ticket) + 1 != want(where_, state, "nextTicket") {mismatch(path, n, "nextTicket")}
		if hub.stopped != flag(where_, state["stopped"]) {mismatch(path, n, "stopped")}
		if !equal(settled[:], want_dropped) {mismatch(path, n, "dropped")}
		free_all(context.temp_allocator)
	}
	appmodel.snapshot_free(held, hub.allocator)
	appmodel.model_destroy(&model)
	appmodel.hub_destroy(hub)
	return steps
}

main :: proc() {
	paths := os.args[1:]
	left := -1
	if len(paths) > 0 && strings.has_prefix(paths[0], "-fail-after=") {
		count, parsed := strconv.parse_int(paths[0][len("-fail-after="):], 10)
		if !parsed || count < 0 {fail("usage", "-fail-after needs a count")}
		left, paths = count, paths[1:]
	}
	if len(paths) == 0 {fail("usage", "replay [-fail-after=N] <trace>...")}
	history_of := Scarce{context.allocator, &left}
	scratch_of := Scarce{context.temp_allocator, &left}
	history := mem.Allocator{scarce_proc, &history_of}
	scratch := mem.Allocator{scarce_proc, &scratch_of}
	steps := 0
	for path in paths {
		data, err := os.read_entire_file(path, context.allocator)
		value, jerr := json.parse(data, .JSON, true)
		if err != nil || jerr != .None {fail(path, "cannot read the trace")}
		root, _ := value.(json.Object)
		states, ok := root["states"].(json.Array)
		if !ok || len(states) < 2 {fail(path, "no states")}
		steps += play(path, states, history, scratch)
		json.destroy_value(value)
		delete(data)
	}
	fmt.printfln("replayed %d traces, %d steps", len(paths), steps)
}
