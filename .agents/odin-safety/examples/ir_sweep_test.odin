#+test
package odin_safety_examples

// Every allocation request of loading, evaluating and extracting is refused in turn, once and then
// from that request on. A run with a fired refusal must be rejected or return nothing; the run that
// follows the last request must equal an independent control. SAFE-35 to SAFE-38.

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"
import ir "../../../ir"

@(private = "file")
Sweep :: struct {
	nth:        int, // the request to refuse, counted from one
	persistent: bool,
	seen:       int,
	fired:      int,
	at:         runtime.Source_Code_Location, // the last refused request
}

@(private = "file")
@(thread_local)
sweep: Sweep

// Core's parser dereferences a refused node itself: its requests are not Emaki's to guard.
@(private = "file")
sweep_denies :: proc(size: int, loc: runtime.Source_Code_Location) -> bool {
	if strings.contains(loc.file_path, "/core/odin/") {
		return false
	}
	sweep.seen += 1
	if sweep.seen == sweep.nth || (sweep.persistent && sweep.seen > sweep.nth) {
		sweep.fired += 1
		sweep.at = loc
		return true
	}
	return false
}

@(private = "file")
Refusing :: struct {
	inner: mem.Allocator,
}

@(private = "file")
refusing_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int,
	loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	r := (^Refusing)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if sweep_denies(size, loc) {
			return nil, .Out_Of_Memory
		}
	}
	return r.inner.procedure(r.inner.data, mode, size, alignment, old_memory, old_size, loc)
}

@(private = "file")
CORE_SRC :: `package t
Color :: enum u8 { Red, Green, Blue }
Pair :: struct { a: u32, b: u32 }
State :: struct { p: Pair, c: Color, n: u32 }
LIMIT :: 10
helper :: proc(a: u32, b: u32) -> u32 {
	return min(a, b) + LIMIT
}
step :: proc(s: ^State, x: u32) -> u32 {
	v: Pair
	v = Pair{b = x, a = helper(x, s.p.b)}
	s.p = v
	switch s.c {
	case .Red:
		s.c = .Green
	case .Green, .Blue:
		s.c = .Red
	}
	if x > LIMIT {
		s.n += 1
	}
	return s.p.a
}
`

@(private = "file")
ADV_SRC :: `package t
import "raven:spec"
Buf :: struct($T: typeid, $N: u32) { data: [N]T, len: u32 }
State :: struct { q: Buf(u32, 3), total: u32 }
at :: proc(xs: []u32, i: u32) -> u32 {
	return xs[i % 2]
}
bump :: proc(x: ^u32) {
	x^ += 1
}
pick :: proc(a: $T, b: T) -> T {
	return max(a, b)
}
down :: proc(n: u32) -> u32 {
	spec.decreases(n)
	spec.bound(8)
	if n == 0 {
		return 0
	}
	return down(n - 1)
}
step :: proc(s: ^State, i: u32) -> u32 {
	a: [3]u32
	a = {pick(i, u32(2)), 2, 3}
	bump(&a[i % 3])
	p := &s.total
	p^ += at(a[:], i)
	s.q.data[i % 3], s.total = s.total, a[0]
	k: u32 = 0
	for k < 3 {
		spec.invariant(k <= 3)
		spec.decreases(3 - k)
		spec.bound(4)
		s.total += a[k]
		k += 1
	}
	return down(i % 4)
}
`

@(private = "file")
BAD_SRC :: "package t\nf :: proc(a: u32) -> u32 {\n\tb: string\n\treturn g(a)\n}\n"

@(private = "file")
Source_Case :: struct {
	name:     string,
	files:    []ir.Source_File,
	fragment: ir.Fragment,
}

@(private = "file")
sources := []Source_Case {
	{"core", {{"a.odin", CORE_SRC}}, .Core},
	{"multi", {{"a.odin", CORE_SRC}, {"b.odin", "package t\nother :: proc(a: u32) -> u32 {\n\treturn helper(a, a)\n}\n"}}, .Core},
	{"advanced", {{"a.odin", ADV_SRC}}, .Advanced},
}

// A comparison copy that was not made is a failure of the fixture, never an empty expectation.
@(private = "file")
fixture_clone :: proc(text: string, allocator: mem.Allocator) -> (string, bool) {
	cloned, err := strings.clone(text, allocator)
	return cloned, err == nil && len(cloned) == len(text)
}

@(private = "file")
dump :: proc(m: ^ir.Module) -> string {
	return ir.module_to_json(m, context.temp_allocator)
}

@(private = "file")
load_sweep :: proc(t: ^testing.T, sc: Source_Case, persistent: bool) {
	control := ir.load_files(sc.files, {fragment = sc.fragment}, context.allocator)
	defer ir.destroy_module(control)
	if !testing.expectf(t, ir.module_ok(control), "%s: %v", sc.name, control.diags[:]) {
		return
	}
	want := dump(control)
	for nth := 1; ; nth += 1 {
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, runtime.heap_allocator())
		sweep = {nth = nth, persistent = persistent}
		ir.test_deny_alloc = sweep_denies
		m := ir.load_files(sc.files, {fragment = sc.fragment}, mem.tracking_allocator(&track))
		ir.test_deny_alloc = nil
		fired := sweep.fired
		ok := ir.module_ok(m)
		done := fired == 0
		if done {
			testing.expectf(t, ok && dump(m) == want, "%s: the retry differs from the control", sc.name)
		} else if ok {
			testing.expectf(t, false, "%s: request %d refused (persistent %v) and the module was accepted", sc.name, nth, persistent)
			done = true
		}
		for d in m.diags {
			_ = len(d.message) // readable
		}
		ir.destroy_module(m)
		testing.expectf(t, len(track.allocation_map) == 0, "%s: request %d leaked %d blocks", sc.name, nth, len(track.allocation_map))
		mem.tracking_allocator_destroy(&track)
		if done {
			break
		}
	}
}

