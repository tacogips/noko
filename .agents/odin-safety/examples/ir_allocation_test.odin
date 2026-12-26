#+test
package odin_safety_examples

// Refused allocations in the ir package: the loader, the lowering of values and borrows, the
// verdict and the vector text must reject or return nothing, and never leave half a result.
// Arena allocations are refused through ir.test_deny_alloc, block requests through the backing
// allocator. Every refusal is checked to have fired at the intended procedure.

import "base:runtime"
import "core:mem"
import "core:odin/ast"
import "core:strings"
import "core:testing"
import ir "../../../ir"

@(private = "file")
Deny :: struct {
	procs:      []string, // refuse requests made by one of these procedures
	size:       int, // and of this size, or any size when zero
	multiple:   int, // and a multiple of this, when not zero
	over:       int, // and larger than this but not an arena block, when not zero
	nth:        int, // the matching request to refuse, counted from one
	persistent: bool, // and every matching request after it
	matched:    int,
	fired:      int,
}

@(private = "file")
@(thread_local)
deny: Deny

@(private = "file")
denies :: proc(d: ^Deny, size: int, loc: runtime.Source_Code_Location) -> bool {
	found := len(d.procs) == 0 // no names: any requester
	for p in d.procs {
		found |= p == loc.procedure
	}
	if !found || (d.size != 0 && size != d.size) || (d.multiple != 0 && size % d.multiple != 0) ||
	   (d.over != 0 && (size <= d.over || size == mem.DYNAMIC_ARENA_BLOCK_SIZE_DEFAULT)) {
		return false
	}
	d.matched += 1
	if d.matched == d.nth || (d.persistent && d.matched > d.nth) {
		d.fired += 1
		return true
	}
	return false
}

@(private = "file")
arena_deny :: proc(size: int, loc: runtime.Source_Code_Location) -> bool {
	return denies(&deny, size, loc)
}

// A backing allocator that tracks every block and can refuse one.
@(private = "file")
Guard :: struct {
	track: mem.Tracking_Allocator,
	deny:  Deny,
}

@(private = "file")
guard_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int,
	loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	g := (^Guard)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if denies(&g.deny, size, loc) {
			return nil, .Out_Of_Memory
		}
	}
	return mem.tracking_allocator_proc(&g.track, mode, size, alignment, old_memory, old_size, loc)
}

@(private = "file")
guard_init :: proc(g: ^Guard) -> runtime.Allocator {
	mem.tracking_allocator_init(&g.track, runtime.heap_allocator())
	g.track.bad_free_callback = mem.tracking_allocator_bad_free_callback_add_to_array
	return {guard_proc, g}
}

@(private = "file")
guard_done :: proc(t: ^testing.T, g: ^Guard, loc := #caller_location) {
	testing.expect_value(t, len(g.track.allocation_map), 0, loc = loc)
	testing.expect_value(t, len(g.track.bad_free_array), 0, loc = loc)
	mem.tracking_allocator_destroy(&g.track)
}

@(private = "file")
load_denied :: proc(src: string, d: Deny, fragment := ir.Fragment.Advanced) -> (^ir.Module, int) {
	deny = d
	ir.test_deny_alloc = arena_deny
	m := ir.load_source("t.odin", src, ir.Options{fragment = fragment})
	ir.test_deny_alloc = nil
	fired := deny.fired
	deny = {} // it borrows the caller's names
	return m, fired
}

// ---------------------------------------------------------------- SAFE-15

@(private = "file")
TRIVIAL :: "package t\nf :: proc() -> u32 {\n\treturn 1\n}\n"

@(test)
ir_refused_module_and_context_are_rejected :: proc(t: ^testing.T) {
	for io_path in ([2]bool{false, true}) {
		g: Guard
		backing := guard_init(&g)
		g.deny = {procs = {"load_files"}, size = size_of(ir.Module), nth = 1}
		m := ir.load_path("/nonexistent/emaki-ir", {}, backing) if io_path else ir.load_source("t.odin", TRIVIAL, {}, backing)
		testing.expect_value(t, g.deny.fired, 1)
		testing.expect(t, m != nil && !ir.module_ok(m))
		if m != nil {
			testing.expect_value(t, len(m.diags), 0) // readable after the refusal
		}
		ir.destroy_module(m)
		guard_done(t, &g)

		g = {}
		backing = guard_init(&g)
		deny = {procs = {"load_files"}, size = size_of(ir.Ctx), nth = 1}
		ir.test_deny_alloc = arena_deny
		m = ir.load_path("/nonexistent/emaki-ir", {}, backing) if io_path else ir.load_source("t.odin", TRIVIAL, {}, backing)
		ir.test_deny_alloc = nil
		testing.expect_value(t, deny.fired, 1)
		deny = {}
		testing.expect(t, m != nil && !ir.module_ok(m))
		ir.destroy_module(m)
		guard_done(t, &g)
	}
	m := ir.load_source("t.odin", TRIVIAL)
	defer ir.destroy_module(m)
	testing.expect(t, ir.module_ok(m))
}

// ---------------------------------------------------------------- SAFE-16

@(private = "file")
ZEROS :: `package t
Inner :: struct { a: u32, b: u32, c: bool }
Outer :: struct { x: Inner, ys: [3]u32 }
make_zero :: proc() -> Outer {
	r: Outer
	return r
}
`

