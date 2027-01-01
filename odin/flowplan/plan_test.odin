#+test
package flowplan

import "core:fmt"
import "core:mem"
import "core:testing"
import "core:strings"
import "base:runtime"

// Eight fanout items are accepted; the ninth is rejected at its own location.
@(test)
compile_fanout_item_boundary :: proc(t: ^testing.T) {
	prefix :: `{"format":"noko-local-v1","id":"r","entryStepId":"s","nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"worker","kind":"pass"}],"steps":[{"id":"s","nodeId":"seed"},{"id":"w","nodeId":"worker"},{"id":"j","nodeId":"worker"}],"transitions":[{"fromStepId":"s","target":{"kind":"fanout","targetStepId":"w","joinStepId":"j","fanoutDecl":{"items":[`
	eight :: `"0","1","2","3","4","5","6","7"`
	suffix :: `],"concurrency":2}}}]}`
	for extra in ([?]string{"", `,"8"`}) {
		source := strings.concatenate({prefix, eight, extra, suffix})
		p, d := compile(transmute([]u8)source, nil, context.allocator)
		if extra == "" {
			testing.expect(t, p != nil && d.code == .None)
		} else {
			testing.expect(t, p == nil && d.code == .Count_Limit && d.phase == .Schema && !d.has_related)
			testing.expect_value(t, d.at.root, .Source)
			testing.expect_value(t, d.at.offset, u32(len(prefix)+len(eight)+1))
			testing.expect_value(t, d.at.count, 6)
			testing.expect_value(t, d.at.segments[0].field, "transitions")
			testing.expect(t, d.at.segments[1].field == "" && d.at.segments[1].index == 0)
			testing.expect_value(t, d.at.segments[2].field, "target")
			testing.expect_value(t, d.at.segments[3].field, "fanoutDecl")
			testing.expect_value(t, d.at.segments[4].field, "items")
			testing.expect(t, d.at.segments[5].field == "" && d.at.segments[5].index == 8)
		}
		release(&p)
		delete(source)
	}
}

// Public compilation must enforce the byte limit before publishing a plan.
@(test)
compile_workflow_id_byte_boundary :: proc(t: ^testing.T) {
	prefix :: `{"format":"noko-local-v1","id":"`
	suffix :: `","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"x"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`
	id: [129]u8
	for &b in id { b = 'a' }
	sizes := [?]int{128, 129}
	for size in sizes {
		source := strings.concatenate({prefix, string(id[:size]), suffix})
		p, d := compile(transmute([]u8)source, nil, context.allocator)
		if size == 128 {
			testing.expect(t, p != nil)
			testing.expect_value(t, d.code, .None)
		} else {
			testing.expect(t, p == nil)
			testing.expect_value(t, d.code, .Invalid_Id)
			testing.expect_value(t, d.phase, .Schema)
			testing.expect_value(t, d.at.root, .Source)
			testing.expect_value(t, d.at.offset, u32(len(prefix)-1))
			testing.expect_value(t, d.at.count, 1)
			testing.expect_value(t, d.at.segments[0].field, "id")
			testing.expect(t, !d.has_related)
		}
		release(&p)
		delete(source)
	}
}

// Syntax limits are enforced through the public compiler before any plan is
// published. Whitespace permits an otherwise valid source at the byte ceiling.
@(test)
compile_source_byte_ceiling :: proc(t: ^testing.T) {
 source :: `{"format":"noko-local-v1","id":"r","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"x"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`
 data := make([]u8, 1048577)
 defer delete(data)
 copy(data, source)
 for i in len(source)..<len(data) {data[i] = ' '}
 p, d := compile(data[:1048576], nil, context.allocator)
 testing.expect(t, p != nil && d.code == .None)
 release(&p)
 p, d = compile(data, nil, context.allocator)
 testing.expect(t, p == nil && d.code == .Limit && d.phase == .Syntax)
 testing.expect(t, d.at.root == .Source && d.at.offset == 0 && d.at.count == 0 && !d.has_related)
 release(&p)
}

// A complete oversized token stream reports its limit; malformed syntax after
// that point takes precedence. At the exact limit schema checking is reached.
@(test)
compile_token_ceiling_and_malformed_tail :: proc(t: ^testing.T) {
 prefix :: `{"unknown":[`
 for count in 65533..=65534 {
  body, _ := strings.repeat("0,", count-1)
  source := strings.concatenate({prefix, body, "0]}"})
  p, d := compile(transmute([]u8)source, nil, context.allocator)
  testing.expect(t, p == nil)
  if count == 65533 {
   testing.expect(t, d.code == .Unsupported && d.phase == .Schema)
  } else {
   testing.expect(t, d.code == .Limit && d.phase == .Syntax)
  }
  release(&p)
  malformed := strings.concatenate({prefix, body, "0,]}"})
  p, d = compile(transmute([]u8)malformed, nil, context.allocator)
  testing.expect(t, p == nil && d.code == .Invalid_Json && d.phase == .Syntax)
  release(&p)
  delete(malformed)
  delete(source)
  delete(body)
 }
}

// The root object consumes one of the 64 parser frames. A depth failure
// occurs before the malformed trailing byte and before schema validation.
@(test)
compile_nesting_ceiling_precedes_trailing_syntax :: proc(t: ^testing.T) {
	prefix :: `{"unknown":`
	for arrays in 63..=64 {
		opens, _ := strings.repeat("[", arrays)
		closes, _ := strings.repeat("]", arrays)
		source := strings.concatenate({prefix, opens, "0", closes, "}"})
		p, d := compile(transmute([]u8)source, nil, context.allocator)
		testing.expect(t, p == nil && !d.has_related)
		if arrays == 63 {
			testing.expect(t, d.code == .Unsupported && d.phase == .Schema)
		} else {
			testing.expect(t, d.code == .Limit && d.phase == .Syntax)
			testing.expect_value(t, d.at.offset, u32(len(prefix)+63))
		}
		release(&p)
		malformed := strings.concatenate({source, "!"})
		p, d = compile(transmute([]u8)malformed, nil, context.allocator)
		testing.expect(t, p == nil && d.phase == .Syntax && !d.has_related)
		if arrays == 63 {
			testing.expect(t, d.code == .Invalid_Json)
			testing.expect_value(t, d.at.offset, u32(len(source)))
		} else {
			testing.expect(t, d.code == .Limit)
			testing.expect_value(t, d.at.offset, u32(len(prefix)+63))
		}
		release(&p)
		delete(malformed)
		delete(source)
		delete(closes)
		delete(opens)
	}
}