@(test)
ir_every_refused_load_request_rejects_the_module :: proc(t: ^testing.T) {
	for sc in sources {
		load_sweep(t, sc, false)
		load_sweep(t, sc, true)
	}
}

// A rejected input stays rejected, readable and destroyable under every refusal.
@(private = "file")
Bad_Case :: struct {
	src:      string,
	fragment: ir.Fragment,
	code:     ir.Diag_Code,
}

@(private = "file")
bad_cases := []Bad_Case {
	{BAD_SRC, .Core, .E_STRING},
	{"package t\nf :: proc(a: u32) -> u32 {\n\treturn g(a)\n}\ng :: proc(a: u32) -> u32 {\n\treturn f(a)\n}\n", .Core, .E_RECURSION},
	{"package t\nimport \"raven:spec\"\nf :: proc(a: u32) -> u32 {\n\treturn f(a)\n}\n", .Advanced, .E_RECURSION_NO_MEASURE},
	{"package t\ng :: proc(a: ^u32, b: ^u32) {\n\ta^ += b^\n}\nf :: proc(x: u32) -> u32 {\n\ty := x\n\tg(&y, &y)\n\treturn y\n}\n", .Advanced, .E_ALIAS_OVERLAP},
}

@(test)
ir_every_refused_request_of_an_invalid_input_stays_rejected :: proc(t: ^testing.T) {
	for bad, k in bad_cases {
		control := ir.load_source("t.odin", bad.src, {fragment = bad.fragment})
		defer ir.destroy_module(control)
		found := false
		for d in control.diags {
			found |= d.code == bad.code
		}
		testing.expectf(t, found, "case %d: %v", k, control.diags[:])
		for persistent in ([2]bool{false, true}) {
			for nth := 1; ; nth += 1 {
				sweep = {nth = nth, persistent = persistent}
				ir.test_deny_alloc = sweep_denies
				m := ir.load_source("t.odin", bad.src, {fragment = bad.fragment})
				ir.test_deny_alloc = nil
				fired := sweep.fired
				testing.expectf(t, !ir.module_ok(m), "case %d: request %d accepted an invalid input", k, nth)
				ir.destroy_module(m)
				if fired == 0 {
					break
				}
			}
		}
	}
}

// Discovery: a refused listing, name, path or read is a rejected module, never a smaller package.
@(test)
ir_every_refused_discovery_request_rejects_the_package :: proc(t: ^testing.T) {
	dir, err := os.make_directory_temp("", "ir-sweep-*", context.temp_allocator)
	if !testing.expect(t, err == nil) {
		return
	}
	defer os.remove_all(dir)
	for name, i in ([2]string{"a.odin", "b.odin"}) {
		path, _ := os.join_path({dir, name}, context.temp_allocator)
		testing.expect(t, os.write_entire_file(path, sources[1].files[i].src) == nil)
	}
	control := ir.load_path(dir)
	defer ir.destroy_module(control)
	if !testing.expectf(t, ir.module_ok(control) && len(control.files) == 2, "%v", control.diags[:]) {
		return
	}
	want, kept := fixture_clone(dump(control), context.temp_allocator)
	if !testing.expect(t, kept, "fixture: no control copy") {
		return
	}
	for persistent in ([2]bool{false, true}) {
		for nth := 1; ; nth += 1 {
			sweep = {nth = nth, persistent = persistent}
			ir.test_deny_alloc = sweep_denies
			m := ir.load_path(dir)
			ir.test_deny_alloc = nil
			fired := sweep.fired
			ok := ir.module_ok(m)
			done := fired == 0
			if done {
				testing.expect(t, ok && dump(m) == want)
			} else if ok && dump(m) != want {
				testing.expectf(t, false, "request %d refused (persistent %v) and another package was accepted", nth, persistent)
				done = true
			}
			ir.destroy_module(m)
			if done {
				break
			}
		}
	}
}

// ---------------------------------------------------------------- extraction

@(private = "file")
Family :: enum {
	Json,
	Lean,
	Quint,
	Lean_Vectors,
	Quint_Vectors,
	Native_Vectors,
	Obligations,
	Gate,
}

@(private = "file")
check_control :: proc(text: string, loc := #caller_location) -> string {
	testing.expect(nil_t, text != "", "the control arena refused a comparison string", loc = loc)
	return text
}

// The text of one family, allocated wherever `allocator` says, and whether it was produced.
@(private = "file")
produce :: proc(m: ^ir.Module, family: Family, allocator, control: mem.Allocator) -> (text: string, ok: bool) {
	switch family {
	case .Json:
		text = ir.module_to_json(m, allocator)
		return text, text != ""
	case .Lean:
		faulty: map[string]bool
		out, _, extracted := ir.extract_lean(m, {module_name = "T"}, allocator, &faulty)
		if !extracted {
			testing.expect(nil_t, out == "" && len(faulty) == 0, "a refused Lean extraction published something")
			return "", false
		}
		names := 0
		for p in m.procs {
			names += int(p.name in faulty)
		}
		return check_control(fmt.aprintf("%s|%d", out, names, allocator = control)), true
	case .Quint:
		out, _, extracted := ir.extract_quint(m, {module_name = "t"}, allocator)
		if !extracted {
			testing.expect(nil_t, out == "", "a refused Quint extraction published text")
		}
		return out, extracted
	case .Lean_Vectors:
		return ir.lean_vectors(m, "T", "T.Extract", 7, 6, allocator)
	case .Quint_Vectors:
		return ir.quint_vectors(m, "t", 7, 6, allocator)
	case .Native_Vectors:
		native := ir.vec_native_make("x/t", allocator)
		_, made := ir.quint_vectors(m, "t", 7, 6, allocator, vec_native = native)
		if !made {
			testing.expect(nil_t, native.k == 0 && len(native.driver.buf) == 0 && len(native.expected.buf) == 0 &&
				len(native.in_domain) == 0 && len(native.traps) == 0, "a refused generation left native vectors")
			return "", false
		}
		driver, expected := ir.vec_native_texts(native, allocator)
		if driver == "" || expected == "" {
			return "", false
		}
		return check_control(fmt.aprintf("%s%s", driver, expected, allocator = control)), true
	case .Obligations:
		obligations, err := ir.collect_obligations(m, allocator)
		if err != nil {
			testing.expect(nil_t, len(obligations) == 0, "a refused list is partial")
			return "", false
		}
		return check_control(fmt.aprintf("%v", obligations, allocator = control)), true
	case .Gate:
		diags := ir.backend_gate(m, "Go", allocator)
		for d in diags {
			if d.code == .E_INTERNAL {
				return "", false
			}
		}
		return check_control(fmt.aprintf("%v", diags, allocator = control)), true
	}
	return "", false
}

