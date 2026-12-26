package main

// ITF replay for odin/webeditor/model.qnt. Each row decodes `inp`, runs the
// public production decisions and compares every field of `s`. `vectors` mode
// runs the Lean #guard rows against the production guard. A mismatch names the
// first differing field, status first. Success prints the number of checks
// that completed.

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:mem"
import "core:strconv"
import "core:strings"
import we "../../../odin/webeditor"

Context :: struct {
	present, owner: bool,
	counter:        u64,
	choice:         int,
	registry:       we.Registry,
}

Runner :: struct {
	ctxs:   [2]Context,
	status: string,
	// lifetime: a literal, or the text of an execution in ctxs. An issued step
	// never changes, and the runner outlives every comparison.
	shown:  string,
	tokens: int,
}

fail :: proc(text: string, detail: string = "") -> ! {
	fmt.eprintln(text, detail)
	os.exit(1)
}

integer :: proc(value: json.Value) -> int {
	#partial switch v in value {
	case json.Object:
		digits, ok := v["#bigint"].(json.String)
		if ok {
			parsed, good := strconv.parse_int(digits)
			if good {return parsed}
		}
	case json.Integer:
		return int(v)
	}
	fail("DECODE integer")
}

text :: proc(value: json.Value) -> string {
	v, ok := value.(json.String)
	if !ok {fail("DECODE string")}
	return v
}

flag :: proc(value: json.Value) -> bool {
	v, ok := value.(json.Boolean)
	if !ok {fail("DECODE boolean")}
	return v
}

object :: proc(value: json.Value) -> json.Object {
	v, ok := value.(json.Object)
	if !ok {fail("DECODE object")}
	return v
}

array :: proc(value: json.Value) -> json.Array {
	v, ok := value.(json.Array)
	if !ok {fail("DECODE array")}
	return v
}

token :: proc(run: ^Runner) -> (out: we.Token) {
	run.tokens += 1
	for &b in out {b = '0'}
	value := run.tokens
	for i := len(out) - 1; value > 0; i -= 1 {
		out[i] = u8('0' + value % 10)
		value /= 10
	}
	return out
}

// The revisions a client would have read, derived by the production digests.
copy_revision :: proc(counter: u64, choice: int) -> we.Revision {
	current := "right" if choice == 1 else "left"
	return we.copy_revision("main", "demo", transmute([]u8)string("left"), counter, transmute([]u8)current)
}

asset_revision :: proc(choice: int) -> we.Revision {
	return we.asset_revision("pick", transmute([]u8)string("right" if choice == 1 else "left"))
}

admit :: proc(run: ^Runner, c: ^Context, index: int, profile: string, writes: bool) -> we.Status {
	return we.admit_request({profile = "main", writable = index == 0}, profile, c.owner, writes)
}

status_word :: proc(s: we.Status) -> string {
	_, code := we.status_http(s)
	return code
}

stage_of :: proc(name: string) -> we.Publication {
	switch name {
	case "staging": return .Staging_Failed
	case "unsynced": return .Unsynced
	case "durable": return .Durable
	}
	fail("DECODE stage", name)
}

