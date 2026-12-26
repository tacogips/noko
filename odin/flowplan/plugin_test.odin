#+test
package flowplan

import "core:strings"
import "core:testing"
import ds "../datastep"

@(private = "file")
source_of :: proc(node: string, format := "noko-plan-2") -> string {
	return strings.concatenate({`{"format":"`, format, `","id":"t","entryStepId":"s","nodes":[{"id":"s","kind":"literal","text":"hi"},{"id":"p",`,
		node, `}],"steps":[{"id":"s","nodeId":"s"},{"id":"p","nodeId":"p"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"p"}}]}`}, context.temp_allocator)
}

@(private = "file")
code_of :: proc(source: string, kinds: bit_set[Node_Kind; u16] = {.Plugin}) -> Code {
	plan, d := compile(transmute([]u8)source, nil, context.allocator)
	if d.code != .None {return d.code}
	defer release(&plan)
	return admit(&plan, {roles = {.Compute}, kinds = kinds, agent = true, command = true}).code
}

@(private = "file")
BASE :: `"kind":"plugin","plugin":{"id":"acme/send"}`
@(private = "file")
DIGEST :: "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

@(test)
plugin_nodes_have_a_closed_schema :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	good := [?]string {
		BASE,
		`"kind":"plugin","plugin":{"id":"send"}`,
		`"kind":"plugin","plugin":{"id":"send","version":"1.0.0","integrityDigest":"` + DIGEST + `","timeoutMs":3600000,"inputAs":"text","repeatable":true}`,
	}
	for node in good {testing.expectf(t, code_of(source_of(node)) == .None, "refused: %s", node)}
	bad := [?]string {
		`"kind":"plugin"`,
		`"kind":"plugin","plugin":{}`,
		`"kind":"plugin","plugin":{"id":""}`,
		`"kind":"plugin","plugin":{"id":"-a"}`,
		`"kind":"plugin","plugin":{"id":"A"}`,
		`"kind":"plugin","plugin":{"id":"a/b/c"}`,
		`"kind":"plugin","plugin":{"id":"a/"}`,
		`"kind":"plugin","plugin":{"id":1}`,
		`"kind":"plugin","plugin":{"id":"a","version":""}`,
		`"kind":"plugin","plugin":{"id":"a","version":1}`,
		`"kind":"plugin","plugin":{"id":"a","integrityDigest":"ab"}`,
		`"kind":"plugin","plugin":{"id":"a","timeoutMs":0}`,
		`"kind":"plugin","plugin":{"id":"a","timeoutMs":3600001}`,
		`"kind":"plugin","plugin":{"id":"a","inputAs":"xml"}`,
		`"kind":"plugin","plugin":{"id":"a","repeatable":1}`,
		`"kind":"plugin","plugin":{"id":"a","args":[]}`,
		BASE + `,"text":"x"`,
	}
	for node in bad {testing.expectf(t, code_of(source_of(node)) != .None, "accepted: %s", node)}

	source := source_of(BASE)
	plan, d := compile(transmute([]u8)source, nil, context.allocator)
	testing.expect_value(t, d.code, Code.None)
	defer release(&plan)
	view, ok := plugin(&plan, 1)
	testing.expect(t, ok && view.id == "acme/send" && view.version == "" && view.integrity == "" &&
		view.timeout_ms == 0 && view.input_as == ds.Input_As.Json && !view.repeatable)
	_, other := plugin(&plan, 0)
	testing.expect(t, !other)
	counted, _ := summary(&plan)
	testing.expect_value(t, counted.plugins, u32(1))
}

@(test)
plugin_nodes_are_gated :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	testing.expect_value(t, code_of(source_of(BASE)), Code.None)
	// A profile without the kind denies it, whatever else it allows.
	testing.expect_value(t, code_of(source_of(BASE), {}), Code.Denied)
	testing.expect_value(t, code_of(source_of(BASE), {.Data, .Sleep}), Code.Denied)
	testing.expect(t, code_of(source_of(BASE, "noko-plan-1")) != .None)
	testing.expect(t, code_of(source_of(BASE, "noko-local-v1")) != .None)
}

@(test)
a_plugin_node_takes_no_agent_sandbox :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	testing.expect(t, code_of(source_of(BASE + `,"agentSandbox":"read-only"`)) != .None)
}