@(private = "file")
@(thread_local)
nil_t: ^testing.T

@(private = "file")
extract_sweep :: proc(t: ^testing.T, m: ^ir.Module, sc: Source_Case, family: Family, persistent: bool) {
	controls: mem.Dynamic_Arena
	mem.dynamic_arena_init(&controls, runtime.heap_allocator(), runtime.heap_allocator())
	defer mem.dynamic_arena_destroy(&controls)
	control := mem.dynamic_arena_allocator(&controls)
	want: string
	{
		arena: mem.Dynamic_Arena
		mem.dynamic_arena_init(&arena, runtime.heap_allocator(), runtime.heap_allocator())
		defer mem.dynamic_arena_destroy(&arena)
		context.allocator = mem.dynamic_arena_allocator(&arena)
		text, ok := produce(m, family, context.allocator, control)
		if !ok {
			// only the native sink is limited to the advanced fragment: no other family skips silently
			testing.expectf(t, family == .Native_Vectors && sc.fragment == .Core, "%s %v: no control", sc.name, family)
			return
		}
		cloned, err := strings.clone(text, control)
		testing.expect(t, err == nil)
		want = cloned
	}
	for nth := 1; ; nth += 1 {
		arena, temp: mem.Dynamic_Arena
		mem.dynamic_arena_init(&arena, runtime.heap_allocator(), runtime.heap_allocator())
		mem.dynamic_arena_init(&temp, runtime.heap_allocator(), runtime.heap_allocator())
		defer mem.dynamic_arena_destroy(&arena)
		defer mem.dynamic_arena_destroy(&temp)
		caller := Refusing{mem.dynamic_arena_allocator(&arena)}
		scratch := Refusing{mem.dynamic_arena_allocator(&temp)}
		sweep = {nth = nth, persistent = persistent}
		text: string
		ok: bool
		{
			context.allocator = {refusing_proc, &caller}
			context.temp_allocator = {refusing_proc, &scratch}
			ir.test_deny_alloc = sweep_denies
			text, ok = produce(m, family, context.allocator, control)
			ir.test_deny_alloc = nil
		}
		if sweep.fired == 0 {
			testing.expectf(t, ok && text == want, "%s %v: the retry differs from the control", sc.name, family)
			return
		}
		// core:mem allocates for its own lists while an arena is destroyed, after the text exists:
		// such a refusal may leave the result only if it is the complete one.
		if ok && text == want && strings.contains(sweep.at.file_path, "/core/mem/") {
			continue
		}
		if ok {
			testing.expectf(t, false, "%s %v: request %d refused (persistent %v) at %v, %d bytes published", sc.name, family, nth,
				persistent, sweep.at, len(text))
			return
		}
		testing.expect(t, text == "")
	}
}

@(private = "file")
family_sweep :: proc(t: ^testing.T, family: Family) {
	nil_t = t
	for sc in sources {
		m := ir.load_files(sc.files, {fragment = sc.fragment}, context.allocator)
		defer ir.destroy_module(m)
		if !testing.expect(t, ir.module_ok(m)) {
			continue
		}
		before, kept := fixture_clone(dump(m), context.temp_allocator)
		if !testing.expect(t, kept, "fixture: no copy of the module") {
			continue
		}
		extract_sweep(t, m, sc, family, false)
		extract_sweep(t, m, sc, family, true)
		testing.expectf(t, dump(m) == before && ir.module_ok(m), "%s %v: extraction changed the module", sc.name, family)
	}
}

@(test)
ir_refused_json_is_not_published :: proc(t: ^testing.T) {family_sweep(t, .Json)}
@(test)
ir_refused_lean_is_not_published :: proc(t: ^testing.T) {family_sweep(t, .Lean)}
@(test)
ir_refused_quint_is_not_published :: proc(t: ^testing.T) {family_sweep(t, .Quint)}
@(test)
ir_refused_lean_vectors_are_not_published :: proc(t: ^testing.T) {family_sweep(t, .Lean_Vectors)}
@(test)
ir_refused_quint_vectors_are_not_published :: proc(t: ^testing.T) {family_sweep(t, .Quint_Vectors)}
@(test)
ir_refused_native_vectors_are_not_published :: proc(t: ^testing.T) {family_sweep(t, .Native_Vectors)}
@(test)
ir_refused_obligations_are_not_partial :: proc(t: ^testing.T) {family_sweep(t, .Obligations)}
@(test)
ir_refused_gate_is_not_a_pass :: proc(t: ^testing.T) {family_sweep(t, .Gate)}

// ---------------------------------------------------------------- evaluation

