#+test
package flowplan

import "base:runtime"
import "core:mem"
import "core:testing"

@(private)
ALLOC_SOURCE :: `{"format":"noko-plan-1","id":"w","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":{"param":"p"}}],"steps":[{"id":"s","nodeId":"n"}],"parameters":[{"name":"p","type":"text","default":"default"}]}`

@(test)
prepare_retains_only_owned_input :: proc(t: ^testing.T) {
	data: [len(ALLOC_SOURCE)]u8
	copy(data[:],ALLOC_SOURCE)
	raw := [4]u8{'t','e','s','t'}
	p, err := prepare(data[:],{{"p",string(raw[:])}},context.allocator)
	testing.expect_value(t,err.phase,.None)
	if !testing.expect(t,p != nil) {return}
	defer discard(&p)
	mem.zero_slice(data[:])
	mem.zero_slice(raw[:])
	testing.expect_value(t,string(p.schema.source),ALLOC_SOURCE)
	testing.expect_value(t,p.merged.entry.decl.id,"s")
	operand_idx := lookup_member(&p.schema,p.merged.nodes.rows[0].decl.token,"text")
	testing.expect_value(t,material(p.pool,p.references[operand_idx]),"test")
	q, other := prepare(transmute([]u8)string(ALLOC_SOURCE),nil,context.allocator)
	testing.expect_value(t,other.phase,.None)
	if !testing.expect(t,q != nil) {return}
	defer discard(&q)
	testing.expect(t,q.revision == p.revision && q.instance != p.instance)
	testing.expect_value(t,material(q.pool,q.references[operand_idx]),"default")
	discard(&q)
	testing.expect(t,q == nil)
}

@(private)
Audit_Allocator :: struct {
	count, fail_at, live: int,
	sizes: [3]int,
	uncleared: bool,
}

@(private)
audit_alloc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
                    old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte,mem.Allocator_Error) {
	a := (^Audit_Allocator)(data)
	#partial switch mode {
	case .Alloc,.Alloc_Non_Zeroed:
		a.count += 1
		if a.count == a.fail_at {return nil,.Out_Of_Memory}
		a.sizes[a.live] = size
		a.live += 1
	case .Free:
		if old_memory != nil {
			a.live -= 1
			for b in ([^]u8)(old_memory)[:a.sizes[a.live]] {
				if b != 0 {a.uncleared = true; break}
			}
		}
	}
	return runtime.heap_allocator_proc(nil,mode,size,alignment,old_memory,old_size,loc)
}

@(test)
prepare_allocation_boundaries :: proc(t: ^testing.T) {
	for i in 1..=4 {
		state := Audit_Allocator{fail_at=i}
		a := mem.Allocator{procedure=audit_alloc,data=&state}
		p,err := prepare(transmute([]u8)string(ALLOC_SOURCE),nil,a)
		if i <= 3 {
			testing.expect(t,p == nil && err.phase == .Out_Of_Memory)
		} else {
			testing.expect(t,p != nil && err.phase == .None)
			discard(&p)
		}
		testing.expect(t,state.live == 0 && !state.uncleared)
	}
}

@(test)
prepare_rejects_shadowed_unknown_parameter :: proc(t: ^testing.T) {
	input := `{"format":"noko-plan-1","id":"root","extends":"b","entryStepId":"s",
	"nodes":[{"id":"n","kind":"pass"}],"steps":[{"id":"s","nodeId":"n"}],
	"bases":[{"id":"b","nodes":[{"id":"n","kind":"literal","text":{"param":"absent"}}]}]}`
	p,err := prepare(transmute([]u8)input,nil,context.allocator)
	defer discard(&p)
	testing.expect(t,p == nil && err.phase == .Missing_Parameter)
	testing.expect_value(t,input[err.offset:][:8],`"absent"`)
}
