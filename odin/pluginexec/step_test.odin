#+test
package pluginexec

import "core:strings"
import "core:testing"

@(private = "file")
FACTS :: Launch_Facts {
	manifest_digest_ok = true,
	manifest_id_ok     = true,
	binary_ok          = true,
	tiered             = true,
	tier               = .Write,
	required           = .Write,
}

@(private = "file")
action_of :: proc(ids: []string) -> Action {
	return {name = "send", executable = "run", workflow_ids = ids, confine = {valid = true}}
}

@(test)
step_ids_match_by_action_package_and_workflow_id :: proc(t: ^testing.T) {
	ids := [?]string{"acme/send", "noko/x", "riela/x", "vemna/x", "kaiba/x", "apple/x"}
	a := action_of(ids[:])
	for want in ([?]string{"send", "mail/send", "acme/send"}) {
		testing.expectf(t, step_matches(want, "mail", &a), "refused %s", want)
	}
	for want in ([?]string{"noko/x", "riela/x", "vemna/x", "kaiba/x", "apple/x", "other/send", "acme/other", "mail/x", "x", ""}) {
		testing.expectf(t, !step_matches(want, "mail", &a), "matched %s", want)
	}
	silent := action_of(nil)
	testing.expect(t, !step_matches("send", "mail", &silent))
	testing.expect(t, !step_matches("mail/send", "mail", &silent))
}

@(test)
the_timeout_is_the_shorter_one :: proc(t: ^testing.T) {
	testing.expect_value(t, step_timeout_ms(0, 0), u64(120_000))
	testing.expect_value(t, step_timeout_ms(5000, 0), u64(5000))
	testing.expect_value(t, step_timeout_ms(200_000, 0), u64(120_000))
	testing.expect_value(t, step_timeout_ms(0, 600), u64(600_000))
	testing.expect_value(t, step_timeout_ms(1000, 600), u64(1000))
	testing.expect_value(t, step_timeout_ms(0, 999_999), u64(3_600_000))
}

@(test)
a_step_refuses_scopes_backends_and_long_arguments :: proc(t: ^testing.T) {
	a := action_of(nil)
	testing.expect_value(t, step_admit(&a, FACTS), Step_Refusal.None)

	// The order of refusals: drift before disabled before trust.
	f := FACTS
	f.disabled = true
	testing.expect_value(t, step_admit(&a, f), Step_Refusal.Disabled)
	f.manifest_digest_ok = false
	testing.expect_value(t, step_admit(&a, f), Step_Refusal.Changed)
	f = FACTS
	f.binary_ok, f.denied = false, true
	testing.expect_value(t, step_admit(&a, f), Step_Refusal.Changed)
	f = FACTS
	f.tiered = false
	testing.expect_value(t, step_admit(&a, f), Step_Refusal.Untrusted)

	scopes := [?]string{"net"}
	a.host_scopes = scopes[:]
	testing.expect_value(t, step_admit(&a, FACTS), Step_Refusal.Scopes)
	a.host_scopes = nil

	for backend in Backend {
		a.confine = {backend = backend, valid = true}
		want := Step_Refusal.None if backend == .Auto || backend == .Seatbelt else .Sandbox
		testing.expect_value(t, step_admit(&a, FACTS), want)
	}
	a.confine = {}
	testing.expect_value(t, step_admit(&a, FACTS), Step_Refusal.Sandbox)
	a.confine = {valid = true}

	many: [MAX_STEP_ARGS + 1]string
	a.args = many[:MAX_STEP_ARGS]
	testing.expect_value(t, step_admit(&a, FACTS), Step_Refusal.None)
	a.args = many[:]
	testing.expect_value(t, step_admit(&a, FACTS), Step_Refusal.Arguments)

	long := strings.repeat("x", MAX_STEP_ARG_BYTES + 1, context.temp_allocator)
	defer free_all(context.temp_allocator)
	one := [?]string{long[:MAX_STEP_ARG_BYTES]}
	a.args = one[:]
	testing.expect_value(t, step_admit(&a, FACTS), Step_Refusal.None)
	one[0] = long
	testing.expect_value(t, step_admit(&a, FACTS), Step_Refusal.Arguments)
	// The bound is on the sum.
	two := [?]string{long[:MAX_STEP_ARG_BYTES], "y"}
	a.args = two[:]
	testing.expect_value(t, step_admit(&a, FACTS), Step_Refusal.Arguments)
	zero := [?]string{"a\x00b"}
	a.args = zero[:]
	testing.expect_value(t, step_admit(&a, FACTS), Step_Refusal.Arguments)
}

@(test)
the_target_digest_changes_with_every_field :: proc(t: ^testing.T) {
	args := [?]string{"one", ""}
	base := Step_Facts {
		store = "/s", plugin = "p", action = "a", version = "1.0.0", root = "/r", executable = "bin/x",
		manifest_digest = "aa", executable_digest = "bb", args = args[:], timeout_seconds = 7,
	}
	// Computed outside this code from the layout in section 7.1.
	want := [32]u8 {
		0x1d, 0x39, 0x41, 0x87, 0x90, 0x01, 0x7d, 0xe4, 0x05, 0x3a, 0xec, 0x27, 0xc3, 0xe2, 0xdd, 0x15,
		0xcc, 0x37, 0x57, 0xb8, 0x40, 0x88, 0x3f, 0xae, 0x78, 0x63, 0x1a, 0xad, 0xee, 0xec, 0x7a, 0x5b,
	}
	testing.expect_value(t, step_digest(base), want)

	changed: [12]Step_Facts
	for &c in changed {c = base}
	changed[0].store = "/t"
	changed[1].plugin = "q"
	changed[2].action = "b"
	changed[3].version = "1.0.1"
	changed[4].root = "/q"
	changed[5].executable = "bin/y"
	changed[6].manifest_digest = "ab"
	changed[7].executable_digest = "bc"
	other := [?]string{"one", "x"}
	changed[8].args = other[:]
	changed[9].args = args[:1]
	changed[10].timeout_seconds = 8
	// The same bytes split another way between two neighbouring texts.
	changed[11].plugin, changed[11].action = "pa", ""
	for c, i in changed {
		testing.expectf(t, step_digest(c) != want, "change %d left the digest", i)
	}
}
