#+test
package workflowdescription

import "core:mem"
import "core:strings"
import "core:testing"
import fp "../flowplan"

@(private="file")
SOURCE :: `{"format":"noko-plan-1","id":"w","entryStepId":"s","nodes":[{"text":"a\u00e9\n","kind":"literal","id":"n","role":"compute"}],"steps":[{"nodeId":"n","id":"s"}],"transitions":[]}`

@(private="file")
NODE :: "{\"id\":\"n\",\"kind\":\"literal\",\"text\":\"a\u00e9\\n\"}"

@(private="file")
WORKFLOW :: `{"defaults":{},"entryStepId":"s","format":"noko-plan-1","id":"w","nodes":[` + NODE + `],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`

@(private="file")
AGENT :: `{"format":"noko-local-v1","id":"w","entryStepId":"s","nodes":[{"id":"l","kind":"literal","text":"x"},{"id":"n","kind":"agent"}],"steps":[{"id":"s","nodeId":"l"},{"id":"t","nodeId":"n"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"t"}}]}`

@(private="file")
ALL :: Rights{read = true, source = true}

@(private="file")
subject :: proc(source: []u8) -> Subject {
	return {found = true, current = true, active = true, id = "w", sequence = 7, source = source}
}

@(private="file")
bytes :: proc(text: string) -> []u8 {
	return transmute([]u8)strings.clone(text, context.temp_allocator)
}

@(private="file")
expect_report :: proc(t: ^testing.T, args: []string, source, want: string, loc := #caller_location) {
	request, parsed := parse(args, context.allocator)
	testing.expect_value(t, parsed, Parse_Result.Ok, loc = loc)
	report, refusal := describe(request, ALL, subject(bytes(source)), context.allocator)
	defer release(&report)
	testing.expect_value(t, refusal, Refusal.None, loc = loc)
	testing.expect_value(t, string(report.bytes[:]), want, loc = loc)
}

@(private="file")
refusal_of :: proc(args: []string, source: string, rights := ALL) -> Refusal {
	request, parsed := parse(args, context.allocator)
	if parsed != .Ok {return .Invalid_Patch}
	report, refusal := describe(request, rights, subject(bytes(source)), context.allocator)
	release(&report)
	return refusal
}

@(test)
routes_follow_argv_tokens_alone :: proc(t: ^testing.T) {
	claimed := [][]string{
		{"usage"}, {"usage", "w"}, {"status", "w"}, {"status", "--bogus"}, {"status", "w", "--help"},
		{"inspect", "w", "--scope", "auto"}, {"inspect", "--output=json", "w"}, {"inspect", "--structure"},
	}
	declined := [][]string{
		{}, {"status"}, {"status", "--help"}, {"status", "-h"}, {"status", "w", "--store", "r"},
		{"status", "--run-id=7", "w"}, {"status", "--store=r"}, {"inspect"}, {"inspect", "w"},
		{"inspect", "a", "b"}, {"inspect", "--help"}, {"inspect", "--file", "w", "--output", "json"},
		{"inspect", "--check-agent=1", "--scope", "auto"}, {"validate", "w"}, {"usages", "w"},
	}
	for args in claimed {testing.expectf(t, claims(args), "claimed %v", args)}
	for args in declined {testing.expectf(t, !claims(args), "declined %v", args)}
}