@(test)
ir_refused_values_reject_the_module :: proc(t: ^testing.T) {
	cases := [?]Deny {
		{procs = {"new_expr"}, size = size_of(ir.Expr), nth = 1},
		{procs = {"new_expr"}, size = size_of(ir.Expr), nth = 3},
		{procs = {"new_expr"}, size = size_of(ir.Expr), nth = 1, persistent = true},
		{procs = {"zero_value"}, size = 2 * size_of(ir.Field_Init), nth = 1},
		{procs = {"zero_value"}, size = 3 * size_of(ir.Field_Init), nth = 1},
		{procs = {"zero_value"}, size = 3 * size_of(^ir.Expr), nth = 1},
	}
	for d, i in cases {
		m, fired := load_denied(ZEROS, d)
		testing.expectf(t, fired > 0, "case %d did not fire", i)
		testing.expectf(t, !ir.module_ok(m), "case %d was accepted", i)
		_, _, ok := ir.call_proc(m, "make_zero", nil, {}, context.temp_allocator)
		testing.expect(t, !ok)
		ir.destroy_module(m)
	}
	m := ir.load_source("t.odin", ZEROS, ir.Options{fragment = .Advanced})
	defer ir.destroy_module(m)
	if !testing.expect(t, ir.module_ok(m)) {return}
	ret, fault, ok := ir.call_proc(m, "make_zero", nil, {}, context.temp_allocator)
	if !testing.expect(t, ok && fault.kind == .None && len(ret.fields) == 2) {return}
	inner, ys := ret.fields[0], ret.fields[1]
	testing.expect(t, len(inner.fields) == 3 && len(ys.elems) == 3)
	for v in inner.fields {
		testing.expect_value(t, v.i, 0)
	}
	for v in ys.elems {
		testing.expect_value(t, v.i, 0)
	}
}

@(private = "file")
STATE_UPDATE :: "package t\nS :: struct { n: u32 }\nf :: proc(s: ^S) {\n\ts.n += 1\n}\n"

@(test)
ir_refused_state_place_read_rejects_the_module :: proc(t: ^testing.T) {
	m, fired := load_denied(STATE_UPDATE, {procs = {"new_expr"}, size = size_of(ir.Expr), nth = 1}, .Core)
	testing.expect_value(t, fired, 1)
	testing.expect(t, !ir.module_ok(m))
	testing.expect_value(t, len(m.diags), 0) // readable after the refusal
	fields := [1]ir.Value{{kind = .Int}}
	state := ir.Value{kind = .Struct, fields = fields[:]}
	_, _, ok := ir.call_proc(m, "f", &state, {}, context.temp_allocator)
	testing.expect(t, !ok)
	testing.expect_value(t, state.fields[0].i, 0)
	ir.destroy_module(m)

	retry := ir.load_source("t.odin", STATE_UPDATE, ir.Options{fragment = .Core})
	defer ir.destroy_module(retry)
	if !testing.expectf(t, ir.module_ok(retry), "%v", retry.diags[:]) {return}
	_, fault, called := ir.call_proc(retry, "f", &state, {}, context.temp_allocator)
	testing.expect(t, called && fault.kind == .None)
	testing.expect_value(t, state.fields[0].i, 1)
}

// Every expression of a compound assignment through a state field, a local field and an index
// is refused in turn: the read of the place stops at the refused one.
@(private = "file")
COMPOUND_PLACES := [?]string {
	"package t\nI :: struct { n: u32 }\nS :: struct { a: I }\nf :: proc(s: ^S) {\n\ts.a.n += 1\n}\n",
	"package t\nI :: struct { n: u32 }\nS :: struct { a: I }\nf :: proc(s: ^S) {\n\tv: S\n\tv.a.n += 1\n}\n",
	"package t\nS :: struct { xs: [4]u32 }\nf :: proc(s: ^S, i: u32) {\n\ts.xs[i % 4] += 5\n}\n",
}

@(test)
ir_refused_place_reads_reject_the_module :: proc(t: ^testing.T) {
	for src, k in COMPOUND_PLACES {
		refusals := 0
		for nth in 1 ..= 40 {
			m, fired := load_denied(src, {procs = {"new_expr"}, size = size_of(ir.Expr), nth = nth})
			ok := fired == 0 ? ir.module_ok(m) : !ir.module_ok(m)
			ir.destroy_module(m)
			if !testing.expectf(t, ok, "case %d request %d", k, nth) {return}
			if fired == 0 {break}
			refusals += 1
		}
		testing.expectf(t, refusals > 2, "case %d: %d refusals", k, refusals)
	}
}

// ---------------------------------------------------------------- SAFE-17

@(private = "file")
Borrow_Case :: struct {
	body: string,
	want: u32, // xs[2] after f(s, 6), from xs = {10, 11, 12, 13}
}

@(private = "file")
BORROWS := [?]Borrow_Case {
	{"p := &s.xs[i % 4]\n\tp^ = p^ + 100", 112},
	{"s.xs[i % 4], s.n = 70, 1", 70},
	{"s.xs[i % 4] += 5", 17},
}

@(private = "file")
borrow_source :: proc(body: string, padding: int) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "package t\nS :: struct { xs: [4]u32, n: u32 }\nf :: proc(s: ^S, i: u32) {\n")
	for k in 0 ..< padding {
		strings.write_string(&b, "\tv")
		strings.write_int(&b, k)
		strings.write_string(&b, ": u32 = 0\n")
	}
	strings.write_string(&b, "\t")
	strings.write_string(&b, body)
	strings.write_string(&b, "\n}\n")
	return strings.to_string(b)
}

@(private = "file")
expr_refs_exist :: proc(e: ^ir.Expr, locals: int) -> bool {
	if e == nil {
		return true
	}
	#partial switch n in e.node {
	case ir.Local_Ref:
		return n.id >= 0 && n.id < locals
	case ir.Binary:
		return expr_refs_exist(n.left, locals) && expr_refs_exist(n.right, locals)
	case ir.Field_Read:
		return expr_refs_exist(n.base, locals)
	case ir.Index_Read:
		return expr_refs_exist(n.base, locals) && expr_refs_exist(n.index, locals)
	}
	return true
}

