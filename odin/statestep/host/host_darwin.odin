#+build darwin
// Package statestephost runs one records step against the stores below the
// granted state directory (docs/migration/noko-state-steps.md sections 5 and
// 11). Each call opens its store, makes one call and closes it again.
package statestephost

import statestep ".."
import policy "../../cachepolicy"
import routine "../../routine"
import "core:mem"
import "core:strconv"
import "core:strings"
import "core:time"

// Bytes of one parsed input, and the text budget of the rendered templates.
INPUT_LIMIT :: 1_000_000
// Failure evidence and the omitted-result line need this much room.
MIN_OUT :: 192

LOCK_WAIT :: 5 * time.Second
LOCK_PAUSE :: 20 * time.Millisecond

// nil check: the call never stops early.
Stop :: struct {
	ctx:   rawptr,
	check: proc(ctx: rawptr) -> bool,
}

// Calls body exactly once, with the live link or nil, and holds the catalog
// until body returns.
Route_Link :: struct {
	ctx:  rawptr,
	// criteria and instruction are the routine's optional texts; a definition
	// that requires them is admitted only when they are offered.
	with: proc(ctx: rawptr, authority: [16]u8, workflow: string, sequence: i64, criteria, instruction: string,
		data: rawptr, body: proc(data: rawptr, link: ^routine.Link)),
}

// Every string is borrowed until execute returns.
Request :: struct {
	op:                             statestep.Op,
	input_as:                       statestep.Input_As,
	config, input:                  string,
	dir, workflow, node, step:      string,
	request_id:                     [32]u8, // lowercase hex
	allow:                          []statestep.Allowance,
	limit:                          int,
	stop:                           Stop,
	link:                           Route_Link,
	// The cache's clock, borrowed for the call. nil in production: the system clock.
	now_ms:                         proc(data: rawptr) -> i64,
	now_data:                       rawptr, // lifetime: the caller's, for one execute
}

Outcome :: enum u8 {Done, Failed, Lost, Stopped, No_Memory}

// What one family procedure decided. text belongs to the work arena.
@(private)
End :: struct {
	o:      Outcome,
	reason: statestep.Reason,
	text:   string,
}

@(private)
done :: proc(text: string) -> End {return {o = .Done, text = text}}
@(private)
failed :: proc(reason: statestep.Reason) -> End {
	if reason == .Out_Of_Memory {return {o = .No_Memory}}
	return {o = .Failed, reason = reason}
}
@(private)
STOPPED :: End{o = .Stopped}
@(private)
NO_MEMORY :: End{o = .No_Memory}
@(private)
LOST :: End{o = .Lost}

// Everything one call works with. Strings and values live in the arena, except
// those borrowed from the request.
@(private)
Work :: struct {
	r:          Request,
	raw:        mem.Allocator, // thread safe; used by the records server thread
	a:          mem.Allocator, // the latched arena of this call
	latch:      ^policy.Latch,
	effect:     statestep.Effect,
	config:     policy.Value, // the object as authored, rendered where the family renders
	input:      policy.Value, // always an object
	input_text: string,
	scope:      string, // key-value, page state, checkpoint and cache
	memory_id:  string,
}

// Done and Failed fill out[:n]. Lost: a write may have committed. Stopped and
// No_Memory: certainly no effect. len(out) >= max(limit, MIN_OUT); a is thread
// safe.
execute :: proc(r: Request, out: []u8, a: mem.Allocator) -> (n: int, o: Outcome) {
	if len(out) < max(r.limit, MIN_OUT) {return 0, .No_Memory}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, a, a)
	defer mem.dynamic_arena_destroy(&arena)
	latch := policy.Latch{backing = mem.dynamic_arena_allocator(&arena)}
	w := Work{r = r, raw = a, a = policy.latch_allocator(&latch), latch = &latch, effect = .Write}
	end := run(&w)
	// A store result built while memory ran out may be silently short.
	if latch.failed && end.o == .Done {end = NO_MEMORY if w.effect == .Read else LOST}
	#partial switch end.o {
	case .Done:
		if end.text == "" {return 0, .No_Memory if w.effect == .Read else .Lost}
		if len(end.text) <= r.limit {return copy(out, end.text), .Done}
		// The effect of a write stands, so the step succeeds without its result.
		if w.effect != .Read {return statestep.render_omitted(out, r.op), .Done}
		return statestep.render_failure(out, r.op, .Limit), .Failed
	case .Failed:
		return statestep.render_failure(out, r.op, end.reason), .Failed
	}
	return 0, end.o
}

