package flowplan

import "core:mem"
import "core:testing"
import "core:strings"
import "base:runtime"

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
	exported: [len(ALLOC_SOURCE)]u8
	n: int
	n, ok = export_source(&p, exported[:])
	testing.expect(t, ok && n == len(ALLOC_SOURCE) && string(exported[:]) == ALLOC_SOURCE)
	q, e := compile(exported[:], nil, context.allocator)
	defer release(&q)
	if !testing.expect(t, e.code == .None) {return}
	qs, valid := summary(&q)
	testing.expect(t, valid && qs.revision == revision && qs.instance == default_instance)
	r, f := compile(exported[:], {{"p", "default"}}, context.allocator)
	defer release(&r)
	if !testing.expect(t, f.code == .None) {return}
	rs: Summary
	rs, valid = summary(&r)
	testing.expect(t, valid && rs.revision == revision && rs.instance == default_instance)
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
	}
	_, found := find_node(&p, "missing")
	testing.expect(t, !found)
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
