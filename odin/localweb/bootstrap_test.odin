#+test
package localweb

import "core:testing"

@(private = "file")
TOKEN :: "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

@(test)
bootstrap_decision_separates_desired_and_bound_ports :: proc(t: ^testing.T) {
	absent, ok := bootstrap_decide({bound_port = 4100, capabilities = {.Workflows}})
	testing.expect(t, ok && absent.configured_port == 4100 && absent.enabled && !absent.restart_required)
	_, numbered := absent.revision.?
	testing.expect(t, !numbered)

	moved, moved_ok := bootstrap_decide({bound_port = 4100, desired = Desired{4200, true, 3}})
	testing.expect(t, moved_ok && moved.configured_port == 4200 && moved.bound_port == 4100 && moved.restart_required)
	same, same_ok := bootstrap_decide({requested_port = 4100, bound_port = 4100, desired = Desired{4100, true, 4}})
	testing.expect(t, same_ok && !same.restart_required && same.revision == u64(4))
	off, off_ok := bootstrap_decide({bound_port = 4100, desired = Desired{4100, false, 5}})
	testing.expect(t, off_ok && !off.enabled && off.configured_port == 4100 && off.restart_required)
	testing.expect_value(t, desired_facts(0, 8080, false, 2), Desired{8080, false, 2})
	testing.expect_value(t, desired_facts(4100, 8080, true, 2), Desired{4100, true, 2})

	refused := []Bootstrap_Facts {
		{},
		{requested_port = 4101, bound_port = 4100},
		{bound_port = 4100, desired = Desired{0, true, 1}},
		{bound_port = 4100, desired = Desired{4100, true, 0}},
		{bound_port = 4100, capabilities = {.Workflow_Editor_Write}},
		{bound_port = 4100, capabilities = {.Workers_Write}},
	}
	for facts in refused {
		view, accepted := bootstrap_decide(facts)
		testing.expect(t, !accepted && view == {})
	}
}

@(test)
bootstrap_document_is_exact_and_bounded :: proc(t: ^testing.T) {
	view, _ := bootstrap_decide({bound_port = 4100, capabilities = {.Workflows}})
	buf: [BOOTSTRAP_BUF]u8
	body, ok := bootstrap_body(buf[:], TOKEN, "default", view)
	testing.expect(t, ok)
	testing.expect_value(
		t,
		body,
		`{"apiVersion":"v1","capabilities":["workflows"],"csrfToken":"` + TOKEN +
		`","hostKind":"server","profile":"default","revision":0,"server":{"boundPort":4100,"configuredPort":4100,` +
		`"isEnabled":true,"restartRequired":false,"revision":0,"state":"running"}}`,
	)

	name: [PROFILE_MAX]u8
	for &c in name {c = 'p'}
	widest := Bootstrap_View {
		configured_port = max(u16),
		bound_port      = max(u16),
		revision        = max(u64),
		capabilities    = capabilities_of({true, true, true, true, true}),
	}
	full, fits := bootstrap_body(buf[:], TOKEN, string(name[:]), widest)
	testing.expect(t, fits && len(full) < BOOTSTRAP_BUF)

	short: [64]u8
	partial, wrote := bootstrap_body(short[:], TOKEN, "default", view)
	testing.expect(t, !wrote && partial == "" && short == {})
	_, bad_token := bootstrap_body(buf[:], TOKEN[:63], "default", view)
	_, bad_profile := bootstrap_body(buf[:], TOKEN, `a"b`, view)
	testing.expect(t, !bad_token && !bad_profile)
}

@(test)
capabilities_follow_the_mounts :: proc(t: ^testing.T) {
	testing.expect_value(t, capabilities_of({}), Capabilities{.Workflows})
	testing.expect_value(t, capabilities_of({instance_writes = true}), Capabilities{.Workflows, .Instance_Actions})
	testing.expect_value(t, capabilities_of({editor = true}), Capabilities{.Workflows, .Workflow_Editor})
	testing.expect_value(t, capabilities_of({workers = true}), Capabilities{.Workflows, .Workers})

	view, _ := bootstrap_decide({bound_port = 1, capabilities = capabilities_of({true, true, true, true, true})})
	buf: [BOOTSTRAP_BUF]u8
	body, ok := bootstrap_body(buf[:], TOKEN, "default", view)
	wanted := `{"apiVersion":"v1","capabilities":["workflows","instance-actions","workflow-editor",` +
		`"workflow-editor-write","workers","workers-write"],`
	testing.expect(t, ok && len(body) > len(wanted) && body[:len(wanted)] == wanted)
}
