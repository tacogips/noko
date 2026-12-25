#+test
package flowplan

import ss "../statestep"
import "core:strings"
import "core:testing"

// A literal entry feeding one node "n" of the given kind.
@(private = "file")
source_of :: proc(node: string, format := "noko-plan-2") -> string {
	return strings.concatenate({`{"format":"`, format, `","id":"t","entryStepId":"s","nodes":[{"id":"s","kind":"literal","text":"hi"},{"id":"n",`,
		node, `}],"steps":[{"id":"s","nodeId":"s"},{"id":"n","nodeId":"n"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"n"}}]}`}, context.temp_allocator)
}

@(private = "file")
code_of :: proc(source: string, kinds: bit_set[Node_Kind; u16] = {.Records}) -> Code {
	plan, d := compile(transmute([]u8)source, nil, context.allocator)
	if d.code != .None {return d.code}
	defer release(&plan)
	return admit(&plan, {roles = {.Compute}, kinds = kinds}).code
}

@(private = "file")
RECORDS :: `"kind":"records","records":{"op":"noko/kv-get","config":{"key":"k"}}`

@(test)
records_nodes_exist_only_in_the_second_format :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	testing.expect_value(t, code_of(source_of(RECORDS)), Code.None)
	testing.expect(t, code_of(source_of(RECORDS, "noko-plan-1")) != .None)
	testing.expect(t, code_of(source_of(RECORDS, "noko-local-v1")) != .None)
	testing.expect_value(t, code_of(source_of(RECORDS), {}), Code.Denied)
}

@(test)
every_wrong_records_member_is_refused :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	bad := [?]string{
		`"kind":"records"`,
		`"kind":"records","records":{"op":"noko/kv-get"}`,
		`"kind":"records","records":{"config":{}}`,
		`"kind":"records","records":{"op":"noko/none","config":{}}`,
		`"kind":"records","records":{"op":"noko/kv-get","config":[]}`,
		`"kind":"records","records":{"op":"noko/kv-get","config":{},"inputAs":"xml"}`,
		`"kind":"records","records":{"op":"noko/kv-get","config":{},"repeatable":"yes"}`,
		`"kind":"records","records":{"op":"noko/kv-get","config":{},"extra":1}`,
		`"kind":"records","records":{"op":"noko/kv-get","config":{"kvRoot":"/x"}}`,
		`"kind":"records","records":{"op":"noko/kv-get","config":{"key":"{{a"}}`,
		RECORDS + `,"text":"x"`,
		`"kind":"literal","text":"x",` + `"records":{"op":"noko/kv-get","config":{}}`,
	}
	for node in bad {
		testing.expectf(t, code_of(source_of(node)) != .None, "accepted: %s", node)
	}
}

@(test)
the_view_holds_the_authored_step :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	source := source_of(`"kind":"records","records":{"op":"noko/page-state","config":{"action":"load","pageId":"p"},"inputAs":"text","repeatable":true}`)
	plan, d := compile(transmute([]u8)source, nil, context.allocator)
	if !testing.expect_value(t, d.code, Code.None) {return}
	defer release(&plan)
	found := 0
	for i in 0 ..< 2 {
		view, ok := records(&plan, Node_Index(i))
		if !ok {continue}
		found += 1
		testing.expect(t, view.op == .Page_State && view.input_as == .Text && view.repeatable && view.load)
		testing.expect_value(t, view.config, `{"action":"load","pageId":"p"}`)
		testing.expect_value(t, ss.op_id(view.op), "noko/page-state")
	}
	testing.expect_value(t, found, 1)
}
