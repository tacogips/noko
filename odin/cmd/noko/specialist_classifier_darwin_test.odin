#+test
#+build darwin
package main

import "../../agentaccess"
import transport "../../connectors/transport"
import flowrun "../../flowrun"
import "core:crypto/cert_store"
import "core:encoding/json"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"

// tests/specialist_classifier/check.py starts this exact leaf entry in a fresh
// process. The only injected capability is host-specific loopback TLS.
@(test)
classifier_specialist_cli_loopback :: proc(t: ^testing.T) {
	input_path := posix.getenv("NOKO_CLASSIFIER_TEST_INPUT")
	if input_path == nil {
		testing.expect_value(t, specialist_jobs_main({"serve", "--help"}), 0)
		return
	}
	raw, read := os.read_entire_file(string(input_path), context.temp_allocator)
	if !testing.expect(t, read == nil) {return}
	input: struct {
		port: int,
		ca: string,
		argv: []string,
		expect: int,
	}
	if !testing.expect(t, json.unmarshal(raw, &input, allocator = context.temp_allocator) == nil &&
		input.port > 0 && input.port <= 65535 && len(input.argv) > 0) {return}
	roots: cert_store.Store
	cert_store.init(&roots)
	defer cert_store.destroy(&roots)
	pem, cert_error := os.read_entire_file(input.ca, context.temp_allocator)
	if !testing.expect(t, cert_error == nil && cert_store.append_pem(&roots, pem) == nil) {return}
	grants := [1]transport.Test_Grant{{host = "matrix.example.test", address = {127, 0, 0, 1}, port = u16(input.port)}}
	setup := transport.Test_Setup{grants = grants[:], roots = &roots}
	// lifetime: the test owns setup until the command joins both lanes.
	spec_matrix_transport_test = &setup
	defer spec_matrix_transport_test = nil
	argv, unmade := make([]string, len(input.argv) + 2, context.temp_allocator)
	if !testing.expect(t, unmade == nil) {return}
	argv[0], argv[1] = "noko", "specialist"
	copy(argv[2:], input.argv)
	filled, refused := model_args_apply(argv)
	if !testing.expect_value(t, refused, 0) {return}
	testing.expect_value(t, specialist_jobs_main(filled[2:]), input.expect)
}

@(private = "file")
CLASSIFIER_GRAPH :: `{"format":"noko-local-v1","id":"triage","entryStepId":"s1","nodes":[{"id":"ask","kind":"literal","text":"instructions\n{{message}}"},{"id":"agent","kind":"agent"}],"steps":[{"id":"s1","nodeId":"ask"},{"id":"s2","nodeId":"agent"}],"transitions":[{"fromStepId":"s1","target":{"kind":"local","toStepId":"s2"}}]}`

