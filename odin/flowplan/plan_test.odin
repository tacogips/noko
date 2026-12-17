package flowplan

import "core:mem"
import "core:testing"
import "base:runtime"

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