// Values independently calculated with Python hashlib and big-endian lengths.
@(test)
public_digest_vectors_and_borrowed_inputs :: proc(t: ^testing.T) {
	revision := [32]u8{30,91,164,30,215,214,200,203,61,179,234,0,55,57,207,50,29,5,176,206,201,153,184,225,242,37,165,201,254,2,22,42}
	default_instance := [32]u8{157,175,51,112,120,172,7,90,179,33,192,150,208,144,219,44,176,191,176,15,138,163,160,178,163,55,90,178,4,105,144,243}
	bound_instance := [32]u8{66,81,148,99,7,153,64,202,98,224,65,13,105,176,101,250,116,164,9,95,15,78,14,108,202,119,26,80,198,129,98,110}
	source: [len(ALLOC_SOURCE)]u8
	copy(source[:], ALLOC_SOURCE)
	value := [3]u8{'b','a','r'}
	p, d := compile(source[:], {{"p", string(value[:])}}, context.allocator)
	defer release(&p)
	if !testing.expect(t, d.code == .None) {return}
	mem.zero_slice(source[:])
	mem.zero_slice(value[:])
	s, ok := summary(&p)
	testing.expect(t, ok && s.revision == revision && s.instance == bound_instance)
	testing.expect(t, !authored_literal(&p, 0))
	exported: [len(ALLOC_SOURCE)]u8
	n: int
	n, ok = export_source(&p, exported[:])
	testing.expect(t, ok && n == len(ALLOC_SOURCE) && string(exported[:]) == ALLOC_SOURCE)
	q, e := compile(exported[:], nil, context.allocator)
	defer release(&q)
	if !testing.expect(t, e.code == .None) {return}
	qs, valid := summary(&q)
	testing.expect(t, valid && qs.revision == revision && qs.instance == default_instance)
	testing.expect(t, !authored_literal(&q, 0))
	r, f := compile(exported[:], {{"p", "default"}}, context.allocator)
	defer release(&r)
	if !testing.expect(t, f.code == .None) {return}
	rs: Summary
	rs, valid = summary(&r)
	testing.expect(t, valid && rs.revision == revision && rs.instance == default_instance)
	text, literal_diagnostic := literal(&r, 0)
	testing.expect(t, literal_diagnostic.code == .None && text == "default")
	testing.expect(t, !authored_literal(&r, 0))
}

// Aggregate omissions are resolved in the reviewed order and point to the
// root's closing brace, even when several required aggregates are absent.
@(test)
compile_root_aggregate_precedence :: proc(t: ^testing.T) {
	cases := [?]struct {source: string, code: Code, field: string}{
		{`{"format":"noko-plan-1","id":"r","nodes":[],"steps":[]}`, .Missing_Field, "entryStepId"},
		{`{"format":"noko-plan-1","id":"r","entryStepId":"s","nodes":[],"steps":[]}`, .Count_Limit, "nodes"},
		{`{"format":"noko-plan-1","id":"r","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"x"}],"steps":[]}`, .Count_Limit, "steps"},
		{`{"format":"noko-plan-1","id":"r"}`, .Missing_Field, "entryStepId"},
		{`{"format":"noko-plan-1","id":"r","entryStepId":"s"}`, .Count_Limit, "nodes"},
		{`{"format":"noko-plan-1","id":"r","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"x"}]}`, .Count_Limit, "steps"},
		{`{"format":"noko-plan-1","id":"r","extends":"b","entryStepId":"s","bases":[{"id":"b"}]}`, .Count_Limit, "nodes"},
		{`{"format":"noko-plan-1","id":"r","extends":"b","entryStepId":"s","bases":[{"id":"b","nodes":[{"id":"n","kind":"literal","text":"x"}]}]}`, .Count_Limit, "steps"},
	}
	for c in cases {
		p, d := compile(transmute([]u8)c.source, nil, context.allocator)
		defer release(&p)
		testing.expect(t, p == nil)
		testing.expect_value(t, d.code, c.code)
		testing.expect_value(t, d.phase, .Resolution)
		testing.expect_value(t, d.at.root, .Source)
		testing.expect_value(t, d.at.offset, u32(len(c.source)-1))
		testing.expect_value(t, d.at.count, 1)
		testing.expect_value(t, d.at.segments[0].field, c.field)
		testing.expect(t, !d.has_related)
	}
}

@(test)
real_compile_and_admission_diagnostics_hide_inputs :: proc(t: ^testing.T) {
	secret :: "private-sentinel-7391"
	bad :: `{"format":"noko-plan-1","private-sentinel-7391":"private-sentinel-7391"}`
	p, d := compile(transmute([]u8)string(bad), nil, context.allocator)
	testing.expect(t, p == nil && d.code == .Unsupported)
	buf: [4096]u8
	n, ok := format_diagnostic(d, buf[:])
	testing.expect(t, ok && !strings.contains(string(buf[:n]), secret))
	source :: `{"format":"noko-plan-1","id":"private-sentinel-7391","entryStepId":"s","requires":["private-sentinel-7391"],"nodes":[{"id":"n","kind":"literal","text":"private-sentinel-7391"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`
	p, d = compile(transmute([]u8)string(source), nil, context.allocator)
	defer release(&p)
	if !testing.expect(t, d.code == .None) {return}
	d = admit(&p, Capabilities{roles={.Compute}})
	testing.expect_value(t, d.code, .Denied)
	n, ok = format_diagnostic(d, buf[:])
	testing.expect(t, ok && !strings.contains(string(buf[:n]), secret))
}