@(test)
classifier_admission_checks_shape_and_effective_agent_access :: proc(t: ^testing.T) {
	body := "hello \"there\"\n{{message}}"
	want := "instructions\n" + `"hello \"there\"\n{{message}}"`
	for access in ([]string{"", "read-only", "workspace-write", "danger-full-access"}) {
		wire := CLASSIFIER_GRAPH
		if access != "" {
			agent, unmade := strings.concatenate({`"kind":"agent","agentSandbox":"`, access, `"`}, context.temp_allocator)
			if !testing.expect(t, unmade == nil) {return}
			edited, replaced := strings.replace_all(wire, `"kind":"agent"`, agent, context.temp_allocator)
			if !testing.expect(t, replaced) {return}
			wire = edited
		}
		source := transmute([]u8)wire
		plan, compiled := flowrun.plan_compile(source, context.allocator)
		if !testing.expect_value(t, compiled, flowrun.Code.None) {return}
		prepared := Spec_Prepared{plan = plan, has_grant = true,
			grant = {executable = "/private/claude", home = "/private/home", working_dir = "/private/work"}}
		defer flowrun.plan_release(&prepared.plan)
		shape: Classifier_Shape
		message := Job_Message{text = body, classifier = &shape}
		testing.expect_value(t, classifier_fill_plan(&prepared.plan, source, &message, context.allocator), flowrun.Code.None)
		if !testing.expect(t, !message.refused) {return}
		testing.expect_value(t, flowrun.plan_literal(prepared.plan, prepared.plan.entry), want)
		testing.expect_value(t, shape.access.source, agentaccess.Source.Stated if access != "" else agentaccess.Source.Default)
		testing.expect(t, !classifier_locked(&prepared))
		flowrun.plan_lock_access(prepared.plan)
		testing.expect(t, classifier_locked(&prepared))
		testing.expect(t, !classifier_locked(&prepared, proc "contextless" (_: flowrun.Grant_Route, _: agentaccess.Level) -> bool {return false}))
	}
	for text in ([]string{`{{message}}`, `instructions\n{{message}} extra`, `instructions {{other}}\n{{message}}`}) {
		edited, replaced := strings.replace_all(CLASSIFIER_GRAPH, `instructions\n{{message}}`, text, context.temp_allocator)
		if !testing.expect(t, replaced) {return}
		source := transmute([]u8)edited
		plan, compiled := flowrun.plan_compile(source, context.allocator)
		if !testing.expect_value(t, compiled, flowrun.Code.None) {return}
		defer flowrun.plan_release(&plan)
		shape: Classifier_Shape
		message := Job_Message{text = body, classifier = &shape}
		testing.expect_value(t, classifier_fill_plan(&plan, source, &message, context.allocator), flowrun.Code.None)
		testing.expect(t, message.refused)
	}
}

@(test)
classifier_rejects_authored_lock_and_wrong_standalone_binding :: proc(t: ^testing.T) {
	wire, edited := strings.replace_all(CLASSIFIER_GRAPH, `"kind":"agent"`, `"kind":"agent","agentSandbox":"no-tools"`, context.temp_allocator)
	if !testing.expect(t, edited) {return}
	invalid, refused := flowrun.plan_compile(transmute([]u8)wire, context.allocator)
	defer flowrun.plan_release(&invalid)
	testing.expect(t, refused != .None)

	plan, compiled := flowrun.plan_compile(transmute([]u8)string(CLASSIFIER_GRAPH), context.allocator)
	if !testing.expect_value(t, compiled, flowrun.Code.None) {return}
	defer flowrun.plan_release(&plan)
	flowrun.plan_lock_access(plan)
	prepared := Spec_Prepared{plan = plan, has_grant = true,
		grant = {executable = "/private/claude", home = "/private/home", working_dir = "/private/work", standalone = {active = true, node_id = "wrong"}}}
	testing.expect(t, !classifier_locked(&prepared))
	prepared.has_grant = false
	testing.expect(t, !classifier_locked(&prepared))
}

@(test)
classifier_rejects_added_nodes_and_nonlocal_successors :: proc(t: ^testing.T) {
	for change in ([3]struct{old, new: string}{
		{`{"id":"agent","kind":"agent"}]`, `{"id":"agent","kind":"agent"},{"id":"other","kind":"agent"}]`},
		{`{"fromStepId":"s1","target":{"kind":"local","toStepId":"s2"}}`, `{"fromStepId":"s1","target":{"kind":"local","toStepId":"s2","equals":"answer"}},{"fromStepId":"s1","target":{"kind":"local","toStepId":"s2","otherwise":true}}`},
		{`{"kind":"local","toStepId":"s2"}`, `{"kind":"fanout","workerStepId":"s2","joinStepId":"s2","items":["one"]}`},
	}) {
		wire, edited := strings.replace_all(CLASSIFIER_GRAPH, change.old, change.new, context.temp_allocator)
		if !testing.expect(t, edited) {return}
		plan, code := flowrun.plan_compile(transmute([]u8)wire, context.allocator)
		defer flowrun.plan_release(&plan)
		if code != .None {continue}
		facts: Classifier_Shape
		message := Job_Message{text = "question", classifier = &facts}
		coded := classifier_fill_plan(&plan, transmute([]u8)wire, &message, context.allocator)
		testing.expect(t, message.refused || coded != .None)
	}
}