@(private)
run :: proc(w: ^Work) -> End {
	reason := prepare(w)
	// Nothing was stored yet, so a short parse is only lack of memory.
	if w.latch.failed {return NO_MEMORY}
	if reason != .None {return failed(reason)}
	if stopped(w) {return STOPPED}
	switch statestep.family_of(w.r.op) {
	case .Kv: return run_kv(w)
	case .Page: return run_page(w)
	case .Cache: return run_cache(w)
	case .Memory: return run_memory(w)
	case .Routine: return run_routine(w)
	}
	return failed(.Config)
}

@(private)
stopped :: proc(w: ^Work) -> bool {
	return w.r.stop.check != nil && w.r.stop.check(w.r.stop.ctx)
}

// Another try after a refusal that changed nothing. false: the wait is over and
// end says how.
@(private)
pause :: proc(w: ^Work, start: time.Tick, limit := time.Duration(LOCK_WAIT)) -> (again: bool, end: End) {
	if stopped(w) {return false, STOPPED}
	if time.tick_since(start) >= limit {return false, {}}
	time.sleep(LOCK_PAUSE)
	return true, {}
}

// The rendered config first, then the input. Nothing taken from the input is
// rendered.
@(private)
field :: proc(w: ^Work, name: string) -> (policy.Value, bool) {
	if v, found := policy.member(w.config, name); found {return v, true}
	return policy.member(w.input, name)
}

// A non-blank string field, trimmed: config first, then input.
@(private)
text_field :: proc(w: ^Work, name: string) -> (string, bool) {
	for source in ([2]policy.Value{w.config, w.input}) {
		if v, found := policy.member(source, name); found && v.kind == .String {
			if s := strings.trim_space(v.text); s != "" {return s, true}
		}
	}
	return "", false
}

@(private)
object_of :: proc(w: ^Work, members: []policy.Member) -> policy.Value {
	return {kind = .Object, members = members}
}

@(private)
render_value :: proc(w: ^Work, v: policy.Value, budget: ^int) -> (policy.Value, bool) {
	return policy.render(v, w.input, budget, 0, INPUT_LIMIT, w.a)
}