// Every declaration and reference of a straight-line body names a local that exists.
@(private = "file")
refs_exist :: proc(m: ^ir.Module) -> bool {
	for &p in m.procs {
		n := len(p.locals)
		for b in p.borrows {
			if b.local >= n {
				return false
			}
		}
		for s in p.body {
			#partial switch st in s.node {
			case ir.Local_Decl:
				if st.local >= n || !expr_refs_exist(st.init, n) {
					return false
				}
			case ir.Assign:
				for step in st.target.path {
					if !expr_refs_exist(step.index, n) {
						return false
					}
				}
				if !expr_refs_exist(st.value, n) {
					return false
				}
			}
		}
	}
	return true
}

@(private = "file")
BORROW_PATHS := []string{"freeze_place_indexes", "lower_tuple_assign", "hoist_place_indexes", "lower_borrow_decl", "declare_temp", "freeze_index"}

@(test)
ir_refused_borrow_temporaries_reject_the_module :: proc(t: ^testing.T) {
	for c, ci in BORROWS {
		fired_total := 0
		// The padding moves the list growth onto each of the appends of the borrow path.
		for padding in 0 ..< 20 {
			src := borrow_source(c.body, padding)
			for nth in 1 ..= 8 {
				m, fired := load_denied(src, {procs = BORROW_PATHS, multiple = size_of(ir.Local), nth = nth})
				ok := fired == 0 || (!ir.module_ok(m) && refs_exist(m))
				ir.destroy_module(m)
				if !testing.expectf(t, ok, "case %d padding %d request %d was accepted or left a dangling local", ci, padding, nth) {
					return
				}
				fired_total += fired
				if fired == 0 {
					break
				}
			}
		}
		testing.expectf(t, fired_total > 0, "case %d never grew a list", ci)
		// Every single request of the borrow path, the statements included.
		for nth in 1 ..= 40 {
			m, fired := load_denied(borrow_source(c.body, 7), {procs = BORROW_PATHS, nth = nth})
			ok := fired == 0 || (!ir.module_ok(m) && refs_exist(m))
			ir.destroy_module(m)
			if !testing.expectf(t, ok, "case %d request %d of any size was accepted or left a dangling local", ci, nth) {
				return
			}
			if fired == 0 {
				break
			}
		}
		// The retry: one temporary for the index and the write lands on the element.
		m := ir.load_source("t.odin", borrow_source(c.body, 0), ir.Options{fragment = .Advanced})
		defer ir.destroy_module(m)
		if !testing.expectf(t, ir.module_ok(m), "case %d: %v", ci, m.diags[:]) {return}
		indexes := 0
		for l in m.procs[0].locals {
			indexes += int(l.name == "_idx")
		}
		testing.expect_value(t, indexes, 1)
		xs := [4]ir.Value{{kind = .Int, i = 10}, {kind = .Int, i = 11}, {kind = .Int, i = 12}, {kind = .Int, i = 13}}
		fields := [2]ir.Value{{kind = .Array, elems = xs[:]}, {kind = .Int}}
		state := ir.Value{kind = .Struct, fields = fields[:]}
		_, _, fault, ok := ir.call_proc_borrows(m, "f", &state, {{kind = .Int, i = 6}}, {}, context.temp_allocator)
		if !testing.expect(t, ok && fault.kind == .None) {return}
		for v, k in state.fields[0].elems {
			testing.expect_value(t, v.i, i128(c.want) if k == 2 else i128(10 + k))
		}
	}
}

// ---------------------------------------------------------------- SAFE-18

@(private = "file")
TWO_ERRORS :: "package t\nf :: proc() -> u32 {\n\treturn true\n}\ng :: proc() -> bool {\n\treturn 1\n}\n"

@(private = "file")
SYNTAX_ERROR :: "package t\nf :: proc( {\n}\n"

@(private = "file")
DIAGNOSTIC_PATHS := []string{"diag", "parse_error_handler", "record_diag", "load_path"}

@(test)
ir_lost_diagnostics_still_reject_the_module :: proc(t: ^testing.T) {
	for src in ([2]string{"package t\nf :: proc() -> u32 {\n\treturn true\n}\n", SYNTAX_ERROR}) {
		m, fired := load_denied(src, {procs = DIAGNOSTIC_PATHS, nth = 1, multiple = size_of(ir.Diagnostic), persistent = true})
		testing.expect(t, fired > 0)
		testing.expect_value(t, len(m.diags), 0)
		testing.expect(t, !ir.module_ok(m))
		ir.destroy_module(m)
	}
	deny = {procs = DIAGNOSTIC_PATHS, nth = 1, multiple = size_of(ir.Diagnostic), persistent = true}
	ir.test_deny_alloc = arena_deny
	io := ir.load_path("/nonexistent/emaki-ir")
	ir.test_deny_alloc = nil
	testing.expect(t, deny.fired > 0 && len(io.diags) == 0 && !ir.module_ok(io))
	deny = {}
	ir.destroy_module(io)

	m := ir.load_source("t.odin", TWO_ERRORS)
	defer ir.destroy_module(m)
	if testing.expect_value(t, len(m.diags), 2) {
		testing.expect_value(t, m.diags[0].code, ir.Diag_Code.E_TYPE_MISMATCH)
		testing.expect_value(t, m.diags[1].code, ir.Diag_Code.E_TYPE_MISMATCH)
		testing.expect_value(t, m.diags[0].span.start_line, 3)
		testing.expect_value(t, m.diags[1].span.start_line, 6)
	}
	// The list lives as long as the module, not as long as the syntax tree.
	p := ir.load_source("t.odin", SYNTAX_ERROR)
	defer ir.destroy_module(p)
	testing.expect(t, len(p.diags) > 0 && !ir.module_ok(p))
	testing.expect(t, p.diags.allocator.data == rawptr(&p.arena), "diagnostics live in the syntax arena")
}