@(private = "file")
EVAL_SRC :: `package t
Inner :: struct { a: u32, b: [3]u32 }
State :: struct { x: Inner, ys: [3]Inner, n: u32 }
twice :: proc(i: Inner) -> Inner {
	r := i
	r.a *= 2
	return r
}
poke :: proc(xs: []u32, i: Inner) {
	xs[0] += i.a
}
step :: proc(s: ^State, i: Inner) -> Inner {
	z: Inner
	z.a = 1
	z = Inner{a = i.a, b = {1, 2, 3}}
	s.x = twice(z)
	s.ys[1] = s.x
	poke(s.ys[2].b[:], s.x)
	for k in u32(0) ..< 2 {
		s.n += s.x.b[k]
	}
	return s.ys[1]
}
`

// call_proc_borrows and call_proc_with, over nested state and argument copies.
@(test)
ir_refused_evaluation_changes_nothing :: proc(t: ^testing.T) {
	m := ir.load_source("t.odin", EVAL_SRC, {fragment = .Advanced})
	defer ir.destroy_module(m)
	if !testing.expectf(t, ir.module_ok(m), "%v", m.diags[:]) {
		return
	}
	inner := ir.Type{kind = .Struct, name = "Inner"}
	state_type := ir.Type{kind = .Struct, name = "State"}
	for borrows in ([2]bool{false, true}) {
		for persistent in ([2]bool{false, true}) {
			for nth := 1; ; nth += 1 {
				arena: mem.Dynamic_Arena
				mem.dynamic_arena_init(&arena, runtime.heap_allocator(), runtime.heap_allocator())
				defer mem.dynamic_arena_destroy(&arena)
				context.allocator = mem.dynamic_arena_allocator(&arena)
				state := ir.zero_value_of(m, state_type)
				arg := ir.zero_value_of(m, inner)
				arg.fields[0].i = 21
				before := ir.clone_value(state, context.allocator)
				refusing := Refusing{context.allocator}
				sweep = {nth = nth, persistent = persistent}
				ret: ir.Value
				fault: ir.Fault
				called: bool
				outs: []ir.Value
				if borrows {
					ret, outs, fault, called = ir.call_proc_borrows(m, "step", &state, {arg}, {}, {refusing_proc, &refusing})
				} else {
					ret, fault, called = ir.call_proc_with(m, "step", &state, {arg}, {}, {refusing_proc, &refusing})
				}
				if sweep.fired == 0 {
					testing.expect(t, called && fault.kind == .None && ret.fields[0].i == 42)
					testing.expect(t, state.fields[2].i == 3 && state.fields[1].elems[2].fields[1].elems[0].i == 42)
					break
				}
				if !testing.expectf(t, !called, "request %d refused and the call succeeded (fault %v)", nth, fault.kind) {
					break
				}
				testing.expect(t, ir.values_equal(state, before), "a refused call changed the state")
				testing.expect(t, ret.kind == .Invalid && len(outs) == 0, "a refused call returned output")
			}
		}
	}
}

// The public constructors return nothing, leak nothing and keep slice views.
@(test)
ir_refused_value_constructors_leak_nothing :: proc(t: ^testing.T) {
	m := ir.load_source("t.odin", EVAL_SRC, {fragment = .Advanced})
	defer ir.destroy_module(m)
	backing := [2]ir.Value{ir.value_int(4), ir.value_int(5)}
	source := ir.zero_value_of(m, {kind = .Struct, name = "State"}, context.temp_allocator)
	parts := [2]ir.Value{source, ir.value_slice(backing[:])}
	for which in 0 ..< 4 {
		for nth := 1; ; nth += 1 {
			track: mem.Tracking_Allocator
			mem.tracking_allocator_init(&track, runtime.heap_allocator())
			defer mem.tracking_allocator_destroy(&track)
			arena: mem.Dynamic_Arena
			mem.dynamic_arena_init(&arena, runtime.heap_allocator(), runtime.heap_allocator())
			defer mem.dynamic_arena_destroy(&arena)
			refusing := Refusing{mem.tracking_allocator(&track)}
			allocator := mem.Allocator{refusing_proc, &refusing}
			sweep = {nth = nth}
			v: ir.Value
			switch which {
			case 0: v = ir.zero_value_of(m, {kind = .Struct, name = "State"}, allocator)
			case 1: v = ir.clone_value(source, allocator)
			case 2: v = ir.value_array(parts[:], allocator)
			case 3: v = ir.value_struct(parts[:], allocator)
			}
			if sweep.fired == 0 {
				testing.expect(t, v.kind != .Invalid)
				if which >= 2 {
					out := v.elems if which == 2 else v.fields
					testing.expect(t, raw_data(out[1].elems) == raw_data(backing[:]), "a slice view was copied")
				}
				// release through the tracking allocator
				free_value(v, mem.tracking_allocator(&track), which == 3)
				testing.expectf(t, len(track.allocation_map) == 0, "constructor %d: the control leaks", which)
				break
			}
			testing.expectf(t, v.kind == .Invalid, "constructor %d returned a value after refusal %d", which, nth)
			testing.expectf(t, len(track.allocation_map) == 0, "constructor %d leaked after refusal %d", which, nth)
		}
	}
}

@(private = "file")
free_value :: proc(v: ir.Value, allocator: mem.Allocator, shallow: bool) {
	if !shallow {
		#partial switch v.kind {
		case .Struct:
			for f in v.fields {
				free_value(f, allocator, false)
			}
		case .Array:
			for e in v.elems {
				free_value(e, allocator, false)
			}
		}
	}
	if v.kind == .Struct {
		delete(v.fields, allocator)
	} else if v.kind == .Array {
		delete(v.elems, allocator)
	}
}

// ---------------------------------------------------------------- analysis and rejections

@(private = "file")
Named_Deny :: struct {
	procedure: string,
	first:     int, // the first matching request to refuse, counted from one
	cap:       int, // refusals before the double gives up, so that a retry loop ends
	seen:      int,
	fired:     int,
}