@(private)
Compile_Allocation_Audit :: struct { attempts, fail_at, live: int }

@(private)
compile_audit_allocator :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
                                old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	a := (^Compile_Allocation_Audit)(data)
	if mode == .Alloc || mode == .Alloc_Non_Zeroed {
		a.attempts += 1
		if a.attempts == a.fail_at {return nil, .Out_Of_Memory}
	}
	result, err := runtime.heap_allocator_proc(nil, mode, size, alignment, old_memory, old_size, loc)
	if err == nil {
		if mode == .Alloc || mode == .Alloc_Non_Zeroed {a.live += 1}
		if mode == .Free && old_memory != nil {a.live -= 1}
	}
	return result, err
}

@(test)
compile_allocation_failures_leave_no_owner :: proc(t: ^testing.T) {
	baseline := Compile_Allocation_Audit{}
	a := mem.Allocator{procedure=compile_audit_allocator, data=&baseline}
	p, d := compile(transmute([]u8)string(ALLOC_SOURCE), nil, a)
	if !testing.expect(t, p != nil && d.code == .None) {return}
	release(&p)
	testing.expect_value(t, baseline.live, 0)
	testing.expect(t, baseline.attempts > 0)
	for fail_at in 1..=baseline.attempts {
		state := Compile_Allocation_Audit{fail_at=fail_at}
		allocator := mem.Allocator{procedure=compile_audit_allocator, data=&state}
		failed, diagnostic := compile(transmute([]u8)string(ALLOC_SOURCE), nil, allocator)
		testing.expect(t, failed == nil)
		testing.expect_value(t, diagnostic.code, .Out_Of_Memory)
		release(&failed)
		testing.expect_value(t, state.live, 0)
	}
}

@(test)
plan_ownership :: proc(t: ^testing.T) {
	data: [len(ALLOC_SOURCE)]u8
	copy(data[:],ALLOC_SOURCE)
	buf := [3]u8{'b','a','r'}
	p, d := compile(data[:],{{"p",string(buf[:])}},context.allocator)
	defer release(&p)
	if !testing.expect(t,p != nil && d.code == .None) {return}
	mem.zero_slice(data[:])
	mem.zero_slice(buf[:])
	b := backing(&p)
	testing.expect_value(t,material(b.pool,b.graph.nodes[0].text),"bar")
	n, ok := export_source(&p,data[:len(data)-1])
	testing.expect(t,!ok && n == len(data) && data[0] == 0)
	n,ok = export_source(&p,data[:])
	testing.expect(t,ok && n == len(data) && string(data[:]) == ALLOC_SOURCE)
	testing.expect_value(t,admit(&p,{}).code,.Denied)
	testing.expect_value(t,admit(&p,{roles={.Compute}}).code,.None)
	release(&p)
	testing.expect_value(t,admit(&p,{}).code,.Internal)
	release(nil)
}

@(test)
export_source_is_atomic_at_every_capacity :: proc(t: ^testing.T) {
	input: [len(ALLOC_SOURCE)]u8
	copy(input[:], ALLOC_SOURCE)
	p, d := compile(input[:], {{"p", "private-binding-canary"}}, context.allocator)
	defer release(&p)
	if !testing.expect(t, p != nil && d.code == .None) {return}
	mem.zero_slice(input[:])
	buffer: [len(ALLOC_SOURCE)+2]u8
	for capacity in 0..<len(ALLOC_SOURCE) {
		for &byte in buffer {byte = 0xa5}
		n, ok := export_source(&p, buffer[:capacity])
		testing.expect(t, !ok && n == len(ALLOC_SOURCE))
		for byte in buffer {testing.expect_value(t, byte, 0xa5)}
	}
	for &byte in buffer {byte = 0xa5}
	n, ok := export_source(&p, buffer[:len(ALLOC_SOURCE)])
	testing.expect(t, ok && n == len(ALLOC_SOURCE))
	testing.expect_value(t, string(buffer[:n]), ALLOC_SOURCE)
	testing.expect_value(t, buffer[n], 0xa5)
	testing.expect_value(t, buffer[n+1], 0xa5)
	release(&p)
	n, ok = export_source(&p, buffer[:])
	testing.expect(t, !ok && n == 0)
	testing.expect_value(t, string(buffer[:len(ALLOC_SOURCE)]), ALLOC_SOURCE)
}

@(test)
lean_admission_boundary_vectors :: proc(t: ^testing.T) {
	source :: `{"format":"noko-plan-1","id":"r","entryStepId":"s","requires":["db","cache"],"nodes":[{"id":"n","kind":"literal","text":"x"},{"id":"a","kind":"agent","role":"reviewer"}],"steps":[{"id":"s","nodeId":"n"},{"id":"t","nodeId":"a"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"t"}}]}`
	p, d := compile(transmute([]u8)string(source), nil, context.allocator)
	if !testing.expect(t, d.code == .None) {return}
	defer release(&p)
	for c in ([]struct{caps: Capabilities, expected: Code}{
		{{roles={.Compute,.Reviewer},dependencies={"db","cache"},agent=true},.None},
		{{roles={.Compute,.Assistant,.Reviewer},dependencies={"db","cache","extra"},agent=true},.None},
		{{roles={.Compute},dependencies={"db","cache"},agent=true},.Denied},
		{{roles={.Compute,.Reviewer},dependencies={"db"},agent=true},.Denied},
		{{roles={.Compute,.Reviewer},dependencies={"db","cache"}},.Denied},
		{{roles=transmute(Roles)u8(8),dependencies={"db","cache"},agent=true},.Usage},
		{{roles={.Compute,.Reviewer},dependencies={"db","cache","db"},agent=true},.Duplicate_Id},
		{{roles={.Compute,.Reviewer},dependencies={"db",""},agent=true},.Invalid_Id},
	}) {
		testing.expect_value(t, admit(&p, c.caps).code, c.expected)
	}
}