// ---------------------------------------------------------------- SAFE-19

@(private = "file")
VECTOR_CORE :: "package t\nf :: proc(a: u32, b: u32) -> u32 {\n\treturn a + b\n}\n"

@(private = "file")
VECTOR_ADVANCED :: "package t\nf :: proc(xs: [4]u32, i: u32) -> u32 {\n\treturn xs[i % 4]\n}\n"

@(test)
ir_refused_vector_text_is_not_a_success :: proc(t: ^testing.T) {
	for src, k in ([2]string{VECTOR_CORE, VECTOR_ADVANCED}) {
		m := ir.load_source("t.odin", src, ir.Options{fragment = .Advanced if k == 1 else .Core})
		defer ir.destroy_module(m)
		if !testing.expectf(t, ir.module_ok(m), "%v", m.diags[:]) {return}
		// The clean text stays owned by its own tracker until the retries are compared with it.
		control: Guard
		control_backing := guard_init(&control)
		full, ok := ir.lean_vectors(m, "T", "T.Extract", 7, 200, control_backing)
		testing.expect(t, ok && len(full) > 8192)
		vectors := 300 if k == 1 else 200 // Advanced adds 100 small-input cases
		footer := "\n-- 300 vectors, 0 expected faults\n" if k == 1 else "\n-- 200 vectors, 0 expected faults\n"

		// The final copy, then a growth of the text while it is written: only that asks the
		// backing allocator for a block of its own.
		growth := Deny{over = mem.DYNAMIC_ARENA_OUT_OF_BAND_SIZE_DEFAULT, nth = 1}
		for d in ([2]Deny{{procs = {"lean_vectors"}, size = len(full), nth = 1}, growth}) {
			g: Guard
			backing := guard_init(&g)
			g.deny = d
			text, got := ir.lean_vectors(m, "T", "T.Extract", 7, 200, backing)
			testing.expect_value(t, g.deny.fired, 1)
			testing.expectf(t, !got && text == "", "case %d over %d: ok %v, %d bytes", k, d.over, got, len(text))
			delete(text, backing)

			// The retry through the same allocator returns the whole text.
			g.deny = {}
			again, retried := ir.lean_vectors(m, "T", "T.Extract", 7, 200, backing)
			testing.expect(t, retried)
			testing.expectf(t, again == full, "case %d over %d: %d bytes, want %d", k, d.over, len(again), len(full))
			testing.expect_value(t, strings.count(again, "#guard "), vectors)
			testing.expect(t, strings.has_suffix(again, footer))
			delete(again, backing)
			guard_done(t, &g)
		}
		delete(full, control_backing)
		guard_done(t, &control)
	}
}

// ---------------------------------------------------------------- shared by SAFE-24..27

@(private = "file")
Index_Check :: struct {
	locals: int,
	bad:    bool,
}

// Every statement and expression of every procedure names a local that exists.
@(private = "file")
indices_exist :: proc(m: ^ir.Module) -> bool {
	for &p in m.procs {
		check := Index_Check{locals = len(p.locals)}
		for b in p.borrows {
			check.bad |= b.local >= check.locals
		}
		ir.visit_stmts(p.body, &check, proc(s: ^ir.Stmt, data: rawptr) {
			check := (^Index_Check)(data)
			#partial switch n in s.node {
			case ir.Local_Decl:
				check.bad |= n.local >= check.locals
			case ir.Assign:
				check.bad |= n.target.root == .Local && n.target.local >= check.locals
			case ir.Update_Call:
				check.bad |= n.dest >= check.locals
			case ir.Borrow_Call:
				check.bad |= n.dest >= check.locals
			case ir.Borrow_Writeback:
				check.bad |= n.local >= check.locals
			}
		})
		ir.walk_stmts(p.body, &check, proc(e: ^ir.Expr, data: rawptr) {
			check := (^Index_Check)(data)
			if ref, is_local := e.node.(ir.Local_Ref); is_local {
				check.bad |= ref.id < 0 || ref.id >= check.locals
			}
		})
		if check.bad {
			return false
		}
	}
	return true
}

// ---------------------------------------------------------------- SAFE-24

@(private = "file")
Local_Case :: struct {
	name:    string,
	grower:  string, // the procedure that grows the list of locals
	head:    string, // declarations up to the body of f
	body:    string,
	state:   [2]u32, // the state after the call: xs[2] (or a[0]) and n
	result:  i128,
	arg:     i128, // the value of `i`, when f takes one
}

@(private = "file")
LOCAL_CASES := [?]Local_Case {
	{"read", "declare_local", "f :: proc() -> u32 {", "x: u32 = 7\n\ty: u32 = x + 1\n\treturn y", {}, 8, -1},
	{"_call", "lower_if_stateful_cond", "bump :: proc(v: ^u32) -> bool {\n\tv^ += 1\n\treturn true\n}\nf :: proc(s: ^S) {",
		"if bump(&s.n) {\n\t\ts.n += 10\n\t}", {0, 11}, 0, -1},
	{"_rhs", "lower_assign", "g :: proc(v: u32) -> u32 {\n\treturn v + 1\n}\nf :: proc(s: ^S, i: u32) {",
		"s.a[i % 4] += g(i)", {7, 0}, 0, 6},
	{"_ret", "lower_return", "bump :: proc(v: ^u32) -> u32 {\n\tv^ += 1\n\treturn v^\n}\nf :: proc(s: ^S) -> u32 {",
		"return bump(&s.n)", {0, 1}, 1, -1},
	{"borrow _ret", "process_stmt", "w :: proc(xs: []u32) -> u32 {\n\txs[0] = 5\n\treturn xs[0]\n}\nf :: proc(s: ^S) -> u32 {",
		"p := &s.n\n\tp^ = 3\n\tq := &s^\n\treturn w(q.a[:])", {5, 3}, 5, -1},
	{"_hi", "lower_range", "f :: proc() -> u32 {", "n: u32 = 4\n\tt: u32 = 0\n\tfor i in 0 ..< n {\n\t\tt += i\n\t}\n\treturn t", {}, 6, -1},
}