@(private = "file")
@(thread_local)
named: Named_Deny

@(private = "file")
named_denies :: proc(size: int, loc: runtime.Source_Code_Location) -> bool {
	// the write set grows in note_written, or in the helper it shares with the callee roots
	if loc.procedure != named.procedure && loc.procedure != "mark_written" {
		return false
	}
	named.seen += 1
	if named.seen >= named.first && named.fired < named.cap {
		named.fired += 1
		return true
	}
	return false
}

// Four locals written through scoped pointers: the write set grows twice.
@(private = "file")
WRITES_SRC :: `package t
f :: proc(x: u32) -> u32 {
	y0 := x
	p0 := &y0
	p0^ += 1
	y1 := x
	p1 := &y1
	p1^ += 1
	y2 := x
	p2 := &y2
	p2^ += 1
	y3 := x
	p3 := &y3
	p3^ += 1
	return x
}
`

@(test)
ir_refused_write_set_stops_the_analysis :: proc(t: ^testing.T) {
	control := ir.load_source("t.odin", WRITES_SRC, {fragment = .Advanced})
	defer ir.destroy_module(control)
	if !testing.expectf(t, ir.module_ok(control), "%v", control.diags[:]) {
		return
	}
	named = {procedure = "note_written", first = 2, cap = 64}
	ir.test_deny_alloc = named_denies
	m := ir.load_source("t.odin", WRITES_SRC, {fragment = .Advanced})
	ir.test_deny_alloc = nil
	testing.expectf(t, named.fired == 1, "the analysis asked again after a refusal: %d refusals", named.fired)
	testing.expect(t, !ir.module_ok(m))
	ir.destroy_module(m)
	retry := ir.load_source("t.odin", WRITES_SRC, {fragment = .Advanced})
	defer ir.destroy_module(retry)
	testing.expect(t, ir.module_ok(retry) && dump(retry) == dump(control))
}

@(private = "file")
Rejecting :: enum {
	Validate,
	Quint_Gate,
	Lean_Gate,
	Backend_Quint,
	Backend_Lean,
}

@(private = "file")
rejections :: proc(m: ^ir.Module, which: Rejecting) -> int {
	switch which {
	case .Validate:      return len(ir.validate_module(m))
	case .Quint_Gate:    return len(ir.quint_gate(m))
	case .Lean_Gate:     return len(ir.lean_gate(m))
	case .Backend_Quint: return len(ir.backend_gate(m, "Quint"))
	case .Backend_Lean:  return len(ir.backend_gate(m, "Lean"))
	}
	return 0
}

// The only rejection reason survives every refused request, even for a caller that tests the length.
@(test)
ir_refused_rejections_are_not_empty :: proc(t: ^testing.T) {
	no_return, recursive: ir.Module
	defer delete(no_return.procs)
	defer delete(recursive.procs)
	append(&no_return.procs, ir.Proc_Decl{name = "bad", has_result = true, result = ir.type_bool()})
	append(&recursive.procs, ir.Proc_Decl{name = "loop", valid = true, is_recursive = true})
	clean := ir.load_source("t.odin", CORE_SRC)
	defer ir.destroy_module(clean)
	if !testing.expect(t, ir.module_ok(clean)) {
		return
	}
	controls: mem.Dynamic_Arena
	mem.dynamic_arena_init(&controls, runtime.heap_allocator(), runtime.heap_allocator())
	defer mem.dynamic_arena_destroy(&controls)
	context.allocator = mem.dynamic_arena_allocator(&controls)
	for which in Rejecting {
		m := &no_return if which == .Validate else &recursive
		testing.expectf(t, rejections(clean, which) == 0, "%v: a clean module before", which)
		testing.expectf(t, rejections(m, which) > 0, "%v: no control", which)
		for persistent in ([2]bool{false, true}) {
			for nth := 1; ; nth += 1 {
				arena: mem.Dynamic_Arena
				mem.dynamic_arena_init(&arena, runtime.heap_allocator(), runtime.heap_allocator())
				defer mem.dynamic_arena_destroy(&arena)
				refusing := Refusing{mem.dynamic_arena_allocator(&arena)}
				sweep = {nth = nth, persistent = persistent}
				count: int
				{
					context.allocator = {refusing_proc, &refusing}
					context.temp_allocator = {refusing_proc, &refusing}
					count = rejections(m, which)
				}
				testing.expectf(t, count > 0, "%v: request %d refused (persistent %v) and the module passed", which, nth, persistent)
				if sweep.fired == 0 {
					break
				}
			}
		}
		testing.expectf(t, rejections(clean, which) == 0, "%v: a clean module after", which)
	}
}

// ---------------------------------------------------------------- discovery of two independent files

@(private = "file")
Discovery_Watch :: struct {
	loading:     bool, // a request of load_files was seen: discovery is over
	discovery:   bool, // the refused request came before that
	lower_asked: int,
}

@(private = "file")
@(thread_local)
watch: Discovery_Watch

@(private = "file")
watched_denies :: proc(size: int, loc: runtime.Source_Code_Location) -> bool {
	if loc.procedure == "load_files" {
		watch.loading = true
	}
	if loc.procedure == "lower_proc_body" {
		watch.lower_asked += 1
	}
	denied := sweep_denies(size, loc)
	if denied && !watch.loading {
		watch.discovery = true
	}
	return denied
}

@(private = "file")
write_fixture :: proc(t: ^testing.T, dir, name, src: string) {
	path, _ := os.join_path({dir, name}, context.temp_allocator)
	testing.expect(t, os.write_entire_file(path, src) == nil)
}

@(private = "file")
FIRST_FILE :: "package t\nfirst :: proc(x: u32) -> u32 {\n\treturn x + 1\n}\n"
@(private = "file")
SECOND_FILE :: "package t\nsecond :: proc(x: u32) -> u32 {\n\treturn x + 2\n}\n"