step :: proc(run: ^Runner, inp: json.Object) {
	op := text(inp["op"])
	index := integer(inp["ctx"])
	from := integer(inp["from"])
	job := integer(inp["job"])
	c := &run.ctxs[index]
	profile := text(inp["profile"])
	run.status, run.shown = "ok", ""
	switch op {
	case "create":
		gate := admit(run, c, index, profile, true)
		if gate != .Ok {
			run.status = status_word(gate)
			return
		}
		wanted := we.source_revision("main", "demo", transmute([]u8)string("left"))
		if integer(inp["revision"]) != 0 {wanted[0] = '!'}
		actual := we.source_revision("main", "demo", transmute([]u8)string("left"))
		if string(wanted[:]) != string(actual[:]) || c.present {
			run.status = "conflict"
			return
		}
		status, visible := we.publication_status(stage_of(text(inp["stage"])))
		if visible {c.present = true}
		run.status = status_word(status)
	case "change":
		code := integer(inp["change"])
		change: we.Change
		switch code {
		case -1:
		case 0, 1: change = {.Choose, code}
		case 2: change = {kind = .Restore}
		case: fail("DECODE change")
		}
		gate := admit(run, c, index, profile, change.kind != .Read)
		if gate != .Ok {
			run.status = status_word(gate)
			return
		}
		if !c.present {
			run.status = "not_found"
			return
		}
		expected := integer(inp["revision"])
		read := copy_revision(u64(expected), c.choice)
		actual := copy_revision(c.counter, c.choice)
		asset := asset_revision(integer(inp["asset"]))
		current := asset_revision(c.choice)
		guard := we.guard_edit(string(read[:]), string(actual[:]), string(asset[:]), string(current[:]))
		if guard != .Ok {
			run.status = status_word(guard)
			return
		}
		choice, counter, planned := we.plan_change(c.choice, c.counter, change)
		if planned != .Ok || change.kind == .Read {
			run.status = status_word(planned)
			return
		}
		status, visible := we.publication_status(stage_of(text(inp["stage"])))
		if visible {c.choice, c.counter = choice, counter}
		run.status = status_word(status)
	case "launch":
		gate := admit(run, c, index, profile, true)
		if gate != .Ok {
			run.status = status_word(gate)
			return
		}
		if !c.present {
			run.status = "not_found"
			return
		}
		read := copy_revision(u64(integer(inp["revision"])), c.choice)
		actual := copy_revision(c.counter, c.choice)
		if string(read[:]) != string(actual[:]) {
			run.status = "conflict"
			return
		}
		launch, session := token(run), token(run)
		_, status := we.reserve(&c.registry, launch, session, "demo", "demo", actual)
		run.status = status_word(status)
	case "issue":
		name := "s0" if integer(inp["step"]) == 0 else "s1"
		node := "n0" if integer(inp["step"]) == 0 else "n1"
		_, ok := we.issue(&c.registry, job, token(run), name, node)
		if !ok {run.status = "conflict"}
	case "settle":
		ticket := we.Ticket{run.ctxs[from].registry.generation, job, integer(inp["step"])}
		if !we.settle(&c.registry, ticket, flag(inp["ok"]), flag(inp["last"])) {run.status = "conflict"}
	case "cancel":
		session := c.registry.sessions[job].session
		if !we.cancel(&c.registry, run.ctxs[from].registry.generation, session) {run.status = "conflict"}
	case "status":
		gate := admit(run, c, index, profile, false)
		if gate != .Ok {
			run.status = status_word(gate)
			return
		}
		launch := run.ctxs[from].registry.sessions[job].launch
		s, found := we.find_launch(&c.registry, string(launch[:]))
		if !found {
			run.status = "not_found"
			return
		}
		run.shown = we.state_text(s.state)
	case "step":
		gate := admit(run, c, index, profile, false)
		if gate != .Ok {
			run.status = status_word(gate)
			return
		}
		session := c.registry.sessions[job].session
		s, found := we.find_session(&c.registry, string(session[:]))
		if !found {fail("DECODE step job")}
		wanted := integer(inp["step"])
		id: we.Token
		if wanted < s.count {id = s.executions[wanted].id}
		at, has := we.find_execution(s, string(id[:]))
		if !has {
			run.status = "not_found"
			return
		}
		run.shown = we.text(&s.executions[at].step)
	case "owner":
		c.owner = flag(inp["ok"])
	case:
		fail("DECODE op", op)
	}
}

Mismatch :: struct {
	field, want, got: string,
}

job_difference :: proc(s: ^we.Session, want: json.Object, job: string) -> (Mismatch, bool) {
	at :: proc(job, field: string) -> string {return fmt.tprintf("%s.%s", job, field)}
	if got := we.state_text(s.state); got != text(want["state"]) {return {at(job, "state"), text(want["state"]), got}, true}
	if s.live != flag(want["live"]) {return {at(job, "live"), fmt.tprint(flag(want["live"])), fmt.tprint(s.live)}, true}
	steps, outcomes := array(want["steps"]), array(want["outcomes"])
	if s.count != len(steps) {return {at(job, "steps"), fmt.tprint(len(steps)), fmt.tprint(s.count)}, true}
	if s.count != len(outcomes) {return {at(job, "outcomes"), fmt.tprint(len(outcomes)), fmt.tprint(s.count)}, true}
	for i in 0 ..< s.count {
		e := &s.executions[i]
		if got := we.text(&e.step); got != text(steps[i]) {
			return {fmt.tprintf("%s.step%d", job, i), text(steps[i]), got}, true
		}
		if got := we.outcome_text(e.outcome); got != text(outcomes[i]) {
			return {fmt.tprintf("%s.outcome%d", job, i), text(outcomes[i]), got}, true
		}
	}
	return {}, false
}