@(test)
plan_admission_order :: proc(t: ^testing.T) {
	input := `{"format":"noko-plan-1","id":"root","extends":"base","requires":["active","common"],
	"nodes":[{"id":"w","kind":"agent","role":"reviewer","requires":["read"]}],
	"bases":[{"id":"base","entryStepId":"s","requires":["common"],
	"nodes":[{"id":"n","kind":"literal","text":"ok"},{"id":"w","kind":"pass","requires":["obsolete"]}],
	"steps":[{"id":"s","nodeId":"n"},{"id":"t","nodeId":"w"}],
	"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"t"}}]}]}`
	p,d := compile(transmute([]u8)input,nil,context.allocator)
	defer release(&p)
	if !testing.expect(t,p != nil && d.code == .None) {return}
	caps := Capabilities{roles={.Compute,.Reviewer},dependencies={"active","read","common"},agent=true}
	testing.expect_value(t,admit(&p,caps).code,.None)
	caps.agent = false
	testing.expect_value(t,admit(&p,caps).code,.Denied)
	caps.dependencies = {"active","read"}
	d = admit(&p,caps)
	testing.expect_value(t,d.code,.Denied)
	testing.expect_value(t,input[d.at.offset:][:8],`"common"`)
	caps.roles = {}
	d = admit(&p,caps)
	testing.expect_value(t,input[d.at.offset:][:3],`"s"`)
	caps.roles = transmute(Roles)u8(128)
	testing.expect_value(t,admit(&p,caps).code,.Usage)
	caps.dependencies = {"unused","unused"}
	d = admit(&p,caps)
	testing.expect(t,d.code == .Duplicate_Id && d.has_related && d.at.segments[1].index == 1)
}

@(test)
plan_no_partial_owner :: proc(t: ^testing.T) {
	for c in ([]struct{input: string, code: Code}{
		{"",.Invalid_Json},
		{`{"format":"noko-plan-1","secret":"value"}!`,.Invalid_Json},
		{`{"format":"noko-plan-1","id":"r","bases":[{"id":"b","secret":"value"}]}`,.Unsupported},
		{`{"format":"noko-plan-1","id":"r","id":"again"}`,.Duplicate_Key},
		{`{"format":"noko-plan-1","id":"r","extends":"absent"}`,.Missing_Parent},
		{BRANCH_ROOT+`"transitions":[]}`,.Unreachable},
	}) {
		p, d := compile(transmute([]u8)c.input,nil,context.allocator)
		defer release(&p)
		testing.expect(t,p == nil)
		testing.expect_value(t,d.code,c.code)
		if c.code == .Unsupported {
			testing.expect_value(t,d.at.count,4)
			testing.expect_value(t,d.at.segments[0].field,"bases")
			testing.expect_value(t,d.at.segments[2].field,"member")
			testing.expect_value(t,d.at.segments[3].index,1)
		}
		if c.code == .Duplicate_Key {testing.expect(t,d.has_related && d.related.offset < d.at.offset)}
	}
}

@(test)
invalid_plan_diagnostic_location :: proc(t: ^testing.T) {
 p: Plan
 diagnostics: [7]Diagnostic
 diagnostics[0] = admit(&p, {})
 _, diagnostics[1] = route(&p, 0, "")
 _, diagnostics[2] = literal(&p, 0)
 _, diagnostics[3] = operand(&p, 0)
 _, diagnostics[4] = item_text(&p, 0, 0)
 _, diagnostics[5] = project(&p, 0, "")
 _, diagnostics[6] = recover(&p, 0, .Failed)
 for d in diagnostics {
  testing.expect_value(t, d.code, .Internal)
  testing.expect_value(t, d.at.root, .Config)
  testing.expect_value(t, d.at.count, 1)
  testing.expect_value(t, d.at.segments[0].field, "plan")
  testing.expect_value(t, d.at.offset, 0)
 }
}

@(test)
diagnostic_format_is_atomic_and_rejects_untrusted_fields :: proc(t: ^testing.T) {
 d := Diagnostic{code=.Invalid_Value, phase=.Schema, at={root=.Source, count=2, segments={0={field="nodes"}, 1={index=23}}, offset=47}}
 buf: [8192]u8
 n, ok := format_diagnostic(d, buf[:])
 if !testing.expect(t, ok) {return}
 testing.expect(t, n > 0)
 short: [8192]u8
 for &b in short {b = 0x5a}
 _, ok = format_diagnostic(d, short[:n-1])
 testing.expect(t, !ok)
 for b in short {if b != 0x5a {testing.expect(t, false); break}}
 d.at.segments[0].field = "secret_canary"
 _, ok = format_diagnostic(d, short[:])
 testing.expect(t, !ok)
 for b in short {if b != 0x5a {testing.expect(t, false); break}}
}