@(test)
ir_refused_discovery_parses_nothing :: proc(t: ^testing.T) {
	dir, err := os.make_directory_temp("", "ir-discover-*", context.temp_allocator)
	if !testing.expect(t, err == nil) {
		return
	}
	defer os.remove_all(dir)
	write_fixture(t, dir, "a.odin", FIRST_FILE)
	write_fixture(t, dir, "b.odin", SECOND_FILE)
	control := ir.load_path(dir)
	defer ir.destroy_module(control)
	if !testing.expectf(t, ir.module_ok(control) && len(control.files) == 2 && len(control.procs) == 2, "%v", control.diags[:]) {
		return
	}
	want, kept := fixture_clone(dump(control), context.temp_allocator)
	if !testing.expect(t, kept, "fixture: no control copy") {
		return
	}
	for persistent in ([2]bool{false, true}) {
		refused_in_discovery := 0
		for nth := 1; ; nth += 1 {
			sweep = {nth = nth, persistent = persistent}
			watch = {}
			ir.test_deny_alloc = watched_denies
			m := ir.load_path(dir)
			ir.test_deny_alloc = nil
			fired := sweep.fired
			if watch.discovery {
				refused_in_discovery += 1
				testing.expectf(t, !ir.module_ok(m) && len(m.files) == 0 && len(m.procs) == 0 && watch.lower_asked == 0,
					"discovery request %d (persistent %v): %d files, %d procedures, %d lowering requests", nth, persistent,
					len(m.files), len(m.procs), watch.lower_asked)
			}
			if fired == 0 {
				testing.expect(t, ir.module_ok(m) && dump(m) == want && m.files[0].name == "a.odin" && m.files[1].name == "b.odin")
			}
			ir.destroy_module(m)
			if fired == 0 {
				break
			}
		}
		testing.expectf(t, refused_in_discovery > 0, "no discovery request was refused (persistent %v)", persistent)
	}
}

// The second file cannot be read: the first one is not parsed on its own.
@(test)
ir_unreadable_file_parses_nothing :: proc(t: ^testing.T) {
	dir, err := os.make_directory_temp("", "ir-unreadable-*", context.temp_allocator)
	if !testing.expect(t, err == nil) {
		return
	}
	defer os.remove_all(dir)
	write_fixture(t, dir, "a.odin", FIRST_FILE)
	second, _ := os.join_path({dir, "b.odin"}, context.temp_allocator)
	testing.expect(t, os.make_directory(second) == nil) // a directory: reading it fails
	watch = {}
	sweep = {}
	ir.test_deny_alloc = watched_denies
	m := ir.load_path(dir)
	ir.test_deny_alloc = nil
	defer ir.destroy_module(m)
	testing.expectf(t, !ir.module_ok(m) && len(m.files) == 0 && len(m.procs) == 0 && watch.lower_asked == 0,
		"%d files, %d procedures, %d lowering requests", len(m.files), len(m.procs), watch.lower_asked)
	testing.expect(t, len(m.diags) == 1 && m.diags[0].code == .E_IO)
}

// ---------------------------------------------------------------- published buffers

// Checks that every release states the size that was allocated. The table and its requests are the
// fixture's own: a record that could not be kept latches `broken`, outside the table.
@(private = "file")
Sizes :: struct {
	live:       map[rawptr]int,
	blocks:     int, // live blocks, counted without the table
	mismatched: int, // releases of an unknown block or with another size
	broken:     bool, // a record was lost, so the table proves nothing
}

// lifetime: `table` must outlive s, which deletes its map with it.
@(private = "file")
sizes_init :: proc(s: ^Sizes, table: mem.Allocator) -> bool {
	live, err := make(map[rawptr]int, 1, table)
	s^ = {live = live}
	return err == nil
}

@(private = "file")
sizes_record :: proc(s: ^Sizes, block: rawptr, size: int) {
	if block == nil {
		return
	}
	s.blocks += 1
	s.live[block] = size
	if got, ok := s.live[block]; !ok || got != size {
		s.broken = true
	}
}

@(private = "file")
sizes_forget :: proc(s: ^Sizes, block: rawptr) {
	if block != nil {
		s.blocks -= 1
		delete_key(&s.live, block)
	}
}

@(private = "file")
sizes_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int,
	loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	s := (^Sizes)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if sweep_denies(size, loc) {
			return nil, .Out_Of_Memory
		}
	}
	#partial switch mode {
	case .Free, .Resize, .Resize_Non_Zeroed:
		if old_memory != nil {
			if got, ok := s.live[old_memory]; !ok || got != old_size {
				s.mismatched += 1
			}
		}
	}
	out, err := runtime.heap_allocator_proc(nil, mode, size, alignment, old_memory, old_size, loc)
	if err == nil {
		#partial switch mode {
		case .Free:
			sizes_forget(s, old_memory)
		case .Alloc, .Alloc_Non_Zeroed:
			sizes_record(s, raw_data(out), size)
		case .Resize, .Resize_Non_Zeroed:
			sizes_forget(s, old_memory)
			sizes_record(s, raw_data(out), size)
		}
	}
	return out, err
}

// Refuses one request of the fixture's own bookkeeping: table, growth or comparison copy.
@(private = "file")
Denied_Table :: struct {
	nth, seen, fired: int,
}

@(private = "file")
denied_table_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int,
	loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	d := (^Denied_Table)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		d.seen += 1
		if d.seen == d.nth {
			d.fired += 1
			return nil, .Out_Of_Memory
		}
	}
	return runtime.heap_allocator_proc(nil, mode, size, alignment, old_memory, old_size, loc)
}

@(private = "file")
UPDATE_SRC :: `package t
update :: proc(xs: []u32) -> [2]u32 {
	xs[0] = 7
	return [2]u32{1, 2}
}
`