@(test)
grammar_is_closed :: proc(t: ^testing.T) {
	request, ok := parse({"inspect", "--output", "json", "w", "--output=jsonl", "--strict-host", "--strict-host"}, context.allocator)
	testing.expect(t, ok == .Ok && request.format == .Jsonl && request.strict_host && request.id == "w")
	refused := [][]string{
		{"usage"}, {"usage", "a", "b"}, {"usage", "../a"}, {"usage", "a/b/1"}, {"usage", "w", "--scope", "bad", "--scope", "auto"},
		{"usage", "w", "--output", "yaml"}, {"usage", "w", "--working-dir"}, {"usage", "w", "--host="},
		{"usage", "w", "--structure=1"}, {"usage", "w", "--mutable"}, {"usage", "w", "--session-store", "x"},
		{"usage", "w", "-x"}, {"status", "w", "--structure"}, {"status", "w", "--executable"},
		{"status", "w", "--node-patch", "{}"}, {"usage", "w", "--node-patch", "[]"},
		{"usage", "w", "--node-patch", `{"n":{"model":null}}`}, {"usage", "w", "--node-patch", `{"n":{"model":" "}}`},
		{"usage", "w", "--node-patch", `{"n":{"other":"x"}}`}, {"usage", "w", "--node-patch", `{"n":{},"n":{}}`},
		{"usage", "w", "--node-patch", `{"n":{"effort":"max"}}`}, {"usage", "w", "--node-patch", `{} x`},
		{"usage", "w", "--node-patch", "{", "--node-patch", "{}"},
	}
	for args in refused {
		_, result := parse(args, context.allocator)
		testing.expectf(t, result == .Usage, "refused %v", args)
	}
}

@(test)
projections_are_canonical :: proc(t: ^testing.T) {
	expect_report(t, {"usage", "w", "--output", "json"}, SOURCE, WORKFLOW + "\n")
	expect_report(t, {"inspect", "w", "--output", "jsonl"}, SOURCE, WORKFLOW + "\n")
	expect_report(t, {"usage", "w", "--structure", "--node-patch", "{}", "--output", "json"}, SOURCE,
		`{"id":"w","nodes":[` + NODE + `],"steps":[{"id":"s","nodeId":"n"}]}` + "\n")
	expect_report(t, {"usage", "w", "--node-patch", `{"n":{"model":" m ","executionBackend":"museAcpAgent"}}`, "--output", "json"}, SOURCE,
		`{"nodePayloads":{"n":{"executionBackend":"muse-acp-agent","kind":"literal","model":"m","role":"compute","text":"a` + "\u00e9" + `\n"}},"workflow":` + WORKFLOW + "}\n")
	expect_report(t, {"status", "w", "--output", "json"}, SOURCE,
		`{"active":true,"digest":"0000000000000000000000000000000000000000000000000000000000000000","id":"w","name":"w","revision":7,"sourceKind":"user","sourcePackage":null,"sourceScope":null}` + "\n")
	expect_report(t, {"usage", "w", "--structure"}, AGENT,
		"{\n  \"id\": \"w\",\n  \"nodes\": [\n    {\n      \"id\": \"l\",\n      \"kind\": \"literal\",\n      \"text\": \"x\"\n    },\n    {\n      \"agentSandbox\": \"danger-full-access\",\n      \"id\": \"n\",\n      \"kind\": \"agent\"\n    }\n  ],\n  \"steps\": [\n    {\n      \"id\": \"s\",\n      \"nodeId\": \"l\"\n    },\n    {\n      \"id\": \"t\",\n      \"nodeId\": \"n\"\n    }\n  ]\n}\n")
}