@(test)
lean_namespace_replacement_vectors :: proc(t: ^testing.T) {
	source :: `{"format":"noko-plan-1","id":"root","extends":"base","nodes":[{"id":"work","kind":"literal","text":"replacement"},{"id":"tail","kind":"pass"}],"steps":[{"id":"end","nodeId":"tail"}],"transitions":[{"fromStepId":"work","target":{"kind":"local","toStepId":"end"}}],"bases":[{"id":"base","entryStepId":"seed","nodes":[{"id":"seed","kind":"literal","text":"seed"},{"id":"work","kind":"agent"}],"steps":[{"id":"seed","nodeId":"seed"},{"id":"work","nodeId":"work"}],"transitions":[{"fromStepId":"seed","target":{"kind":"local","toStepId":"work"}}]}]}`
	p, d := compile(transmute([]u8)string(source), nil, context.allocator)
	if !testing.expect(t, d.code == .None) {return}
	defer release(&p)
	for c in ([]struct{id: string, index: Node_Index, kind: Node_Kind}{{"seed",0,.Literal},{"work",1,.Literal},{"tail",2,.Pass}}) {
		index, found := find_node(&p, c.id)
		testing.expect(t, found && index == c.index)
		view, ok := node(&p, index)
		testing.expect(t, ok && view.id == c.id && view.kind == c.kind)
		testing.expect_value(t, authored_literal(&p, index), c.kind == .Literal)
	}
	_, found := find_node(&p, "missing")
	testing.expect(t, !found)
	testing.expect(t, !authored_literal(&p, 3))
	testing.expect(t, !authored_literal(&p, Node_Index(max(u32))))
	testing.expect(t, !authored_literal(nil, 0))
	release(&p)
	testing.expect(t, !authored_literal(&p, 0))

	// A parameter override can produce the same bytes as the base literal.
	override :: `{"format":"noko-plan-1","id":"root","extends":"base",
	"parameters":[{"name":"p","type":"text","default":"seed"}],
	"nodes":[{"id":"seed","kind":"literal","text":{"param":"p"}}],
	"bases":[{"id":"base","entryStepId":"s","nodes":[{"id":"seed","kind":"literal","text":"seed"}],
	"steps":[{"id":"s","nodeId":"seed"}]}]}`
	q, diagnostic := compile(transmute([]u8)string(override), nil, context.allocator)
	defer release(&q)
	if !testing.expect_value(t, diagnostic.code, .None) {return}
	text, literal_diagnostic := literal(&q, 0)
	testing.expect(t, literal_diagnostic.code == .None && text == "seed")
	testing.expect(t, !authored_literal(&q, 0))
}

// Replacing a whole inherited node removes its authority requirements, but
// workflow requirements survive; explicit inherited input remains invalid.
@(test)
inherited_replacement_removes_only_node_authority :: proc(t: ^testing.T) {
 source :: `{"format":"noko-plan-1","id":"root","extends":"base","requires":["workflow"],"nodes":[{"id":"worker","kind":"literal","text":"replacement"}],"bases":[{"id":"base","entryStepId":"s","nodes":[{"id":"worker","kind":"agent","role":"reviewer","requires":["node-only"]}],"steps":[{"id":"s","nodeId":"worker"}]}]}`
 p, d := compile(transmute([]u8)string(source), nil, context.allocator)
 if !testing.expect(t, d.code == .None) {return}
 defer release(&p)
 s, ok := summary(&p)
 testing.expect(t, ok && s.agents == 0 && s.dependencies == 1)
 testing.expect_value(t, admit(&p, {roles={.Compute}}).code, .Denied)
 testing.expect_value(t, admit(&p, {roles={.Compute},dependencies={"workflow"}}).code, .None)
 invalid :: `{"format":"noko-plan-1","id":"root","extends":"base","nodes":[{"id":"worker","kind":"literal","text":"replacement"}],"bases":[{"id":"base","entryStepId":"s","nodes":[{"id":"worker","kind":"agent"}],"steps":[{"id":"s","nodeId":"worker","input":{"kind":"incoming"}}]}]}`
 q, err := compile(transmute([]u8)string(invalid), nil, context.allocator)
 defer release(&q)
 testing.expect(t, q == nil && err.code == .Unsupported)
}

// Schema errors precede external binding limits, which precede inheritance,
// which in turn precedes validation of individual binding values.
@(test)
compile_schema_binding_inheritance_precedence :: proc(t: ^testing.T) {
 malformed :: `{"format":"noko-plan-1","id":4,"extends":"missing"}`
 missing :: `{"format":"noko-plan-1","id":"r","extends":"missing"}`
 valid :: `{"format":"noko-plan-1","id":"r","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":{"param":"p"}}],"steps":[{"id":"s","nodeId":"n"}],"parameters":[{"name":"p","type":"text"}]}`
 many: [65]Binding
 for &b in many {b = {"p", "bad\x00"}}
 p, d := compile(transmute([]u8)string(malformed), many[:], context.allocator)
 testing.expect(t, p == nil && d.code == .Wrong_Type && d.phase == .Schema)
 testing.expect(t, d.at.root == .Source && d.at.offset == u32(strings.index(malformed, "4")) && d.at.count == 1 && d.at.segments[0].field == "id" && !d.has_related)
 release(&p)
 p, d = compile(transmute([]u8)string(missing), many[:], context.allocator)
 testing.expect(t, p == nil && d.code == .Count_Limit && d.phase == .Resolution)
 testing.expect(t, d.at.root == .Bindings && d.at.offset == 0 && d.at.count == 0 && !d.has_related)
 release(&p)
 p, d = compile(transmute([]u8)string(missing), many[:1], context.allocator)
 testing.expect(t, p == nil && d.code == .Missing_Parent && d.phase == .Resolution)
 testing.expect(t, d.at.root == .Source && d.at.offset == u32(strings.index(missing, `"missing"`)) && d.at.count == 1 && d.at.segments[0].field == "extends" && !d.has_related)
 release(&p)
 p, d = compile(transmute([]u8)string(valid), many[:1], context.allocator)
 testing.expect(t, p == nil && d.code == .Invalid_Text && d.phase == .Resolution)
 testing.expect(t, d.at.root == .Bindings && d.at.offset == 0 && d.at.count == 2 && d.at.segments[0].index == 0 && d.at.segments[1].field == "value" && !d.has_related)
 release(&p)
}

@(private)
put_dec :: proc(b: ^strings.Builder, n: int) {
 if n == 0 {strings.write_string(b, "0"); return}
 buf: [16]u8
 pos := len(buf)
 v := n
 for v > 0 {pos -= 1; buf[pos] = u8('0' + v % 10); v /= 10}
 strings.write_string(b, string(buf[pos:]))
}

