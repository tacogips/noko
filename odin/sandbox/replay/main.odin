// Replays traces of odin/sandbox/machine.qnt against the production step. For
// each turn the facts are built from the state before it; phase, cause and act
// must be the model's. Every other action leaves phase and cause alone.
//
// usage: replay <trace.itf.json>...
package main

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import sandbox ".."

fail :: proc(where_: string, what: string, args: ..any) -> ! {
	fmt.eprintf("replay %s: ", where_)
	fmt.eprintfln(what, ..args)
	os.exit(1)
}

text_of :: proc(state: json.Object, key, where_: string) -> string {
	s, ok := state[key].(json.String)
	if !ok {fail(where_, "%s is not a string", key)}
	return s
}

flag_of :: proc(state: json.Object, key, where_: string) -> bool {
	b, ok := state[key].(json.Boolean)
	if !ok {fail(where_, "%s is not a boolean", key)}
	return b
}

integer_of :: proc(state: json.Object, key, where_: string) -> int {
	o, ok := state[key].(json.Object)
	if !ok {fail(where_, "%s is not an integer", key)}
	digits, sok := o["#bigint"].(json.String)
	n, pok := strconv.parse_int(digits)
	if !sok || !pok {fail(where_, "%s is not an integer", key)}
	return n
}

phase_name :: proc(p: sandbox.Phase) -> string {
	names := [sandbox.Phase]string {
		.Running = "running", .Stopping = "stopping", .Killing = "killing", .Confirming = "confirming",
		.Draining = "draining", .Done = "done", .Lost = "lost",
	}
	return names[p]
}

cause_name :: proc(c: sandbox.Cause) -> string {
	names := [sandbox.Cause]string{.None = "none", .Exited = "exited", .Timeout = "timeout", .Cancelled = "cancelled"}
	return names[c]
}

act_name :: proc(a: sandbox.Act) -> string {
	names := [sandbox.Act]string{.Wait = "wait", .Term_Group = "term_group", .Kill_Group = "kill_group", .Reap = "reap"}
	return names[a]
}

phase_of :: proc(name, where_: string) -> sandbox.Phase {
	for p in sandbox.Phase {
		if phase_name(p) == name {return p}
	}
	fail(where_, "unknown phase %q", name)
}

cause_of :: proc(name, where_: string) -> sandbox.Cause {
	for c in sandbox.Cause {
		if cause_name(c) == name {return c}
	}
	fail(where_, "unknown cause %q", name)
}

facts_of :: proc(state: json.Object, where_: string) -> sandbox.Facts {
	leader := text_of(state, "leader", where_)
	members := integer_of(state, "members", where_)
	ending := integer_of(state, "ending", where_)
	group: sandbox.Group = .Gone
	if leader == "running" || members > 0 {
		group = .Live
	} else if leader == "ended" || ending > 0 {
		group = .Ending
	}
	return {
		group = group,
		exited = leader != "running",
		cancel = flag_of(state, "cancel", where_),
		deadline = flag_of(state, "deadline", where_),
		grace_over = flag_of(state, "graceOver", where_),
		kill_over = flag_of(state, "killOver", where_),
		drained = flag_of(state, "drained", where_),
		drain_over = flag_of(state, "drainOver", where_),
	}
}

main :: proc() {
	if len(os.args) < 2 {fail("usage", "replay <trace>...")}
	turns := 0
	for path in os.args[1:] {
		data, err := os.read_entire_file(path, context.allocator)
		value, jerr := json.parse(data, .JSON, true)
		if err != nil || jerr != .None {fail(path, "cannot read the trace")}
		root, _ := value.(json.Object)
		states, ok := root["states"].(json.Array)
		if !ok || len(states) < 2 {fail(path, "no states")}
		before: json.Object
		for item, n in states {
			state, _ := item.(json.Object)
			action, _ := state["lastAction"].(json.Object)
			where_ := fmt.tprintf("%s step %d", path, n)
			name := text_of(action, "name", where_)
			phase := text_of(state, "phase", where_)
			cause := text_of(state, "cause", where_)
			if n == 0 {
				if name != "init" {fail(where_, "first state is not init")}
			} else if name == "turn" {
				m := sandbox.Machine {
					phase = phase_of(text_of(before, "phase", where_), where_),
					cause = cause_of(text_of(before, "cause", where_), where_),
				}
				next, act := sandbox.step(m, facts_of(before, where_))
				want := text_of(action, "act", where_)
				if phase_name(next.phase) != phase || cause_name(next.cause) != cause || act_name(act) != want {
					fail(where_, "step gave %v %v %v, the model %s %s %s", next.phase, next.cause, act, phase, cause, want)
				}
				turns += 1
			} else if text_of(before, "phase", where_) != phase || text_of(before, "cause", where_) != cause {
				fail(where_, "%s changed the machine", name)
			}
			before = state
		}
	}
	if turns == 0 {fail("trace", "no turn was replayed")}
	fmt.printfln("replayed %d traces, %d turns", len(os.args) - 1, turns)
}
