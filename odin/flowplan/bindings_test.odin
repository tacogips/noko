#+test
package flowplan

import "core:testing"
import "core:strings"

// Binding diagnostics identify positions, never caller-supplied material.
@(test)
binding_diagnostic_redacts_caller_data :: proc(t: ^testing.T) {
 secret :: "private-sentinel-7391"
 cases := [?]struct {binding: Binding, expected: Code}{
  {{"private-sentinel-7391 invalid", "value"}, .Invalid_Id},
  {{secret, "value"}, .Unknown_Binding},
  {{"p", "private-sentinel-7391\x00"}, .Invalid_Text},
 }
 buffer: [4096]u8
 for c in cases {
  p, d := compile(transmute([]u8)string(ALLOC_SOURCE), {c.binding}, context.allocator)
  testing.expect(t, p == nil)
  testing.expect_value(t, d.code, c.expected)
  n, ok := format_diagnostic(d, buffer[:])
  testing.expect(t, ok && !strings.contains(string(buffer[:n]), secret))
  release(&p)
 }
}

// Both failures are produced by public compile before any plan is published.
@(test)
binding_limit_and_duplicate_diagnostics_redact :: proc(t: ^testing.T) {
 secret :: "private-sentinel-7391"
 buffer: [4096]u8
 duplicate := [2]Binding{{"p", secret}, {"p", secret}}
 p, d := compile(transmute([]u8)string(ALLOC_SOURCE), duplicate[:], context.allocator)
 testing.expect(t, p == nil)
 testing.expect_value(t, d.code, .Duplicate_Binding)
 n, ok := format_diagnostic(d, buffer[:])
 testing.expect(t, ok && !strings.contains(string(buffer[:n]), secret))
 release(&p)

 oversized := make([]u8, 270337)
 defer delete(oversized)
 for &b in oversized {b = 'x'}
 copy(oversized[:], secret)
 p, d = compile(transmute([]u8)string(ALLOC_SOURCE), {{"p", string(oversized)}}, context.allocator)
 testing.expect(t, p == nil)
 testing.expect_value(t, d.code, .Limit)
 n, ok = format_diagnostic(d, buffer[:])
 testing.expect(t, ok && !strings.contains(string(buffer[:n]), secret))
 release(&p)
}

@(test)
test_binding_identity :: proc(t: ^testing.T) {
	pool: [32]u8
	copy(pool[:],"xyyes")
	rows := [2]Parameter_Row{{name={0,1}},{name={1,1},fallback={2,3}}}
	params := [2]Binding{{"y","yes"},{"x","猫"}}
	values: [2]Span
	used := u32(5)
	e := resolve_bindings(pool[:],&used,rows[:],params[:],values[:])
	testing.expect(t,e.code == .None && used == 11)
	src := transmute([]u8)string("{}")
	r,h := plan_hashes(src,pool[:],rows[:],values[:])
	// Independent SHA-256 fixtures using unsigned 32-bit big-endian lengths.
	testing.expect(t,r == [32]u8{68,19,111,163,85,179,103,138,17,70,173,22,247,232,100,158,148,251,79,194,31,231,126,131,16,192,96,246,28,170,255,138})
	testing.expect(t,h == [32]u8{249,96,8,60,195,84,17,206,204,18,24,124,129,16,4,43,64,191,9,172,119,67,241,235,133,101,16,246,216,45,146,180})
	used = 5
	e = resolve_bindings(pool[:],&used,rows[:],params[1:],values[:])
	_,defaulted := plan_hashes(src,pool[:],rows[:],values[:])
	testing.expect(t,e.code == .None && used == 8 && h == defaulted)
	params[1].value = "犬"
	used = 5
	e = resolve_bindings(pool[:],&used,rows[:],params[1:],values[:])
	_,changed := plan_hashes(src,pool[:],rows[:],values[:])
	testing.expect(t,e.code == .None && h != changed)
}

@(test)
test_binding_precedence :: proc(t: ^testing.T) {
	pool: [8]u8
	copy(pool[:],"xy")
	before := pool
	used := u32(2)
	rows := [2]Parameter_Row{{name={0,1}},{name={1,1}}}
	values: [2]Span
	params := [2]Binding{{"x","ok"},{"x"," "}}
	e := resolve_bindings(pool[:],&used,rows[:],params[:],values[:])
	testing.expect(t,e.code == .Duplicate_Binding && e.index == 1 && e.related == 0)
	params[1].name = "z"
	e = resolve_bindings(pool[:],&used,rows[:],params[:],values[:])
	testing.expect(t,e.code == .Unknown_Binding)
	params[1].name = "y"
	e = resolve_bindings(pool[:],&used,rows[:],params[:],values[:])
	testing.expect(t,e.code == .Invalid_Text)
	params[1].value = "12345"
	e = resolve_bindings(pool[:],&used,rows[:],params[:],values[:])
	testing.expect(t,e.code == .Limit && used == 2 && pool == before && values == [2]Span{})
	cursor := max(u32)-4
	_,over := reserve_span(max(u32),&cursor,5)
	testing.expect(t,!over && cursor == max(u32)-4)
	span,ok := reserve_span(max(u32),&cursor,4)
	testing.expect(t,ok && span.offset == max(u32)-4 && cursor == max(u32))
}

@(test)
test_missing_binding_does_not_publish_partial_resolution :: proc(t: ^testing.T) {
	pool: [16]u8
	copy(pool[:], "xy")
	before := pool
	used := u32(2)
	rows := [2]Parameter_Row{{name={0,1}}, {name={1,1}}}
	bindings := [1]Binding{{"x", "value"}}
	values := [2]Span{{7, 2}, {9, 3}}
	prior := values
	err := resolve_bindings(pool[:], &used, rows[:], bindings[:], values[:])
	testing.expect(t, err.code == .Missing_Binding && err.index == 1)
	testing.expect(t, used == 2 && pool == before && values == prior)
}

@(test)
lean_span_sequence_boundaries :: proc(t: ^testing.T) {
	used := u32(11)
	_, ok := reserve_span(10, &used, 0)
	testing.expect(t, !ok && used == 11)
	used = 0
	first, first_ok := reserve_span(10, &used, 3)
	second, second_ok := reserve_span(10, &used, 7)
	testing.expect(t, first_ok && second_ok && first.offset == 0 && first.size == 3 && second.offset == 3 && second.size == 7 && used == 10)
	used = 0
	_, first_ok = reserve_span(10, &used, 3)
	_, second_ok = reserve_span(10, &used, 8)
	testing.expect(t, first_ok && !second_ok && used == 3)
}