@(private = "file")
local_source :: proc(c: Local_Case, padding: int) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "package t\nS :: struct { a: [4]u32, n: u32 }\n")
	strings.write_string(&b, c.head)
	strings.write_string(&b, "\n")
	for k in 0 ..< padding {
		strings.write_string(&b, "\tv")
		strings.write_int(&b, k)
		strings.write_string(&b, ": u32 = 0\n")
	}
	strings.write_string(&b, "\t")
	strings.write_string(&b, c.body)
	strings.write_string(&b, "\n}\n")
	return strings.to_string(b)
}

@(test)
ir_refused_local_growth_rejects_the_module :: proc(t: ^testing.T) {
	for c in LOCAL_CASES {
		refusals := 0
		for padding in 0 ..< 28 {
			for nth in 1 ..= 3 {
				m, fired := load_denied(local_source(c, padding), {procs = {c.grower}, multiple = size_of(ir.Local), nth = nth})
				ok := fired == 0 ? ir.module_ok(m) : fired == 1 && !ir.module_ok(m) && indices_exist(m)
				ir.destroy_module(m)
				if !testing.expectf(t, ok, "%s padding %d growth %d was accepted or left a dangling local", c.name, padding, nth) {
					return
				}
				refusals += fired
				if fired == 0 {
					break
				}
			}
		}
		testing.expectf(t, refusals > 0, "%s never grew the list", c.name)

		m := ir.load_source("t.odin", local_source(c, 0), ir.Options{fragment = .Advanced})
		defer ir.destroy_module(m)
		if !testing.expectf(t, ir.module_ok(m), "%s: %v", c.name, m.diags[:]) {return}
		testing.expect(t, indices_exist(m))
		xs := [4]ir.Value{{kind = .Int}, {kind = .Int}, {kind = .Int}, {kind = .Int}}
		fields := [2]ir.Value{{kind = .Array, elems = xs[:]}, {kind = .Int}}
		state := ir.Value{kind = .Struct, fields = fields[:]}
		args: [1]ir.Value
		args[0] = {kind = .Int, i = c.arg}
		pd := m.procs[len(m.procs) - 1]
		sp := &state if pd.kind == .State_Update else nil
		ret, _, fault, ok := ir.call_proc_borrows(m, "f", sp, args[:pd.param_count], {}, context.temp_allocator)
		if !testing.expectf(t, ok && fault.kind == .None, "%s: %v", c.name, fault.kind) {return}
		testing.expectf(t, ret.i == c.result, "%s returned %d, want %d", c.name, ret.i, c.result)
		at := 2 if c.arg >= 0 else 0
		testing.expectf(t, state.fields[0].elems[at].i == i128(c.state[0]) && state.fields[1].i == i128(c.state[1]),
			"%s: state %d %d", c.name, state.fields[0].elems[at].i, state.fields[1].i)
	}
}

// ---------------------------------------------------------------- SAFE-25

@(test)
ir_refused_parser_storage_rejects_the_module :: proc(t: ^testing.T) {
	for size in ([2]int{size_of(ast.Package), size_of(ast.File)}) {
		m, fired := load_denied(TRIVIAL, {procs = {"parse_one"}, size = size, nth = 1})
		testing.expect_value(t, fired, 1)
		testing.expect(t, !ir.module_ok(m))
		testing.expect_value(t, len(m.diags), 0) // readable after the refusal
		testing.expect_value(t, len(m.procs), 0) // nothing was parsed
		_, _, ok := ir.call_proc(m, "f", nil, {}, context.temp_allocator)
		testing.expect(t, !ok)
		ir.destroy_module(m)

		retry := ir.load_source("t.odin", TRIVIAL)
		defer ir.destroy_module(retry)
		if !testing.expect(t, ir.module_ok(retry)) {return}
		ret, _, called := ir.call_proc(retry, "f", nil, {}, context.temp_allocator)
		testing.expect(t, called && ret.i == 1)
	}
}

// ---------------------------------------------------------------- SAFE-26

@(private = "file")
STATE_ASSIGN :: "package t\nS :: struct { n: u32 }\nf :: proc(s: ^S) {\n\ts.n = s.n + 1\n}\n"