// Parse, wrap, refuse reserved names, render, then check the names used against
// the allowances. The order matters: a name is checked after rendering.
@(private)
prepare :: proc(w: ^Work) -> statestep.Reason {
	if len(w.r.input) > INPUT_LIMIT {return .Limit}
	if w.r.input_as == .Text {
		members, err := make([]policy.Member, 1, w.a)
		if err != nil {return .Out_Of_Memory}
		members[0] = {"text", {kind = .String, text = w.r.input}}
		w.input = object_of(w, members)
		w.input_text = policy.canonical(w.input, w.a)
	} else {
		// An entry step has no input yet, which is the empty object.
		w.input_text = w.r.input if w.r.input != "" else "{}"
		input, ok := policy.parse(w.input_text, w.a)
		if !ok || input.kind != .Object {return .Input}
		w.input = input
	}
	config, ok := policy.parse(w.r.config, w.a)
	if !ok || config.kind != .Object {return .Config}
	w.config = config
	for m in w.input.members {
		if statestep.reserved_member(m.key) {return .Denied}
	}
	for m in w.config.members {
		if statestep.reserved_member(m.key) {return .Denied}
	}
	budget := INPUT_LIMIT
	switch statestep.family_of(w.r.op) {
	case .Kv:
		// The record channel renders valueTemplate itself and nothing else.
	case .Page, .Cache, .Routine:
		rendered, rok := render_value(w, w.config, &budget)
		if !rok {return .Template}
		w.config = rendered
	case .Memory:
		members, err := make([]policy.Member, len(w.config.members), w.a)
		if err != nil {return .Out_Of_Memory}
		for m, i in w.config.members {
			members[i] = m
			if m.key != "memoryId" && m.key != "payloadTemplate" && m.key != "nodeId" {continue}
			value, rok := render_value(w, m.value, &budget)
			if !rok {return .Template}
			members[i].value = value
		}
		w.config = object_of(w, members)
	}
	load := false
	if w.r.op == .Page_State || w.r.op == .Checkpoint {
		action, found := policy.member(w.config, "action")
		load = found && action.kind == .String && action.text == "load"
	}
	w.effect = statestep.effect_of(w.r.op, load)
	return check_names(w)
}

@(private)
granted :: proc(w: ^Work, kind: statestep.Allow_Kind, name: string) -> bool {
	return statestep.allowed(w.r.allow, kind, name)
}

// The names the store call then uses (section 5.10).
@(private)
check_names :: proc(w: ^Work) -> statestep.Reason {
	switch statestep.family_of(w.r.op) {
	case .Kv:
		w.scope = w.r.workflow
		if v, found := field(w, "scope"); found {
			if v.kind != .String {return .Config}
			w.scope = v.text
		}
		if w.scope != w.r.workflow && !granted(w, .Kv, w.scope) {return .Denied}
	case .Page:
		w.scope = w.r.workflow
		if v, found := policy.member(w.config, "scope"); found {
			if v.kind != .String || strings.trim_space(v.text) == "" {return .Config}
			w.scope = v.text
		}
		if w.scope != w.r.workflow && !granted(w, .Kv, w.scope) {return .Denied}
	case .Cache:
		// The rule of workflowcache: a blank or non-text scope is the plan id.
		w.scope = w.r.workflow
		if v, found := field(w, "scope"); found && v.kind == .String && strings.trim_space(v.text) != "" {w.scope = v.text}
		if w.r.op == .Cache_Maintain {
			ids, found := field(w, "cacheIds")
			if !found || ids.kind != .Array {return .Config}
			for id in ids.items {
				if id.kind != .String {return .Config}
				if !granted(w, .Maintain, id.text) {return .Denied}
			}
		} else if w.scope != w.r.workflow && !granted(w, .Cache, w.scope) {
			return .Denied
		}
	case .Memory:
		w.memory_id = DEFAULT_MEMORY
		if v, found := field(w, "memoryId"); found {
			if v.kind != .String {return .Config}
			w.memory_id = v.text
		}
		if w.memory_id != DEFAULT_MEMORY && !granted(w, .Memory, w.memory_id) {return .Denied}
	case .Routine:
	}
	return .None
}

// The allowance names of one kind, borrowed from the request.
@(private)
allow_names :: proc(w: ^Work, kind: statestep.Allow_Kind) -> ([]string, bool) {
	names, err := make([]string, len(w.r.allow), w.a)
	if err != nil {return nil, false}
	n := 0
	for entry in w.r.allow {
		if entry.kind != kind {continue}
		names[n] = entry.name
		n += 1
	}
	return names[:n], true
}

@(private)
put :: proc(b: ^strings.Builder, parts: ..string) {
	for part in parts {strings.write_string(b, part)}
}

@(private)
put_quoted :: proc(b: ^strings.Builder, s: string) {
	policy.write_string(b, s)
}

@(private)
int_text :: proc(buf: []u8, v: i64) -> string {
	return strconv.write_int(buf, v, 10)
}
