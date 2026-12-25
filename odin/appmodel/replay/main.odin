// Replays traces of odin/appmodel/feed.qnt on one thread through the hub
// procedures that hub_run itself uses, and compares the whole state after every
// step.
//
// usage: replay <trace.itf.json>...
package main

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"

import appmodel ".."
import appservice "../../appservice"

fail :: proc(where_: string, what: string, args: ..any) -> ! {
	fmt.eprintf("replay %s: ", where_)
	fmt.eprintfln(what, ..args)
	os.exit(1)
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

list_of :: proc(where_: string, value: json.Value) -> []int {
	items, ok := value.(json.Array)
	if !ok {fail(where_, "not a list")}
	out := make([]int, len(items), context.temp_allocator)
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

play :: proc(path: string, states: json.Array) -> int {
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
	delivered: [dynamic]int
	defer delete(delivered)

	steps := 0
	for item, n in states {
		state, _ := item.(json.Object)
		name, _ := state["lastAction"].(json.String)
		where_ := fmt.tprintf("%s step %d %s", path, n, name)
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
				_, accepted := appmodel.hub_post(hub, 0, 0, 0)
				want, _ := state["accepted"].(json.Boolean)
				if accepted != want {fail(where_, "accepted is %v", accepted)}
			case "start":
				begun: bool
				action, begun = appmodel.hub_begin_action(hub)
				if !begun {fail(where_, "no action to start")}
			case "finish":
				appmodel.hub_finish_action(hub, action, 0)
			case "deliver":
				outcome, got := appmodel.model_outcome(&model)
				if !got {fail(where_, "no outcome")}
				append(&delivered, int(outcome.ticket))
			case "stop":
			case:
				fail(where_, "unknown action")
			}
			steps += 1
		}
		pending := 0
		if hub.pending[0] != nil {pending = (^int)(hub.pending[0].data)^}
		current := 0
		if value, has := appmodel.model_data(&model, "s", int); has {current = value^}
		queue := make([]int, hub.queued, context.temp_allocator)
		for i in 0 ..< hub.queued {
			queue[i] = int(hub.queue[(hub.queue_first + i) % appmodel.MAX_ACTIONS].ticket)
		}
		outcomes := make([]int, hub.outcome_count, context.temp_allocator)
		for i in 0 ..< hub.outcome_count {
			outcomes[i] = int(hub.outcomes[(hub.outcome_first + i) % appmodel.MAX_ACTIONS].ticket)
		}
		running := int(action.ticket) if hub.running == 1 else 0
		if draft_value != integer(where_, state["draft"]) ||
		   pending != integer(where_, state["pending"]) ||
		   current != integer(where_, state["current"]) ||
		   running != integer(where_, state["running"]) ||
		   !equal(queue, list_of(where_, state["queue"])) ||
		   !equal(outcomes, list_of(where_, state["outcomes"])) ||
		   !equal(delivered[:], list_of(where_, state["delivered"])) {
			fail(where_, "draft %d pending %d current %d running %d queue %v outcomes %v delivered %v differ", draft_value, pending, current, running, queue, outcomes, delivered[:])
		}
		free_all(context.temp_allocator)
	}
	appmodel.snapshot_free(held, hub.allocator)
	appmodel.model_destroy(&model)
	appmodel.hub_destroy(hub)
	return steps
}

main :: proc() {
	if len(os.args) < 2 {fail("usage", "replay <trace>...")}
	steps := 0
	for path in os.args[1:] {
		data, err := os.read_entire_file(path, context.allocator)
		value, jerr := json.parse(data, .JSON, true)
		if err != nil || jerr != .None {fail(path, "cannot read the trace")}
		root, _ := value.(json.Object)
		states, ok := root["states"].(json.Array)
		if !ok || len(states) < 2 {fail(path, "no states")}
		steps += play(path, states)
		json.destroy_value(value)
		delete(data)
	}
	fmt.printfln("replayed %d traces, %d steps", len(os.args) - 1, steps)
}