@(test)
ir_refused_statements_reject_the_module :: proc(t: ^testing.T) {
	// The statement itself, then the list that holds it.
	for d in ([2]Deny{{procs = {"push_stmt"}, size = size_of(ir.Stmt), nth = 1}, {procs = {"push_stmt"}, size = 8 * size_of(rawptr), nth = 1}}) {
		m, fired := load_denied(STATE_ASSIGN, d, .Core)
		testing.expectf(t, fired == 1, "size %d fired %d times", d.size, fired)
		testing.expectf(t, !ir.module_ok(m), "size %d was accepted", d.size)
		testing.expect_value(t, len(m.diags), 0)
		fields := [1]ir.Value{{kind = .Int}}
		state := ir.Value{kind = .Struct, fields = fields[:]}
		_, _, ok := ir.call_proc(m, "f", &state, {}, context.temp_allocator)
		testing.expect(t, !ok)
		testing.expect_value(t, state.fields[0].i, 0)
		ir.destroy_module(m)

		retry := ir.load_source("t.odin", STATE_ASSIGN)
		defer ir.destroy_module(retry)
		if !testing.expect(t, ir.module_ok(retry)) {return}
		_, fault, called := ir.call_proc(retry, "f", &state, {}, context.temp_allocator)
		testing.expect(t, called && fault.kind == .None)
		testing.expect_value(t, state.fields[0].i, 1)
	}
	// Every statement of every shape that the lowering emits.
	for c in LOCAL_CASES {
		refusals := 0
		for nth in 1 ..= 60 {
			m, fired := load_denied(local_source(c, 0), {procs = {"push_stmt"}, nth = nth})
			ok := fired == 0 ? ir.module_ok(m) : !ir.module_ok(m) && indices_exist(m)
			ir.destroy_module(m)
			if !testing.expectf(t, ok, "%s: push_stmt request %d was accepted", c.name, nth) {return}
			if fired == 0 {break}
			refusals += 1
		}
		testing.expectf(t, refusals > 1, "%s: %d refusals", c.name, refusals)
	}
}

// ---------------------------------------------------------------- SAFE-27

@(private = "file")
NESTED :: `package t
V :: struct { v: u32, w: u32 }
A :: struct { xs: [4]V }
S :: struct { a: A }
f :: proc(s: ^S, i: u32) {
	s.a.xs[i % 4].v = 5
}
`

@(test)
ir_refused_place_paths_reject_the_module :: proc(t: ^testing.T) {
	for steps in 1 ..= 4 {
		m, fired := load_denied(NESTED, {procs = {"lower_place"}, size = steps * size_of(ir.Place_Step), nth = 1})
		testing.expectf(t, fired == 1, "step %d fired %d times", steps, fired)
		testing.expectf(t, !ir.module_ok(m), "step %d was accepted", steps)
		testing.expect_value(t, len(m.diags), 0)
		_, _, ok := ir.call_proc(m, "f", nil, {}, context.temp_allocator)
		testing.expect(t, !ok)
		ir.destroy_module(m)
	}
	m := ir.load_source("t.odin", NESTED, ir.Options{fragment = .Advanced})
	defer ir.destroy_module(m)
	if !testing.expectf(t, ir.module_ok(m), "%v", m.diags[:]) {return}
	if !testing.expect_value(t, len(m.procs[0].body), 1) {return}
	assign, is_assign := m.procs[0].body[0].node.(ir.Assign)
	if !testing.expect(t, is_assign && len(assign.target.path) == 4) {return}
	testing.expect(t, assign.target.path[2].kind == .Index && .Index_Bounds in assign.target.path[2].guards)
	vs: [4]ir.Value
	pairs: [4][2]ir.Value
	for &p, k in pairs {
		p = {{kind = .Int, i = i128(10 + k)}, {kind = .Int, i = i128(20 + k)}}
		vs[k] = {kind = .Struct, fields = p[:]}
	}
	xs := [1]ir.Value{{kind = .Array, elems = vs[:]}}
	a := [1]ir.Value{{kind = .Struct, fields = xs[:]}}
	state := ir.Value{kind = .Struct, fields = a[:]}
	_, fault, called := ir.call_proc(m, "f", &state, {{kind = .Int, i = 6}}, context.temp_allocator)
	if !testing.expect(t, called && fault.kind == .None) {return}
	for v, k in state.fields[0].fields[0].elems {
		testing.expect_value(t, v.fields[0].i, i128(5) if k == 2 else i128(10 + k))
		testing.expect_value(t, v.fields[1].i, i128(20 + k))
	}
}

// ---------------------------------------------------------------- SAFE-28

@(private = "file")
ARITY_CORE :: "package t\ng :: proc(a: u32) -> u32 {\n\treturn a\n}\nf :: proc(a: u32, b: u32) -> u32 {\n\treturn a + b\n}\n"

@(private = "file")
ARITY_ADVANCED :: "package t\ng :: proc(xs: [4]u32) -> u32 {\n\treturn xs[1]\n}\nf :: proc(xs: [4]u32, i: u32) -> u32 {\n\treturn xs[i % 4]\n}\n"

@(test)
ir_refused_vector_arguments_are_not_a_success :: proc(t: ^testing.T) {
	for src, k in ([2]string{ARITY_CORE, ARITY_ADVANCED}) {
		m := ir.load_source("t.odin", src, ir.Options{fragment = .Advanced if k == 1 else .Core})
		defer ir.destroy_module(m)
		if !testing.expectf(t, ir.module_ok(m), "%v", m.diags[:]) {return}
		control: Guard
		control_backing := guard_init(&control)
		full, ok := ir.lean_vectors(m, "T", "T.Extract", 7, 20, control_backing)
		testing.expect(t, ok && len(full) > 0)
		for arity in 1 ..= 2 {
			g: Guard
			backing := guard_init(&g)
			deny = {procs = {"lean_vectors_adv" if k == 1 else "lean_vectors"}, size = arity * size_of(ir.Value), nth = 1}
			ir.test_deny_alloc = arena_deny
			text, got := ir.lean_vectors(m, "T", "T.Extract", 7, 20, backing)
			ir.test_deny_alloc = nil
			testing.expectf(t, deny.fired == 1, "case %d arity %d fired %d times", k, arity, deny.fired)
			deny = {}
			testing.expectf(t, !got && text == "", "case %d arity %d: ok %v, %d bytes", k, arity, got, len(text))
			delete(text, backing)
			again, retried := ir.lean_vectors(m, "T", "T.Extract", 7, 20, backing)
			testing.expect(t, retried && again == full)
			delete(again, backing)
			guard_done(t, &g)
		}
		delete(full, control_backing)
		guard_done(t, &control)
	}
}