// Zero fanout items are a count failure at the items array itself.
@(test)
compile_empty_fanout_items :: proc(t: ^testing.T) {
 prefix :: `{"format":"noko-local-v1","id":"r","entryStepId":"s","nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"worker","kind":"pass"}],"steps":[{"id":"s","nodeId":"seed"},{"id":"w","nodeId":"worker"},{"id":"j","nodeId":"worker"}],"transitions":[{"fromStepId":"s","target":{"kind":"fanout","targetStepId":"w","joinStepId":"j","fanoutDecl":{"items":`
 suffix :: `,"concurrency":1}}}]}`
 source := strings.concatenate({prefix, "[]", suffix})
 defer delete(source)
 p, d := compile(transmute([]u8)source, nil, context.allocator)
 defer release(&p)
 testing.expect(t, p == nil && d.code == .Count_Limit && d.phase == .Schema && !d.has_related)
 testing.expect_value(t, d.at.offset, u32(len(prefix)))
 testing.expect(t, d.at.count == 5 && d.at.segments[0].field == "transitions" && d.at.segments[2].field == "target" &&
  d.at.segments[3].field == "fanoutDecl" && d.at.segments[4].field == "items")
}

// Sixteen definitions including the root compile as one chain; a seventeenth
// definition is rejected at its own object before its fields are read.
@(test)
compile_definition_chain_boundary :: proc(t: ^testing.T) {
 for bases in ([?]int{15, 16}) {
  b: strings.Builder
  strings.builder_init(&b, context.allocator)
  defer strings.builder_destroy(&b)
  strings.write_string(&b, `{"format":"noko-plan-1","id":"r","extends":"b0","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"x"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[],"bases":[`)
  for i in 0..<bases {
   if i > 0 {strings.write_string(&b, ",")}
   strings.write_string(&b, `{"id":"b`); put_dec(&b, i); strings.write_string(&b, `"`)
   if i+1 < bases {strings.write_string(&b, `,"extends":"b`); put_dec(&b, i+1); strings.write_string(&b, `"`)}
   strings.write_string(&b, "}")
  }
  strings.write_string(&b, "]}")
  source := strings.to_string(b)
  p, d := compile(transmute([]u8)source, nil, context.allocator)
  if bases == 15 {
   testing.expect(t, p != nil && d.code == .None)
  } else {
   testing.expect(t, p == nil && d.code == .Count_Limit && d.phase == .Schema && !d.has_related)
   testing.expect_value(t, d.at.offset, u32(strings.index(source, `{"id":"b15"`)))
   testing.expect(t, d.at.segments[0].field == "bases" && d.at.segments[1].index == 15)
  }
  release(&p)
 }
}

// Raw declaration ceilings are schema failures at the overflowing record;
// the same counts one lower pass schema and fail only at the effective
// (merged) ceiling in resolution.
@(test)
compile_raw_declaration_boundaries :: proc(t: ^testing.T) {
 build :: proc(count: int, nodes: bool) -> string {
  b: strings.Builder
  strings.builder_init(&b, context.allocator)
  strings.write_string(&b, `{"format":"noko-plan-1","id":"r","entryStepId":"s0","nodes":[`)
  for i in 0..<max(count if nodes else 1, 1) {
   if i > 0 {strings.write_string(&b, ",")}
   if i == 0 {strings.write_string(&b, `{"id":"n0","kind":"literal","text":"x"}`)} else {strings.write_string(&b, `{"id":"n`); put_dec(&b, i); strings.write_string(&b, `","kind":"pass"}`)}
  }
  strings.write_string(&b, `],"steps":[`)
  for i in 0..<max(1 if nodes else count, 1) {
   if i > 0 {strings.write_string(&b, ",")}
   strings.write_string(&b, `{"id":"s`); put_dec(&b, i); strings.write_string(&b, `","nodeId":"n0"}`)
  }
  strings.write_string(&b, `],"transitions":[]}`)
  return strings.to_string(b)
 }
 for count in ([?]int{512, 513}) {
  for nodes in ([?]bool{true, false}) {
   source := build(count, nodes)
   defer delete(source)
   p, d := compile(transmute([]u8)source, nil, context.allocator)
   testing.expect(t, p == nil)
   if count == 512 {
    testing.expect(t, d.code == .Count_Limit && d.phase == .Resolution)
    if nodes {testing.expect_value(t, d.at.offset, u32(strings.index(source, `"n128"`)))} else {testing.expect_value(t, d.at.offset, u32(strings.index(source, `"s128"`)))}
   } else {
    testing.expect(t, d.code == .Count_Limit && d.phase == .Schema)
    if nodes {testing.expect_value(t, d.at.offset, u32(strings.index(source, `{"id":"n512"`)))} else {testing.expect_value(t, d.at.offset, u32(strings.index(source, `{"id":"s512"`)))}
   }
   release(&p)
  }
 }
}

// 256 authored transitions pass the raw ceiling and fail later as an
// ambiguous route; the 257th is a schema count failure at its own object.
@(test)
compile_raw_transition_boundary :: proc(t: ^testing.T) {
 for count in ([?]int{256, 257}) {
  b: strings.Builder
  strings.builder_init(&b, context.allocator)
  defer strings.builder_destroy(&b)
  strings.write_string(&b, `{"format":"noko-plan-1","id":"r","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"x"},{"id":"p","kind":"pass"}],"steps":[{"id":"s","nodeId":"n"},{"id":"t","nodeId":"p"}],"transitions":[`)
  for i in 0..<count {
   if i > 0 {strings.write_string(&b, ",")}
   strings.write_string(&b, `{"fromStepId":"s","target":{"kind":"local","toStepId":"t"}}`)
  }
  strings.write_string(&b, "]}")
  source := strings.to_string(b)
  p, d := compile(transmute([]u8)source, nil, context.allocator)
  testing.expect(t, p == nil)
  if count == 256 {
   testing.expect(t, d.code == .Ambiguous_Route && d.phase == .Graph)
  } else {
   testing.expect(t, d.code == .Count_Limit && d.phase == .Schema)
   testing.expect_value(t, d.at.offset, u32(strings.index(source, `{"fromStepId":"s","target":{"kind":"local","toStepId":"t"}}`) + 256*len(`{"fromStepId":"s","target":{"kind":"local","toStepId":"t"}},`)))
  }
  release(&p)
 }
}