@(test)
refusals_follow_the_guard_order :: proc(t: ^testing.T) {
	testing.expect_value(t, refusal_of({"usage", "w"}, SOURCE, {read = true}), Refusal.Unauthorized)
	testing.expect_value(t, refusal_of({"usage", "w"}, SOURCE, {source = true}), Refusal.Unauthorized)
	testing.expect_value(t, refusal_of({"usage", "w", "--scope", "user"}, SOURCE), Refusal.Hidden)
	testing.expect_value(t, refusal_of({"status", "w", "--scope", "project"}, SOURCE), Refusal.Hidden)
	testing.expect_value(t, refusal_of({"usage", "other"}, SOURCE), Refusal.Hidden)
	testing.expect_value(t, refusal_of({"usage", "w"}, "{}"), Refusal.Invalid)
	testing.expect_value(t, refusal_of({"status", "w"}, "not json"), Refusal.Invalid)
	// A step that names an absent node is an invalid reference on every verb.
	dangling, _ := strings.replace(SOURCE, `"nodeId":"n"`, `"nodeId":"z"`, 1, context.temp_allocator)
	testing.expect_value(t, refusal_of({"usage", "w"}, dangling), Refusal.Invalid)
	testing.expect_value(t, refusal_of({"status", "w"}, dangling), Refusal.Invalid)
	testing.expect_value(t, refusal_of({"usage", "w", "--node-patch", `{"absent":{}}`}, SOURCE), Refusal.Unknown_Node)
	testing.expect_value(t, refusal_of({"usage", "w", "--node-patch", `{"n":{"model":"m"},"z":{}}`}, SOURCE), Refusal.Unknown_Node)
	testing.expect_value(t, refusal_of({"usage", "w", "--node-patch", `{"n":{"sandbox":{}}}`}, SOURCE), Refusal.Unsupported_Sandbox)
	testing.expect_value(t, refusal_of({"usage", "w", "--executable", "--node-patch", `{"n":{"model":"m"}}`}, SOURCE), Refusal.Unsupported_Executable)
	testing.expect_value(t, refusal_of({"usage", "w", "--executable", "--node-patch", "{}"}, SOURCE), Refusal.None)
	testing.expect_value(t, refusal_of({"usage", "w", "--executable"}, AGENT), Refusal.Not_Executable)
	testing.expect_value(t, refusal_of({"usage", "w", "--host", "far", "--strict-host"}, SOURCE), Refusal.Host_Unavailable)
	testing.expect_value(t, refusal_of({"usage", "w", "--host", "localhost", "--strict-host"}, SOURCE), Refusal.None)

	stale := subject(bytes(SOURCE))
	stale.current = false
	elsewhere := subject(bytes(SOURCE))
	elsewhere.authority[0] = 1
	inactive := subject(bytes(SOURCE))
	inactive.active = false
	for observed, i in ([]Subject{stale, elsewhere, inactive}) {
		report, refusal := describe({verb = .Usage, id = "w"}, ALL, observed, context.allocator)
		release(&report)
		testing.expect_value(t, refusal, Refusal.Inactive if i == 2 else Refusal.Hidden)
	}
	report, refusal := describe({verb = .Status, id = "w", format = .Json}, ALL, inactive, context.allocator)
	defer release(&report)
	testing.expect(t, refusal == .None && strings.has_prefix(string(report.bytes[:]), `{"active":false,`))
}

@(test)
frozen_models_and_backend_changes_apply_to_payload_objects :: proc(t: ^testing.T) {
	cases := []struct {payload, patch: string, want: Refusal, result: string}{
		{`{"n":{"model":"old","modelFreeze":true}}`, `{"n":{"model":"new"}}`, .Frozen_Model, ""},
		{`{"n":{"model":"old","modelFreeze":true}}`, `{"n":{"model":" old "}}`, .None, `{"n":{"model":"old","modelFreeze":true}}`},
		{`{"n":{"agentSandbox":"read-only"}}`, `{"n":{"executionBackend":"official/openai-sdk"}}`, .None, `{"n":{"executionBackend":"official/openai-sdk"}}`},
		{`{"n":{"agentSandbox":"read-only"}}`, `{"n":{"executionBackend":"codex-agent","effort":"low"}}`, .None, `{"n":{"agentSandbox":"read-only","effort":"low","executionBackend":"codex-agent"}}`},
	}
	for c in cases {
		payloads, e1 := parse_document(c.payload, context.allocator)
		patch, e2 := parse_document(c.patch, context.allocator)
		testing.expect(t, e1 == .None && e2 == .None)
		testing.expect_value(t, apply_patch(&payloads.root, patch.root), c.want)
		if c.want == .None {
			w: Writer
			encode(&w, payloads.root, false, 0)
			testing.expect_value(t, string(w.bytes[:]), c.result)
			delete(w.bytes)
		}
		destroy_document(&payloads)
		destroy_document(&patch)
	}
}

@(private="file")
Failing :: struct {backing: mem.Allocator, remaining: int}