// The first difference in a fixed order: status, shown, then each context and
// its jobs.
first_difference :: proc(run: ^Runner, want: json.Object) -> (Mismatch, bool) {
	if run.status != text(want["status"]) {return {"status", text(want["status"]), run.status}, true}
	if run.shown != text(want["shown"]) {return {"shown", text(want["shown"]), run.shown}, true}
	ctxs := array(want["ctxs"])
	if len(ctxs) != 2 {return {"ctxs", fmt.tprint(len(ctxs)), "2"}, true}
	for i in 0 ..< 2 {
		c := &run.ctxs[i]
		expected := object(ctxs[i])
		jobs := array(expected["jobs"])
		at :: proc(i: int, field: string) -> string {return fmt.tprintf("ctx%d.%s", i, field)}
		if c.present != flag(expected["present"]) {
			return {at(i, "present"), fmt.tprint(flag(expected["present"])), fmt.tprint(c.present)}, true
		}
		if c.owner != flag(expected["owner"]) {
			return {at(i, "owner"), fmt.tprint(flag(expected["owner"])), fmt.tprint(c.owner)}, true
		}
		if c.counter != u64(integer(expected["counter"])) {
			return {at(i, "counter"), fmt.tprint(integer(expected["counter"])), fmt.tprint(c.counter)}, true
		}
		if c.choice != integer(expected["choice"]) {
			return {at(i, "choice"), fmt.tprint(integer(expected["choice"])), fmt.tprint(c.choice)}, true
		}
		if c.registry.count != len(jobs) {
			return {at(i, "jobs"), fmt.tprint(len(jobs)), fmt.tprint(c.registry.count)}, true
		}
		for k in 0 ..< len(jobs) {
			m, found := job_difference(&c.registry.sessions[k], object(jobs[k]), fmt.tprintf("ctx%d.job%d", i, k))
			if found {return m, true}
		}
	}
	return {}, false
}

// matched comes from the comparison itself; a row that was not compared has none.
compare :: proc(run: ^Runner, want: json.Object, path: string, row: int) -> (matched: bool) {
	m, differs := first_difference(run, want)
	matched = !differs
	if !matched {
		fmt.eprintfln("MISMATCH %s row %d field %s want %s got %s", path, row, m.field, m.want, m.got)
		os.exit(1)
	}
	return
}

// Two owners of two jobs each, as the model starts. Release with free.
new_runner :: proc(allocator: mem.Allocator) -> (run: ^Runner, ok: bool) {
	made, err := new(Runner, allocator)
	if err != nil || made == nil {return nil, false}
	for &c, i in made.ctxs {
		c.owner = true
		we.registry_init(&c.registry, u64(100 + i), 2)
	}
	made.status = "ok"
	return made, true
}

// complete only when every state, row zero included, was compared and matched.
// omitted is the one row the gate's control leaves uncompared, or -1.
replay :: proc(path: string, omitted: int) -> (complete: bool) {
	data, read_err := os.read_entire_file(path, context.allocator)
	if read_err != nil {fail("DECODE read", path)}
	defer delete(data)
	value, parse_err := json.parse(data, json.DEFAULT_SPECIFICATION, true)
	if parse_err != .None {fail("DECODE json", path)}
	defer json.destroy_value(value)
	states := array(object(value)["states"])
	if len(states) < 2 {fail("DECODE states", path)}
	run, made := new_runner(context.allocator)
	if !made {fail("ALLOCATE runner", path)}
	defer free(run)
	compared := 0
	for state, row in states {
		fields := object(state)
		if row > 0 {step(run, object(fields["inp"]))}
		if row != omitted && compare(run, object(fields["s"]), path, row) {compared += 1}
		free_all(context.temp_allocator)
	}
	return compared == len(states)
}

// agreed comes from the guard comparison itself.
vector :: proc(row: string) -> (agreed: bool) {
	parts := strings.split(row, ",")
	defer delete(parts)
	if len(parts) != 4 {fail("DECODE vector", row)}
	numbers: [3]u64
	for i in 0 ..< 3 {
		value, ok := strconv.parse_u64_maybe_prefixed(parts[i])
		if !ok {fail("DECODE vector number", row)}
		numbers[i] = value
	}
	agreed = we.fits(numbers[0], numbers[1], numbers[2]) == (parts[3] == "true")
	if !agreed {fail("MISMATCH vector", row)}
	return
}

// `omit-one` is the gate's control of its own counting: it leaves one comparison
// out, row 1 of the first trace or the first vector, and changes nothing else.
main :: proc() {
	args := os.args[1:]
	omit := len(args) > 0 && args[0] == "omit-one"
	if omit {args = args[1:]}
	if len(args) == 0 {fail("usage: replay [omit-one] TRACE... | [omit-one] vectors ROW...")}
	if args[0] == "vectors" {
		if len(args) < 2 {fail("no vectors")}
		checked := 0
		for row, i in args[1:] {
			if omit && i == 0 {continue}
			if vector(row) {checked += 1}
		}
		fmt.println("vectors", checked)
		return
	}
	replayed := 0
	for path, i in args {
		if replay(path, 1 if omit && i == 0 else -1) {replayed += 1}
	}
	fmt.println("replayed", replayed)
}