// Effective ceilings: a full 128-node/128-step chain compiles; one extra
// effective node or step fails in resolution at the overflowing record.
@(test)
compile_effective_declaration_boundaries :: proc(t: ^testing.T) {
 build :: proc(nodes, steps: int) -> string {
  b: strings.Builder
  strings.builder_init(&b, context.allocator)
  strings.write_string(&b, `{"format":"noko-plan-1","id":"r","entryStepId":"s0","nodes":[`)
  for i in 0..<nodes {
   if i > 0 {strings.write_string(&b, ",")}
   if i == 0 {strings.write_string(&b, `{"id":"n0","kind":"literal","text":"x"}`)} else {strings.write_string(&b, `{"id":"n`); put_dec(&b, i); strings.write_string(&b, `","kind":"pass"}`)}
  }
  strings.write_string(&b, `],"steps":[`)
  for i in 0..<steps {
   if i > 0 {strings.write_string(&b, ",")}
   strings.write_string(&b, `{"id":"s`); put_dec(&b, i); strings.write_string(&b, `","nodeId":"n`); put_dec(&b, min(i, nodes-1)); strings.write_string(&b, `"}`)
  }
  strings.write_string(&b, `],"transitions":[`)
  for i in 0..<steps-1 {
   if i > 0 {strings.write_string(&b, ",")}
   strings.write_string(&b, `{"fromStepId":"s`); put_dec(&b, i); strings.write_string(&b, `","target":{"kind":"local","toStepId":"s`); put_dec(&b, i+1); strings.write_string(&b, `"}}`)
  }
  strings.write_string(&b, "]}")
  return strings.to_string(b)
 }
 source := build(128, 128)
 defer delete(source)
 p, d := compile(transmute([]u8)source, nil, context.allocator)
 testing.expect(t, p != nil && d.code == .None)
 if p != nil {
  s, ok := summary(&p)
  testing.expect(t, ok && s.nodes == 128 && s.steps == 128)
 }
 release(&p)
 for extra in ([?]struct{nodes, steps: int, marker: string}{{129, 128, `"n128"`}, {128, 129, `"s128"`}}) {
  src := build(extra.nodes, extra.steps)
  defer delete(src)
  q, err := compile(transmute([]u8)src, nil, context.allocator)
  testing.expect(t, q == nil && err.code == .Count_Limit && err.phase == .Resolution)
  testing.expect_value(t, err.at.offset, u32(strings.index(src, extra.marker)))
  release(&q)
 }
}

// Parameter declarations: 64 compile, the 65th object is a schema failure.
@(test)
compile_parameter_boundary :: proc(t: ^testing.T) {
 for count in ([?]int{64, 65}) {
  b: strings.Builder
  strings.builder_init(&b, context.allocator)
  defer strings.builder_destroy(&b)
  strings.write_string(&b, `{"format":"noko-plan-1","id":"r","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"x"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[],"parameters":[`)
  for i in 0..<count {
   if i > 0 {strings.write_string(&b, ",")}
   strings.write_string(&b, `{"name":"p`); put_dec(&b, i); strings.write_string(&b, `","type":"text","default":"x"}`)
  }
  strings.write_string(&b, "]}")
  source := strings.to_string(b)
  p, d := compile(transmute([]u8)source, nil, context.allocator)
  if count == 64 {
   testing.expect(t, p != nil && d.code == .None)
  } else {
   testing.expect(t, p == nil && d.code == .Count_Limit && d.phase == .Schema)
   testing.expect_value(t, d.at.offset, u32(strings.index(source, `{"name":"p64"`)))
   testing.expect(t, d.at.segments[0].field == "parameters" && d.at.segments[1].index == 64)
  }
  release(&p)
 }
}

// Dependency occurrences are counted across every requires array before
// deduplication; distinct dependencies are capped again at lowering.
@(test)
compile_dependency_boundaries :: proc(t: ^testing.T) {
 for count in ([?]int{256, 257}) {
  b: strings.Builder
  strings.builder_init(&b, context.allocator)
  defer strings.builder_destroy(&b)
  strings.write_string(&b, `{"format":"noko-plan-1","id":"r","entryStepId":"s","nodes":[`)
  overflow_at := 0
  for i in 0..<count {
   if i > 0 {strings.write_string(&b, ",")}
   if i == 256 {overflow_at = len(strings.to_string(b)) + len(`{"id":"n256","kind":"pass","requires":[`)}
   strings.write_string(&b, `{"id":"n`); put_dec(&b, i); strings.write_string(&b, `","kind":"`)
   strings.write_string(&b, "literal" if i == 0 else "pass"); strings.write_string(&b, `"`)
   if i == 0 {strings.write_string(&b, `,"text":"x"`)}
   strings.write_string(&b, `,"requires":["d0"]}`)
  }
  strings.write_string(&b, `],"steps":[{"id":"s","nodeId":"n0"}],"transitions":[]}`)
  source := strings.to_string(b)
  p, d := compile(transmute([]u8)source, nil, context.allocator)
  testing.expect(t, p == nil)
  if count == 256 {
   // Schema accepted every occurrence; the merged node ceiling fires next.
   testing.expect(t, d.code == .Count_Limit && d.phase == .Resolution)
  } else {
   testing.expect(t, d.code == .Count_Limit && d.phase == .Schema)
   testing.expect_value(t, d.at.offset, u32(overflow_at))
  }
  release(&p)
 }
 for count in ([?]int{64, 65}) {
  b: strings.Builder
  strings.builder_init(&b, context.allocator)
  defer strings.builder_destroy(&b)
  strings.write_string(&b, `{"format":"noko-plan-1","id":"r","entryStepId":"s","requires":[`)
  for i in 0..<count {
   if i > 0 {strings.write_string(&b, ",")}
   strings.write_string(&b, `"d`); put_dec(&b, i); strings.write_string(&b, `"`)
  }
  strings.write_string(&b, `],"nodes":[{"id":"n","kind":"literal","text":"x"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`)
  source := strings.to_string(b)
  p, d := compile(transmute([]u8)source, nil, context.allocator)
  if count == 64 {
   testing.expect(t, p != nil && d.code == .None)
  } else {
   testing.expect(t, p == nil && d.code == .Count_Limit && d.phase == .Resolution)
   testing.expect_value(t, d.at.offset, u32(strings.index(source, `"d64"`)))
  }
  release(&p)
 }
}