// False when the fixture's own bookkeeping failed; product failures are reported on t.
@(private = "file")
publication_sweep :: proc(t: ^testing.T, m: ^ir.Module, native: ^ir.Vec_Native, persistent: bool,
	table: mem.Allocator) -> bool {
	want_a, want_b: string
	defer delete(want_a, table)
	defer delete(want_b, table)
	for nth := 0; ; nth += 1 { // zero is the control
		sizes: Sizes
		if !sizes_init(&sizes, table) {
			return false
		}
		defer delete(sizes.live)
		allocator := mem.Allocator{sizes_proc, &sizes}
		sweep = {nth = nth, persistent = persistent} if nth > 0 else {nth = max(int)}
		a, b: string
		if native != nil {
			a, b = ir.vec_native_texts(native, allocator)
		} else {
			a = ir.module_to_json(m, allocator)
		}
		fired := sweep.fired
		kept := true
		if nth == 0 {
			testing.expect(t, a != "" && (native == nil || b != ""))
			kept_a, kept_b: bool
			want_a, kept_a = fixture_clone(a, table)
			want_b, kept_b = fixture_clone(b, table)
			kept = kept_a && kept_b
		} else if fired == 0 {
			testing.expect(t, a == want_a && b == want_b, "the retry differs")
		} else {
			testing.expectf(t, a == "" && b == "", "request %d refused and text was published", nth)
		}
		sweep = {}
		delete(a, allocator)
		delete(b, allocator)
		testing.expectf(t, sizes.blocks == 0, "native %v request %d: %d blocks left", native != nil, nth, sizes.blocks)
		if sizes.broken || !kept {
			return false
		}
		testing.expectf(t, sizes.mismatched == 0 && len(sizes.live) == 0,
			"native %v request %d (persistent %v): %d releases with a wrong size, %d records left", native != nil, nth, persistent,
			sizes.mismatched, len(sizes.live))
		if nth > 0 && fired == 0 {
			break
		}
	}
	return true
}

@(test)
ir_published_text_is_released_with_its_own_size :: proc(t: ^testing.T) {
	m := ir.load_source("src.odin", UPDATE_SRC, {fragment = .Advanced})
	defer ir.destroy_module(m)
	if !testing.expectf(t, ir.module_ok(m), "%v", m.diags[:]) {
		return
	}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, runtime.heap_allocator(), runtime.heap_allocator())
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	native := ir.vec_native_make("x/t", a)
	{
		context.allocator = a
		_, made := ir.quint_vectors(m, "t", 7, 6, a, vec_native = native)
		testing.expect(t, made, "no advanced native control")
	}
	driver, expected := ir.vec_native_texts(native, a)
	testing.expect(t, strings.contains(driver, "v_0") && expected != "")
	for persistent in ([2]bool{false, true}) {
		heap := runtime.heap_allocator()
		testing.expect(t, publication_sweep(t, m, nil, persistent, heap), "fixture bookkeeping failed")
		testing.expect(t, publication_sweep(t, m, native, persistent, heap), "fixture bookkeeping failed")
	}
}

// Every bookkeeping request of the publication sweep refused in turn: an explicit fixture failure,
// nothing left live, and a byte-identical retry.
@(test)
ir_refused_fixture_bookkeeping_fails_the_publication_sweep :: proc(t: ^testing.T) {
	m := ir.load_source("src.odin", UPDATE_SRC, {fragment = .Advanced})
	defer ir.destroy_module(m)
	if !testing.expectf(t, ir.module_ok(m), "%v", m.diags[:]) {
		return
	}
	for nth := 1; ; nth += 1 {
		denied := Denied_Table{nth = nth}
		kept := publication_sweep(t, m, nil, false, {denied_table_proc, &denied})
		if !testing.expectf(t, kept == (denied.fired == 0), "bookkeeping request %d: fixture %v", nth, kept) {
			break
		}
		if denied.fired == 0 {
			testing.expect(t, nth > 1, "no bookkeeping request was refused")
			break
		}
		testing.expect(t, publication_sweep(t, m, nil, false, runtime.heap_allocator()), "the retry failed")
	}
}

// Table creation and each growth refused in turn, with enough blocks to grow the table twice.
@(test)
ir_size_table_latches_a_lost_record :: proc(t: ^testing.T) {
	BLOCKS :: 40
	sweep = {nth = max(int)}
	for nth := 1; ; nth += 1 {
		denied := Denied_Table{nth = nth}
		sizes: Sizes
		created := sizes_init(&sizes, {denied_table_proc, &denied})
		defer delete(sizes.live)
		if !created {
			testing.expect(t, denied.fired == 1 && sizes.blocks == 0)
			continue
		}
		allocator := mem.Allocator{sizes_proc, &sizes}
		blocks: [BLOCKS][]u8
		for &block in blocks {
			err: mem.Allocator_Error
			block, err = make([]u8, 16, allocator)
			testing.expect(t, err == nil)
		}
		for block in blocks {
			delete(block, allocator)
		}
		testing.expectf(t, sizes.broken == (denied.fired > 0), "request %d refused: broken %v", nth, sizes.broken)
		testing.expectf(t, sizes.blocks == 0, "request %d: %d blocks left", nth, sizes.blocks)
		if denied.fired == 0 {
			testing.expect(t, sizes.mismatched == 0 && len(sizes.live) == 0)
			testing.expectf(t, nth > 3, "the table did not grow: %d requests", nth - 1)
			break
		}
	}
}