// ---------------------------------------------------------------- SAFE-31

// Scope stacks, switches, loops and parameters. Every growth of each is refused in turn.
@(private = "file")
SCOPE_PATHS := []string {
	"push_scope", "push_breakable", "lower_proc_body", "lower_switch", "lower_for", "lower_range",
	"parse_loop_header", "resolve_signature", "add_param", "declare_local",
}

@(private = "file")
nested_source :: proc() -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "package t\nf :: proc(x: u32) -> u32 {\n\tr: u32 = 0\n")
	for k in 0 ..< 12 {
		strings.write_string(&b, "if x > ")
		strings.write_int(&b, k)
		strings.write_string(&b, " {\n\tv")
		strings.write_int(&b, k)
		strings.write_string(&b, ": u32 = 1\n\tr += v")
		strings.write_int(&b, k)
		strings.write_string(&b, "\n")
	}
	for _ in 0 ..< 12 {
		strings.write_string(&b, "}\n")
	}
	strings.write_string(&b, "\treturn r\n}\n")
	return strings.to_string(b)
}

@(private = "file")
switch_source :: proc() -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "package t\nE :: enum u8 { ")
	for k in 0 ..< 20 {
		strings.write_string(&b, "M")
		strings.write_int(&b, k)
		strings.write_string(&b, ", ")
	}
	strings.write_string(&b, "}\nf :: proc(e: E) -> u32 {\n\tr: u32 = 0\n\tswitch e {\n\tcase ")
	for k in 0 ..< 10 {
		strings.write_string(&b, k == 0 ? ".M" : ", .M")
		strings.write_int(&b, k)
	}
	strings.write_string(&b, ":\n\t\tr = 1\n")
	for k in 10 ..< 20 {
		strings.write_string(&b, "\tcase .M")
		strings.write_int(&b, k)
		strings.write_string(&b, ":\n\t\tr = ")
		strings.write_int(&b, k)
		strings.write_string(&b, "\n")
	}
	strings.write_string(&b, "\t}\n\treturn r\n}\n")
	return strings.to_string(b)
}

@(private = "file")
loop_source :: proc() -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "package t\nimport \"raven:spec\"\nf :: proc(n: u32) -> u32 {\n\tr: u32 = 0\n\tc: u32 = n % 3\n")
	strings.write_string(&b, "\tfor c > 0 {\n\t\tspec.decreases(c)\n")
	for k in 0 ..< 10 {
		strings.write_string(&b, "\t\tspec.invariant(c <= ")
		strings.write_int(&b, 10 + k)
		strings.write_string(&b, ")\n")
	}
	strings.write_string(&b, "\t\tc -= 1\n\t}\n")
	for k in 0 ..< 10 {
		strings.write_string(&b, "for idx")
		strings.write_int(&b, k)
		strings.write_string(&b, " in u32(0)..<2 {\n")
	}
	strings.write_string(&b, "r += 1\n")
	for _ in 0 ..< 10 {
		strings.write_string(&b, "}\n")
	}
	strings.write_string(&b, "\treturn r\n}\n")
	return strings.to_string(b)
}

@(private = "file")
param_source :: proc(pointers: bool) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "package t\nS :: struct { n: u32 }\nf :: proc(s: ^S")
	for k in 0 ..< 20 {
		strings.write_string(&b, ", p")
		strings.write_int(&b, k)
		strings.write_string(&b, pointers ? ": ^u32" : ": u32")
	}
	strings.write_string(&b, ") {\n\ts.n += 1\n")
	if pointers {
		strings.write_string(&b, "\tp19^ += 1\n")
	}
	strings.write_string(&b, "}\n")
	return strings.to_string(b)
}

@(private = "file")
params_aligned :: proc(m: ^ir.Module) -> bool {
	for p in m.procs {
		if len(p.param_modes) != p.param_count || p.param_count > len(p.locals) {
			return false
		}
	}
	return true
}

@(test)
ir_refused_scopes_switches_and_parameters_reject_the_module :: proc(t: ^testing.T) {
	sources := [?]string{nested_source(), switch_source(), loop_source(), param_source(false), param_source(true)}
	for src, k in sources {
		control := ir.load_source("t.odin", src, ir.Options{fragment = .Advanced})
		defer ir.destroy_module(control)
		if !testing.expectf(t, ir.module_ok(control), "case %d: %v", k, control.diags[:]) {return}
		refusals := 0
		for nth in 1 ..= 400 {
			m, fired := load_denied(src, {procs = SCOPE_PATHS, nth = nth})
			ok := fired == 0 ? ir.module_ok(m) : !ir.module_ok(m) && indices_exist(m) && params_aligned(m)
			count := len(m.diags) // readable
			_ = count
			ir.destroy_module(m)
			if !testing.expectf(t, ok, "case %d request %d", k, nth) {return}
			if fired == 0 {break}
			refusals += 1
		}
		testing.expectf(t, refusals > 1, "case %d: %d refusals", k, refusals)
		// The identical clean retry.
		retry := ir.load_source("t.odin", src, ir.Options{fragment = .Advanced})
		defer ir.destroy_module(retry)
		a, _, aok := ir.extract_lean(control, {module_name = "T"}, context.temp_allocator)
		b, _, bok := ir.extract_lean(retry, {module_name = "T"}, context.temp_allocator)
		testing.expectf(t, aok && bok && a == b, "case %d: retry differs (%v %v)", k, aok, bok)
	}
}

