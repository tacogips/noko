#+test
package flowplan

import "core:strings"
import "core:testing"

bundle_test_bytes :: proc(s: string) -> []u8 { return transmute([]u8)s }

@(test)
bundle_resolves_exact_payload_and_escapes_prompt :: proc(t: ^testing.T) {
	source := `{"format":"noko-local-v1","id":"demo","entryStepId":"s","nodes":[{"id":"n","nodeFile":"nodes/n.json"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`
	assets := [?]Bundle_Asset{
		{path = "nodes/n.json", bytes = bundle_test_bytes(`{"id":"n","kind":"literal","promptTemplateFile":"text"}`)},
		{path = "text", bytes = bundle_test_bytes("a\"\\\n日本語")},
	}
	projected, err := resolve_bundle(bundle_test_bytes(source),assets[:],context.allocator)
	defer delete(projected)
	testing.expect_value(t,err,Bundle_Error.None)
	testing.expect_value(t,string(projected[:]),`{"format":"noko-local-v1","id":"demo","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"a\"\\\n日本語"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`)
	plan, diagnostic := compile(projected[:],nil,context.allocator)
	defer release(&plan)
	testing.expect_value(t,diagnostic.code,Code.None)
}

@(test)
bundle_resolver_refuses_invalid_references :: proc(t: ^testing.T) {
	for stub in ([?]string{
		`{"id":"n","nodeFile":"missing"}`,
		`{"id":"n","nodeFile":"/node"}`,
		`{"id":"n","nodeFile":"../node"}`,
		`{"id":"n","nodeFile":"./node"}`,
		`{"id":"n","nodeFile":"node","node\u0046ile":"node"}`,
		`{"id":"n","nodeFile":"node","kind":"literal"}`,
		`{"id":"n","kind":"literal","promptTemplateFile":"missing"}`,
		`{"id":"n","kind":"literal","promptTemplateFile":"file","text":"shadow"}`,
		`{"id":"n","nodeFile":"dir"}`,
		`{"id":"n","kind":"command","executable":"file","command":{"argv":["/usr/bin/true"],"output":"status"}}`,
	}) {
		source := strings.concatenate({`{"nodes":[`,stub,"]}"})
		defer delete(source)
		assets := [?]Bundle_Asset{{path = "dir", directory = true},{path = "file"},{path = "node", bytes = bundle_test_bytes(`{"id":"n","kind":"literal","text":"ok"}`)}}
		out, err := resolve_bundle(bundle_test_bytes(source),assets[:],context.allocator)
		testing.expectf(t,out == nil && err == .Invalid,"accepted %s",stub)
		delete(out)
	}
	for payload in ([?]string{`{"id":"m","kind":"literal","text":"wrong ID"}`,`{"id":"n","nodeFile":"node"}`,`{"id":"n","kind":`}) {
		assets := [?]Bundle_Asset{{path = "node", bytes = bundle_test_bytes(payload)}}
		out, err := resolve_bundle(bundle_test_bytes(`{"nodes":[{"id":"n","nodeFile":"node"}]}`),assets[:],context.allocator)
		testing.expect(t,out == nil && err == .Invalid)
		delete(out)
	}
}

@(test)
bundle_projection_checks_expansion_limit :: proc(t: ^testing.T) {
	stub := `{"id":"n","kind":"literal","promptTemplateFile":"prompt"}`
	source := [dynamic]u8{}
	defer delete(source)
	_, _ = append(&source,..bundle_test_bytes(`{"nodes":[`))
	for i in 0..<512 {
		if i > 0 { _, _ = append(&source,',') }
		_, _ = append(&source,..bundle_test_bytes(stub))
	}
	_, _ = append(&source,..bundle_test_bytes("]}"))
	prompt := [4096]u8{}
	for &c in prompt { c = 'x' }
	assets := [?]Bundle_Asset{{path = "prompt", bytes = prompt[:]}}
	out, err := resolve_bundle(source[:],assets[:],context.allocator)
	defer delete(out)
	testing.expect(t,out == nil && err == .Limit)
}