@(private="file")
failing_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	f := cast(^Failing)data
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if f.remaining == 0 {return nil, .Out_Of_Memory}
		f.remaining -= 1
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(test)
every_failed_allocation_publishes_nothing :: proc(t: ^testing.T) {
	request := Request{verb = .Usage, id = "w", has_patch = true, patch = `{"n":{"model":"m"}}`}
	source := bytes(SOURCE)
	for limit in 0 ..< 1000 {
		f := Failing{context.allocator, limit}
		report, refusal := describe(request, ALL, subject(source), {failing_proc, &f})
		if refusal == .None {
			testing.expect(t, limit > 0 && len(report.bytes) > 0)
			release(&report)
			return
		}
		testing.expect_value(t, refusal, Refusal.Out_Of_Memory)
		testing.expect_value(t, len(report.bytes), 0)
		release(&report)
	}
	testing.expect(t, false, "allocation failures never ended")
}

@(private="file")
AGENTS :: `{"format":"noko-plan-1","id":"w","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"x"},{"id":"a","kind":"agent"},{"id":"r","kind":"agent","agentSandbox":"read-only"}],"steps":[{"id":"s","nodeId":"n"},{"id":"a","nodeId":"a"},{"id":"r","nodeId":"r"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"a"}},{"fromStepId":"a","target":{"kind":"local","toStepId":"r"}}]}`

@(private="file")
described :: proc(t: ^testing.T, patch, want: string, loc := #caller_location) {
	request := Request{verb = .Usage, id = "w", format = .Json, has_patch = true, patch = patch}
	report, refusal := describe(request, ALL, subject(bytes(AGENTS)), context.allocator)
	defer release(&report)
	testing.expect_value(t, refusal, Refusal.None, loc = loc)
	testing.expectf(t, strings.has_prefix(string(report.bytes[:]), want), "T17-effective: %s", string(report.bytes[:]), loc = loc)
}

@(test)
descriptions_show_the_effective_access_level :: proc(t: ^testing.T) {
	// Omitted resolves to the default, stated stays, a literal node gets nothing.
	described(t, `{}`,
		`{"nodePayloads":{"a":{"agentSandbox":"danger-full-access","kind":"agent"},"n":{"kind":"literal","text":"x"},"r":{"agentSandbox":"read-only","kind":"agent"}},` +
		`"workflow":{"defaults":{},"entryStepId":"s","format":"noko-plan-1","id":"w","nodes":[{"id":"n","kind":"literal","text":"x"},{"agentSandbox":"danger-full-access","id":"a","kind":"agent"},{"agentSandbox":"read-only","id":"r","kind":"agent"}]`)
	// A patch of another field never widens a stated value; only a patch that
	// states the wider value does.
	described(t, `{"r":{"model":"m","executionBackend":"codex-agent"}}`,
		`{"nodePayloads":{"a":{"agentSandbox":"danger-full-access","kind":"agent"},"n":{"kind":"literal","text":"x"},"r":{"agentSandbox":"read-only","executionBackend":"codex-agent","kind":"agent","model":"m"}},`)
	described(t, `{"a":{"executionBackend":"official/openai-sdk"},"r":{"agentSandbox":"danger-full-access"}}`,
		`{"nodePayloads":{"a":{"executionBackend":"official/openai-sdk","kind":"agent"},"n":{"kind":"literal","text":"x"},"r":{"agentSandbox":"danger-full-access","kind":"agent"}},`)
}