// A block the table never saw, released with a claimed size of zero, and a wrong size.
@(test)
ir_size_table_counts_a_release_it_never_recorded :: proc(t: ^testing.T) {
	sizes: Sizes
	if !testing.expect(t, sizes_init(&sizes, runtime.heap_allocator())) {
		return
	}
	defer delete(sizes.live)
	sweep = {nth = max(int)}
	block, err := runtime.heap_allocator_proc(nil, .Alloc, 8, 8, nil, 0)
	if !testing.expect(t, err == nil) {
		return
	}
	_, _ = sizes_proc(&sizes, .Free, 0, 8, raw_data(block), 0)
	testing.expect_value(t, sizes.mismatched, 1)
	sizes.blocks = 0 // the unknown block was never counted
	known, kerr := make([]u8, 16, mem.Allocator{sizes_proc, &sizes})
	if !testing.expect(t, kerr == nil) {
		return
	}
	_, _ = sizes_proc(&sizes, .Free, 0, 1, raw_data(known), 8)
	testing.expect_value(t, sizes.mismatched, 2)
	testing.expect_value(t, sizes.blocks, 0)
}

// The direct public path of the advanced Lean extraction, with every request refused in turn.
@(test)
ir_refused_advanced_lean_is_not_published :: proc(t: ^testing.T) {
	m := ir.load_source("src.odin", UPDATE_SRC, {fragment = .Advanced})
	defer ir.destroy_module(m)
	if !testing.expect(t, ir.module_ok(m)) {
		return
	}
	want: string
	defer delete(want, runtime.heap_allocator())
	for persistent in ([2]bool{false, true}) {
		for nth := 0; ; nth += 1 { // zero is the control
			arena, temp: mem.Dynamic_Arena
			mem.dynamic_arena_init(&arena, runtime.heap_allocator(), runtime.heap_allocator())
			mem.dynamic_arena_init(&temp, runtime.heap_allocator(), runtime.heap_allocator())
			defer mem.dynamic_arena_destroy(&arena)
			defer mem.dynamic_arena_destroy(&temp)
			caller := Refusing{mem.dynamic_arena_allocator(&arena)}
			scratch := Refusing{mem.dynamic_arena_allocator(&temp)}
			sweep = {nth = nth, persistent = persistent} if nth > 0 else {nth = max(int)}
			text: string
			diags: []ir.Diagnostic
			ok: bool
			{
				context.temp_allocator = {refusing_proc, &scratch}
				text, diags, ok = ir.extract_lean_advanced(m, {module_name = "T"}, {refusing_proc, &caller})
			}
			if sweep.fired == 0 {
				if want == "" {
					testing.expectf(t, ok && len(text) == 1593, "control of %d bytes", len(text))
					kept: bool
					want, kept = fixture_clone(text, runtime.heap_allocator())
					if !testing.expect(t, kept, "fixture: no control copy") {
						return
					}
				}
				testing.expect(t, ok && text == want, "the retry differs")
				if nth > 0 {
					break
				}
				continue
			}
			if ok && text == want && strings.contains(sweep.at.file_path, "/core/mem/") {
				continue
			}
			if !testing.expectf(t, !ok && text == "" && len(diags) > 0,
				"request %d refused (persistent %v) at %v: ok %v, %d bytes", nth, persistent, sweep.at, ok, len(text)) {
				break
			}
		}
	}
}

// ---------------------------------------------------------------- writes through a caller's slice

@(private = "file")
NESTED_SRC :: `package t
bump :: proc(x: ^u32) {
	x^ += 1
}
set :: proc(ys: []u32) {
	ys[0] += 10
}
update :: proc(xs: []u32) -> [2]u32 {
	xs[0] = 7
	bump(&xs[1])
	p := &xs[0]
	p^ += 1
	set(xs[:])
	return [2]u32{1, 2}
}
`

@(test)
ir_refused_evaluation_restores_the_caller_slice :: proc(t: ^testing.T) {
	Case :: struct {
		src:    string,
		before: [2]i128,
		after:  [2]i128,
	}
	cases := [2]Case{{UPDATE_SRC, {3, 5}, {7, 5}}, {NESTED_SRC, {3, 5}, {18, 6}}}
	for c, k in cases {
		m := ir.load_source("src.odin", c.src, {fragment = .Advanced})
		defer ir.destroy_module(m)
		if !testing.expectf(t, ir.module_ok(m), "%v", m.diags[:]) {
			continue
		}
		for borrows in ([2]bool{false, true}) {
			for persistent in ([2]bool{false, true}) {
				for nth := 1; ; nth += 1 {
					arena: mem.Dynamic_Arena
					mem.dynamic_arena_init(&arena, runtime.heap_allocator(), runtime.heap_allocator())
					defer mem.dynamic_arena_destroy(&arena)
					refusing := Refusing{mem.dynamic_arena_allocator(&arena)}
					allocator := mem.Allocator{refusing_proc, &refusing}
					backing := [2]ir.Value{ir.value_int(c.before[0]), ir.value_int(c.before[1])}
					args := [1]ir.Value{ir.value_slice(backing[:])}
					sweep = {nth = nth, persistent = persistent}
					ret: ir.Value
					outs: []ir.Value
					ok: bool
					if borrows {
						ret, outs, _, ok = ir.call_proc_borrows(m, "update", nil, args[:], {}, allocator)
					} else {
						ret, _, ok = ir.call_proc_with(m, "update", nil, args[:], {}, allocator)
					}
					got := [2]i128{backing[0].i, backing[1].i}
					if sweep.fired == 0 {
						testing.expectf(t, ok && got == c.after && len(ret.elems) == 2 && ret.elems[0].i == 1 && ret.elems[1].i == 2,
							"case %d: the retry gave %v", k, got)
						break
					}
					if !testing.expectf(t, !ok && ret.kind == .Invalid && len(outs) == 0 && got == c.before,
						"case %d borrows %v request %d (persistent %v): ok %v, backing %v", k, borrows, nth, persistent, ok, got) {
						break
					}
				}
			}
		}
	}
}