// Oversized or non-integer decimal tokens are invalid values, never wrapped.
@(test)
compile_integer_token_boundaries :: proc(t: ^testing.T) {
 cases := [?]string{
  `{"format":"noko-plan-1","id":"r","maxIssues":99999999999999999999999,"entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"x"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`,
  `{"format":"noko-plan-1","id":"r","maxIssues":1e2,"entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"x"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`,
  `{"format":"noko-local-v1","id":"r","entryStepId":"a","nodes":[{"id":"l","kind":"literal","text":"go"},{"id":"p","kind":"pass"}],"steps":[{"id":"a","nodeId":"l"},{"id":"w","nodeId":"p"},{"id":"j","nodeId":"p"}],"transitions":[{"fromStepId":"a","target":{"kind":"fanout","targetStepId":"w","joinStepId":"j","fanoutDecl":{"items":["x"],"concurrency":99999999999999999999}}}]}`,
  `{"format":"noko-local-v1","id":"r","entryStepId":"a","nodes":[{"id":"l","kind":"literal","text":"go"},{"id":"p","kind":"pass"}],"steps":[{"id":"a","nodeId":"l"},{"id":"w","nodeId":"p"},{"id":"j","nodeId":"p"}],"transitions":[{"fromStepId":"a","target":{"kind":"fanout","targetStepId":"w","joinStepId":"j","fanoutDecl":{"items":["x"],"concurrency":1.5}}}]}`,
 }
 for source in cases {
  p, d := compile(transmute([]u8)source, nil, context.allocator)
  testing.expect(t, p == nil && d.code == .Invalid_Value && d.phase == .Schema && !d.has_related)
  release(&p)
 }
}

// Unknown members deep inside a closed object are reported by ordinal path.
@(test)
compile_deep_unknown_member :: proc(t: ^testing.T) {
 source :: `{"format":"noko-local-v1","id":"r","entryStepId":"a","nodes":[{"id":"l","kind":"literal","text":"go"},{"id":"p","kind":"pass"}],"steps":[{"id":"a","nodeId":"l"},{"id":"w","nodeId":"p"},{"id":"j","nodeId":"p"}],"transitions":[{"fromStepId":"a","target":{"kind":"fanout","targetStepId":"w","joinStepId":"j","fanoutDecl":{"items":["x"],"concurrency":1,"bogus":1}}}]}`
 p, d := compile(transmute([]u8)string(source), nil, context.allocator)
 defer release(&p)
 testing.expect(t, p == nil && d.code == .Unsupported && d.phase == .Schema)
 testing.expect_value(t, d.at.offset, u32(strings.index(source, `"bogus"`)))
 testing.expect(t, d.at.count == 6 && d.at.segments[0].field == "transitions" && d.at.segments[2].field == "target" &&
  d.at.segments[3].field == "fanoutDecl" && d.at.segments[4].field == "member" && d.at.segments[5].index == 2)
}

// The exact external binding byte ceiling is accepted; one byte more is a
// Limit at the exceeding binding value, before any text validation.
@(test)
compile_binding_total_boundary :: proc(t: ^testing.T) {
 names: [64]string
 values: [64]string
 for i in 0..<64 {
  pad, _ := strings.repeat("a", 128-len(fmt.tprintf("%d", i)))
  names[i] = strings.concatenate({fmt.tprintf("%d", i), pad})
  delete(pad)
  values[i], _ = strings.repeat("v", 4096)
 }
 defer {for name in names {delete(name)}; for value in values {delete(value)}}
 b: strings.Builder
 strings.builder_init(&b, context.allocator)
 defer strings.builder_destroy(&b)
 strings.write_string(&b, `{"format":"noko-plan-1","id":"r","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"x"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[],"parameters":[`)
 for name, i in names {
  if i > 0 {strings.write_string(&b, ",")}
  strings.write_string(&b, `{"name":"`); strings.write_string(&b, name); strings.write_string(&b, `","type":"text","default":"x"}`)
 }
 strings.write_string(&b, "]}")
 source := strings.to_string(b)
 bindings: [64]Binding
 total := 0
 for i in 0..<64 {bindings[i] = {names[i], values[i]}; total += len(names[i]) + len(values[i])}
 testing.expect_value(t, total, 270336)
 p, d := compile(transmute([]u8)source, bindings[:], context.allocator)
 testing.expect(t, p != nil && d.code == .None)
 release(&p)
 big, _ := strings.repeat("v", 4097)
 defer delete(big)
 bindings[63].value = big
 p, d = compile(transmute([]u8)source, bindings[:], context.allocator)
 testing.expect(t, p == nil && d.code == .Limit && d.phase == .Resolution && !d.has_related)
 testing.expect(t, d.at.root == .Bindings && d.at.count == 2 && d.at.segments[0].index == 63 && d.at.segments[1].field == "value")
 release(&p)
}