// ---------------------------------------------------------------- SAFE-32, SAFE-34

@(test)
ir_refused_quint_vector_copy_is_not_a_success :: proc(t: ^testing.T) {
	for src, k in ([2]string{VECTOR_CORE, VECTOR_ADVANCED}) {
		m := ir.load_source("t.odin", src, ir.Options{fragment = .Advanced if k == 1 else .Core})
		defer ir.destroy_module(m)
		if !testing.expectf(t, ir.module_ok(m), "%v", m.diags[:]) {return}
		control: Guard
		control_backing := guard_init(&control)
		full, ok := ir.quint_vectors(m, "T", 7, 200, control_backing)
		testing.expect(t, ok)
		vectors := 300 if k == 1 else 200

		g: Guard
		backing := guard_init(&g)
		g.deny = {procs = {"quint_vectors"}, size = len(full), nth = 1}
		text, got := ir.quint_vectors(m, "T", 7, 200, backing)
		testing.expect_value(t, g.deny.fired, 1)
		testing.expectf(t, !got && text == "", "case %d: ok %v, %d bytes", k, got, len(text))
		delete(text, backing)

		g.deny = {}
		again, retried := ir.quint_vectors(m, "T", 7, 200, backing)
		testing.expect(t, retried)
		testing.expectf(t, again == full, "case %d: %d bytes, want %d", k, len(again), len(full))
		// The vectors are grouped by eight; the footer carries the totals.
		testing.expect_value(t, strings.count(again, "run vec_"), (vectors + 7) / 8)
		footer := "// 300 vectors, 0 expected faults\n}\n" if k == 1 else "// 200 vectors, 0 expected faults\n}\n"
		testing.expect(t, strings.has_suffix(again, footer))
		delete(again, backing)
		guard_done(t, &g)
		delete(full, control_backing)
		guard_done(t, &control)
	}
}

// Sizes chosen so that each kind of request is recognizable: 4 arguments, 2 struct fields, 3 array
// elements and slices of up to 6.
@(private = "file")
SCRATCH_CORE :: `package t
I :: struct { n: u32, b: bool }
S :: struct { a: I, k: u16 }
f :: proc(s: ^S, x: u32, v: I, y: u16, z: bool) -> u32 {
	s.a.n += 1
	return s.a.n + v.n
}
h :: proc() -> u32 {
	return 7
}
`

@(private = "file")
SCRATCH_ADVANCED :: `package t
I :: struct { n: u32, b: bool }
S :: struct { k: u32 }
f :: proc(s: ^S, xs: [3]u32, ys: []u16, v: I, i: u32) -> u32 {
	s.k += 1
	if i < u32(len(ys)) {
		return u32(ys[i])
	}
	return xs[i % 3] + v.n
}
`

@(private = "file")
SCRATCH_PATHS := []string{"gen_value", "vec_clone", "lean_vectors", "lean_vectors_adv", "quint_vectors"}

@(private = "file")
scratch_text :: proc(m: ^ir.Module, quint: bool, allocator: runtime.Allocator) -> (string, bool) {
	if quint {
		return ir.quint_vectors(m, "T", 7, 24, allocator)
	}
	return ir.lean_vectors(m, "T", "T.Extract", 7, 24, allocator)
}

@(test)
ir_refused_vector_scratch_storage_is_not_a_success :: proc(t: ^testing.T) {
	for src, k in ([2]string{SCRATCH_CORE, SCRATCH_ADVANCED}) {
		m := ir.load_source("t.odin", src, ir.Options{fragment = .Advanced if k == 1 else .Core})
		defer ir.destroy_module(m)
		if !testing.expectf(t, ir.module_ok(m), "%v", m.diags[:]) {return}
		for quint in ([2]bool{false, true}) {
			full, ok := scratch_text(m, quint, context.temp_allocator)
			if !testing.expectf(t, ok, "case %d quint %v", k, quint) {return}

			// Every request of the generators, one at a time.
			refusals := 0
			for nth in 1 ..= 2000 {
				deny = {procs = SCRATCH_PATHS, nth = nth}
				ir.test_deny_alloc = arena_deny
				text, got := scratch_text(m, quint, context.temp_allocator)
				ir.test_deny_alloc = nil
				fired := deny.fired
				deny = {}
				if fired == 0 {
					testing.expect(t, got && text == full)
					break
				}
				refusals += 1
				if !testing.expectf(t, !got && text == "", "case %d quint %v request %d: ok %v", k, quint, nth, got) {
					return
				}
			}
			testing.expectf(t, refusals > 6, "case %d quint %v: %d refusals", k, quint, refusals)

			// One of each kind: arguments, struct fields, array elements and a nonempty slice.
			V :: size_of(ir.Value)
			kinds := [?]Deny {
				{procs = {"lean_vectors", "lean_vectors_adv", "quint_vectors"}, size = 4 * V, nth = 1},
				{procs = {"gen_value"}, size = 2 * V, nth = 1},
				{procs = {"gen_value"}, size = 3 * V, nth = 1},
				{procs = {"gen_value"}, size = 5 * V, nth = 1},
			}
			for d, i in kinds {
				if k == 0 && i > 1 {continue} // Core has no arrays or slices
				deny = d
				ir.test_deny_alloc = arena_deny
				text, got := scratch_text(m, quint, context.temp_allocator)
				ir.test_deny_alloc = nil
				testing.expectf(t, deny.fired == 1, "case %d quint %v kind %d did not fire", k, quint, i)
				testing.expect(t, !got && text == "")
				deny = {}
			}
			again, retried := scratch_text(m, quint, context.temp_allocator)
			testing.expect(t, retried && again == full)
		}
	}
}
