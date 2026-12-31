#+test
package flowplan

import "base:runtime"
import "core:mem"
import "core:fmt"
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

@(private)
VARIANT_NAMES :: [6][2]string{
	{"config","config"}, {"bases","bases"}, {"stdoutSchema","stdoutSchema"},
	{"parameters","parameters"}, {"param",`p\u0061ram`}, {"promptVariants","promptVariants"},
}

@(private)
variant_source :: proc(name, member, operand: string, replaced: bool = false) -> string {
	node := fmt.tprintf("%s%s%s%s%s%s%s", `{"id":"n","kind":"agent","promptVariants":{"`,name,`":{"`,member,`":`,operand,`}}}`)
	if replaced {
		return fmt.tprintf("%s%s%s",`{"format":"noko-plan-1","id":"w","extends":"base","entryStepId":"s",
		"nodes":[{"id":"n","kind":"agent"}],"steps":[{"id":"s","nodeId":"n"}],
		"parameters":[{"name":"p","type":"text","default":"default"}],
		"bases":[{"id":"base","nodes":[`,node,`]}]}`)
	}
	return fmt.tprintf("%s%s%s",`{"format":"noko-plan-1","id":"w","entryStepId":"seed","nodes":[{"id":"seed","kind":"literal","text":"seed"},`,node,`],
	"steps":[{"id":"seed","nodeId":"seed"},{"id":"s","nodeId":"n","input":{"kind":"constant","value":"base"}},
	{"id":"alias","nodeId":"n","input":{"kind":"constant","value":"alias-base"}}],
	"transitions":[{"fromStepId":"seed","target":{"kind":"local","toStepId":"s"}},{"fromStepId":"s","target":{"kind":"local","toStepId":"alias"}}],
	"parameters":[{"name":"p","type":"text","default":"default"}]}`)
}

@(test)
authored_variant_names_do_not_change_binding_semantics :: proc(t: ^testing.T) {
	for name in VARIANT_NAMES {
		for member in ([?]string{"prompt","promptTemplate"}) {
			for operand in ([?][2]string{{`"literal"`,"literal"},{`{"param":"p"}`,"bound"}}) {
				source := variant_source(name[1],member,operand[0])
				data, alloc := make([]u8,len(source),context.allocator)
				if !testing.expect_value(t,alloc,mem.Allocator_Error.None) {return}
				defer delete(data,context.allocator)
				copy(data,source)
				plan, d := compile(data,{{"p","bound"}},context.allocator)
				defer release(&plan)
				if !testing.expect_value(t,d.code,Code.None) {continue}
				mem.zero_slice(data)
				choice, found := select_prompt_variant(&plan,1,name[0])
				again, retained := select_prompt_variant(&plan,1,name[0])
				prompt, ok := variant_prompt(&plan,choice,1,"n")
				testing.expect(t,found && retained && again == choice && ok && prompt == operand[1])
				_, wrong_step := variant_prompt(&plan,choice,2,"n")
				_, wrong_node := variant_prompt(&plan,choice,1,"alias")
				testing.expect(t,!wrong_step && !wrong_node)
				base, projected := project(&plan,1,"incoming")
				alias, alias_projected := project(&plan,2,"incoming")
				testing.expect(t,projected.code == .None && base.first == "base")
				testing.expect(t,alias_projected.code == .None && alias.first == "alias-base")
			}
			for replaced in ([?]bool{false,true}) {
				bad := variant_source(name[1],member,`{"param":"absent"}`,replaced)
				refused,d := compile(transmute([]u8)bad,nil,context.allocator)
				defer release(&refused)
				testing.expect(t,refused == nil && d.code == .Missing_Parameter)
				testing.expect_value(t,bad[d.at.offset:][:8],`"absent"`)
			}
		}
	}
}

@(test)
authored_variant_schema_is_closed_and_bounded :: proc(t: ^testing.T) {
	prefix :: `{"format":"noko-plan-1","id":"w","entryStepId":"seed",
	"nodes":[{"id":"seed","kind":"literal","text":"seed"},{"id":"n","kind":"agent","promptVariants":`
	suffix :: `}],"steps":[{"id":"seed","nodeId":"seed"},{"id":"s","nodeId":"n"}],
	"transitions":[{"fromStepId":"seed","target":{"kind":"local","toStepId":"s"}}]}`
	for malformed in ([?]string{
		`{}`, `[]`, `{"name":{}}`, `{"name":{"prompt":""}}`,
		`{"name":{"prompt":"a","promptTemplate":"b"}}`, `{"name":{"prompt":"a","role":"reviewer"}}`,
		`{"name":{"prompt":"a"},"\u006eame":{"prompt":"b"}}`, `{"../escape":{"prompt":"a"}}`,
	}) {
		source := fmt.tprintf("%s%s%s",prefix,malformed,suffix)
		plan,d := compile(transmute([]u8)source,nil,context.allocator)
		defer release(&plan)
		testing.expect(t,plan == nil && d.code != .None)
	}
	choices: [4096]u8
	used := copy(choices[:],"{")
	for k in 0..=MAX_PROMPT_VARIANTS {
		if k != 0 {choices[used] = ','; used += 1}
		entry := fmt.tprintf("%s%d%s",`"name`,k,`":{"prompt":"x"}`)
		used += copy(choices[used:],entry)
		if k >= MAX_PROMPT_VARIANTS-1 {
			choices[used] = '}'
			source := fmt.tprintf("%s%s%s",prefix,string(choices[:used+1]),suffix)
			plan,d := compile(transmute([]u8)source,nil,context.allocator)
			defer release(&plan)
			testing.expect_value(t,d.code,Code.None if k == MAX_PROMPT_VARIANTS-1 else .Count_Limit)
		}
	}
}