@(test)
sandbox_selectors_are_closed :: proc(t: ^testing.T) {
	accepted := []struct {decl: string, want: Sandbox_Selection}{
		{`{}`, {backend = .Auto}},
		{`{"backend":"seatbelt"}`, {backend = .Seatbelt}},
		{`{"backend":"bubblewrap"}`, {backend = .Bubblewrap}},
		{`{"backend":"container"}`, {backend = .Container}},
		{`{"backend":"container","container":"default"}`, {backend = .Container, selector = .Default}},
		{`{"backend":"container","container":{}}`, {backend = .Container, selector = .Default}},
		{`{"backend":"container","container":{"runtime":"default"}}`, {backend = .Container, selector = .Default}},
		{`{"backend":"container","container":{"runtime":"auto"}}`, {backend = .Container, selector = .Auto}},
		{`{"backend":"container","container":{"runtime":"docker","image":"registry.local/a:tag"}}`,
			{backend = .Container, selector = .Docker, image = "registry.local/a:tag"}},
		{`{"backend":"container","container":{"runtime":"podman","runnerPath":"/opt/bin/runner"}}`,
			{backend = .Container, selector = .Podman, runner = "/opt/bin/runner"}},
		{`{"backend":"container","container":{"runtime":"apple-container"},"ephemeralHome":true}`,
			{backend = .Container, selector = .Apple_Container, ephemeral_home = true}},
		{`{"backend":"container","container":{"profile":"work_1","image":"registry.local/fixture"}}`,
			{backend = .Container, selector = .Profile, profile = "work_1", image = "registry.local/fixture"}},
	}
	for entry in accepted {
		doc, err := parse_document(entry.decl, context.allocator)
		defer destroy_document(&doc)
		selection, valid := sandbox_selection(doc.root)
		testing.expect(t, err == .None && valid, entry.decl)
		testing.expect_value(t, selection, entry.want)
	}
	for decl in ([]string{
		`null`, `{"backend":"host"}`, `{"backend":null}`, `{"backend":"seatbelt","container":{}}`,
		`{"backend":"container","container":null}`, `{"backend":"container","container":{"image":null}}`,
		`{"backend":"container","container":{"runtime":"default","image":"fixture"}}`,
		`{"backend":"container","container":{"runtime":"auto","profile":"team"}}`,
		`{"backend":"container","container":{"profile":"docker"}}`,
		`{"backend":"container","container":{"profile":"../project"}}`,
		`{"backend":"container","container":{"image":"--flag"}}`,
		`{"backend":"container","container":{"image":"image\u00a0space"}}`,
		`{"backend":"container","container":{"runnerPath":"path/runner"}}`,
		`{"backend":"container","container":{"runnerPath":"/path/../runner"}}`,
		`{"backend":"container","container":{"mounts":[]}}`,
		`{"backend":"container","ephemeralHome":true,"credentials":[]}`,
		`{"backend":"container","environment":["FIXTURE"]}`, `{"ephemeralHome":true}`,
		`{"backend":"container","unknown":true}`,
	}) {
		doc, err := parse_document(decl, context.allocator)
		defer destroy_document(&doc)
		_, valid := sandbox_selection(doc.root)
		testing.expect(t, err == .None && !valid, decl)
	}
}

@(test)
effective_allocation_failures_leave_source_and_output_intact :: proc(t: ^testing.T) {
	original := subject(bytes(AGENT))
	base, d := fp.compile_checked(original.source, nil, context.allocator)
	if !testing.expect_value(t, d.code, fp.Code.None) {return}
	info, ok := fp.summary(&base)
	if !testing.expect(t, ok) {fp.release(&base); return}
	original.digest = info.revision
	fp.release(&base)
	request := Request{
		verb = .Usage, id = "w", executable = true, strict_host = true, has_patch = true,
		patch = `{"n":{"agentSandbox":"read-only","sandbox":{"backend":"container","container":{}}}}`,
	}
	inventory := Inventory{
		available = true, key = {.Registered, {}, original.id, original.sequence, original.digest},
		caps = {roles = {.Compute, .Assistant}, agent = true},
		agent = {
			backend = "claude-code-agent", default_model = original.id, access = {.Read_Only},
			sandboxes = {{backend = .Container, selector = .Default}},
		},
		host = {available = true},
	}
	for limit in 0 ..< 1000 {
		f := Failing{context.allocator, limit}
		report, refusal := describe_checked(request, ALL, original, inventory, {failing_proc, &f})
		testing.expect_value(t, string(original.source), AGENT)
		if refusal == .None {
			testing.expect(t, limit > 0 && len(report.bytes) > 0)
			release(&report)
			return
		}
		testing.expect_value(t, refusal, Refusal.Out_Of_Memory)
		testing.expect(t, len(report.bytes) == 0 && len(report.warning_bytes) == 0)
		release(&report)
	}
	testing.expect(t, false, "allocation failures never ended")
}
