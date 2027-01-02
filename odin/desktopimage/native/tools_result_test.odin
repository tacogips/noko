#+test

package imagenative

import dd "../../desktopdelivery"
import "core:testing"

@(test)
native_policy_refuses_substitution :: proc(t: ^testing.T) {
	Substitution :: enum {
		Unprovisioned, Missing_Domains, Configured_Domains, Request_Selector, Request_Profile,
		Wrong_Team, Wrong_Bundle, Policy_Pin, Missing_Leaf, Relative_Keychain, Default_Selector,
		Ambiguous_Identity, Locked_Keychain, Missing_Profile_Access, Untrusted_Chain, Replaced_Keychain,
		Drifted_Leaf, Identifier_Injection, Helper_Alias, Tool_Override, Developer_Root,
		Tool_Replacement, Timestamp_Denied, Expired, Lost_Grant, Lost_Operands, Repeated_Authority_Scope,
		Wrong_App_Root, Extra_Entitlement, Entitlement_Inside_App,
	}
	for substitution in Substitution {
		f := fixture()
		pre := fixture_preflight(&f, .Codesign, 1)
		authority := f.authority
		expected := Tool_Error.Policy
		switch substitution {
		case .Unprovisioned:      authority.signing_text = "mode = \"unprovisioned\""
		case .Missing_Domains:    authority.signing_text = FIXTURE_SIGNING[:len(FIXTURE_SIGNING)-len("domains = \"none\"\n")]
		case .Configured_Domains:
			authority.signing_text = FIXTURE_SIGNING[:len(FIXTURE_SIGNING)-len("domains = \"none\"\n")] +
				"origin = \"https://example.com\"\napplication_id = \"FAKE123456.com.tacogips.noko.app\""
		case .Request_Selector:   authority.signing_text = FIXTURE_SIGNING + "selector = \"other\""
		case .Request_Profile:    authority.signing_text = FIXTURE_SIGNING + "notary_profile = \"other\""
		case .Wrong_Team:         f.policy.signing.team = "AAAA123456"
		case .Wrong_Bundle:       authority.signing_text = FIXTURE_SIGNING + "bundle_id = \"com.example.other\""
		case .Policy_Pin:         authority.policy_digest[0] += 1
		case .Missing_Leaf:       f.policy.signing.leaf = {}
		case .Relative_Keychain:  f.policy.signing.keychain_path = "default"
		case .Default_Selector:   f.policy.signing.selector = "-"
		case .Ambiguous_Identity: pre.keychain.unique_developer_id = false
		case .Locked_Keychain:    pre.keychain.signing_access = false
		case .Missing_Profile_Access: pre.keychain.notary_access = false
		case .Untrusted_Chain:    pre.keychain.trusted_chain = false
		case .Replaced_Keychain:  pre.keychain.binding.keychain_id.inode += 1
		case .Drifted_Leaf:       pre.keychain.binding.leaf[0] += 1
		case .Identifier_Injection: f.policy.cli_id = "helper\" or true"
		case .Helper_Alias:       f.policy.cli_id = f.policy.storage_id
		case .Tool_Override:
			f.policy.tools[.Codesign].path = FIXTURE_ROOT + "/bin/codesign"
			pre.tool = f.policy.tools[.Codesign]
		case .Developer_Root:    f.policy.tools[.Notarytool].path = FIXTURE_ROOT + "/other/notarytool"
		case .Tool_Replacement:
			pre.tool.id.inode += 1
			expected = .Identity
		case .Timestamp_Denied:
			authority.network -= {.Timestamp}
			expected = .Authority
		case .Expired:
			pre.now = authority.deadline
			expected = .Timeout
		case .Lost_Grant:
			pre.authority_current = false
			expected = .Authority
		case .Lost_Operands:
			pre.operands_held = false
			expected = .Authority
		case .Repeated_Authority_Scope:
			authority.scope = .Copy
			expected = .Invalid
		case .Wrong_App_Root:
			f.paths.app = FIXTURE_SOURCE + "/../Noko.app"
			expected = .Identity
		case .Extra_Entitlement:
			pre.entitlements.digest[0] += 1
			expected = .Identity
		case .Entitlement_Inside_App:
			f.paths.entitlements = FIXTURE_APP + "/entitlements.plist"
			pre.entitlements.path = f.paths.entitlements
			expected = .Identity
		}
		invocation, err := build_tool(&f.policy, authority, f.paths, {.Sign, .App, false}, pre)
		testing.expectf(t, err == expected && invocation.id == (dd.ID{}), "%v: %v, wanted %v", substitution, err, expected)
	}

	f := fixture()
	pre := fixture_preflight(&f, .Notarytool, 1, f.zip)
	_, err := build_tool(&f.policy, f.authority, f.paths, {.Submit, .App, false}, pre)
	testing.expect_value(t, err, Tool_Error.None)
	f.authority.network -= {.Submit_App}
	_, err = build_tool(&f.policy, f.authority, f.paths, {.Submit, .App, false}, pre)
	testing.expect_value(t, err, Tool_Error.Authority)
	f.authority.network += {.Submit_App}
	f.paths.zip = FIXTURE_SOURCE + "/nested.zip"
	pre.subject.path = f.paths.zip
	_, err = build_tool(&f.policy, f.authority, f.paths, {.Submit, .App, false}, pre)
	testing.expect_value(t, err, Tool_Error.Identity)
	pre = fixture_preflight(&f, .Hdiutil, 1)
	pre.output_absent = false
	_, err = build_tool(&f.policy, f.authority, f.paths, {.Create_Image, .DMG, false}, pre)
	testing.expect_value(t, err, Tool_Error.Identity)
	pre.output_absent = true
	pre.source_only_noko_app = false
	_, err = build_tool(&f.policy, f.authority, f.paths, {.Create_Image, .DMG, false}, pre)
	testing.expect_value(t, err, Tool_Error.Identity)
	pre.source_only_noko_app = true
	f.paths.dmg = FIXTURE_ROOT + "/other/noko-app-1.2.3-rc.1+offline-darwin-arm64.dmg"
	_, err = build_tool(&f.policy, f.authority, f.paths, {.Create_Image, .DMG, false}, pre)
	testing.expect_value(t, err, Tool_Error.Identity)
	f.paths.dmg = FIXTURE_ROOT + "/noko-app-9.9.9-darwin-arm64.dmg"
	_, err = build_tool(&f.policy, f.authority, f.paths, {.Verify_Image, .DMG, false}, pre)
	testing.expect_value(t, err, Tool_Error.Identity)
}

@(test)
native_notary_strict_json :: proc(t: ^testing.T) {
	malformed := [?]string{
		"", "null", "[]", "{}", "{\"id\":\"" + FIXTURE_APP_ID + "\"}", "{\"status\":\"Accepted\"}",
		"{\"id\":\"" + FIXTURE_APP_ID + "\",\"id\":\"" + FIXTURE_DMG_ID + "\",\"status\":\"Accepted\"}",
		"{\"id\":\"" + FIXTURE_APP_ID + "\",\"status\":\"Accepted\",\"status\":\"Accepted\"}",
		"{\"i\\u0064\":\"" + FIXTURE_APP_ID + "\",\"status\":\"Accepted\"}",
		"{\"id\":\"" + FIXTURE_APP_ID + "\",\"status\":\"A\\u0063cepted\"}",
		"{\"id\":\"" + FIXTURE_APP_ID + "\",\"status\":\"accepted\"}",
		"{\"id\":\"" + FIXTURE_APP_ID + "\",\"status\":true}",
		"{\"id\":[\"" + FIXTURE_APP_ID + "\"],\"status\":\"Accepted\"}",
		"{\"id\":\"00000000-0000-0000-0000-000000000000\",\"status\":\"Accepted\"}",
		"{\"id\":\"a1234567-a123-4123-8123-0123456789ax\",\"status\":\"Accepted\"}",
		"{\"id\":\"" + FIXTURE_APP_ID + "\",\"status\":\"Accepted\",}",
		"{\"id\":\"" + FIXTURE_APP_ID + "\",\"status\":\"Accepted\",\"message\":7}",
		"{\"id\":\"" + FIXTURE_APP_ID + "\",\"status\":\"Accepted\",\"message\":\"\\uD83D!\"}",
		"{\"id\":\"" + FIXTURE_APP_ID + "\",\"status\":\"Accepted\",\"message\":\"\\uDE00\"}",
		"{\"id\":\"" + FIXTURE_APP_ID + "\",\"status\":\"Accepted\",\"message\":\"\\z\"}",
		"{\"id\":\"" + FIXTURE_APP_ID + "\",\"status\":\"Accepted\",\"message\":\"one\",\"message\":\"two\"}",
		"{\"id\":\"" + FIXTURE_APP_ID + "\",\"status\":\"Accepted\",\"inputDigest\":\"candidate assertion\"}",
		FAKE_APP_JSON + "{}", FAKE_APP_JSON + "\x00", FAKE_APP_JSON + "\xff",
	}
	for raw, i in malformed {
		reply, err := parse_notary_reply(transmute([]u8)raw)
		testing.expectf(t, err == .Malformed && reply == (Notary_Reply{}), "case %d: %v", i, err)
	}
	parsed, err := parse_notary_reply(transmute([]u8)string(FAKE_APP_JSON))
	testing.expect_value(t, err, Tool_Error.None)
	testing.expect_value(t, parsed, Notary_Reply{FAKE_APP_UUID, .Accepted})
	pending, pending_err := parse_notary_reply(transmute([]u8)string("{\"id\":\"" + FIXTURE_DMG_ID + "\",\"status\":\"In Progress\"}"))
	testing.expect_value(t, pending_err, Tool_Error.None)
	testing.expect_value(t, pending, Notary_Reply{FAKE_DMG_UUID, .Denied})
}

@(test)
native_notary_binds_bytes_child_and_both_submissions :: proc(t: ^testing.T) {
	f := fixture()
	app, err := build_tool(&f.policy, f.authority, f.paths, {.Submit, .App, false}, fixture_preflight(&f, .Notarytool, 1, f.zip))
	if !testing.expect_value(t, err, Tool_Error.None) do return
	app_receipt, app_err := interpret_tool_result(&app, fixture_exec(&f, &app, FAKE_APP_JSON), {
		submission = {before = f.zip, after = f.zip},
	})
	if !testing.expect_value(t, app_err, Tool_Error.None) do return
	pre := fixture_preflight(&f, .Notarytool, 2, f.dmg)
	intent := Tool_Intent{.Submit, .DMG, false}
	_, prior_err := build_tool(&f.policy, f.authority, f.paths, intent, pre)
	testing.expect_value(t, prior_err, Tool_Error.Identity)
	pre.prior_app = app_receipt.submission
	pre.prior_app.attempt[0] += 1
	_, prior_err = build_tool(&f.policy, f.authority, f.paths, intent, pre)
	testing.expect_value(t, prior_err, Tool_Error.Identity)
	pre.prior_app = app_receipt.submission
	pre.invocation_id = app.id
	_, prior_err = build_tool(&f.policy, f.authority, f.paths, intent, pre)
	testing.expect_value(t, prior_err, Tool_Error.Identity)
	pre.invocation_id = {0 = 2}
	dmg, dmg_err := build_tool(&f.policy, f.authority, f.paths, intent, pre)
	if !testing.expect_value(t, dmg_err, Tool_Error.None) do return
	Control :: enum {
		Late_Child, Wrong_Request, Wrong_Scope, Wrong_Intent, Old_Start, Deadline, Lost_Reap, Cleanup, Unknown, Signal, Nonzero, Lost_Grant,
		Launch, Custody, Tool_Before, Tool_After, Keychain_Before, Keychain_After, Stdout_Overflow, Stderr_Overflow,
		Wrong_Input, Byte_Drift, Inode_Drift, Same_ID, Retired_ID, Expected_ID,
		Rejected, Malformed,
	}
	history := [1]dd.ID{FAKE_DMG_UUID}
	for control in Control {
		exec := fixture_exec(&f, &dmg, FAKE_DMG_JSON)
		check := Tool_Observation{submission = {before = f.dmg, after = f.dmg}}
		want := Tool_Error.Identity
		switch control {
		case .Late_Child:      exec.invocation = app.id
		case .Wrong_Request:   exec.request_digest[0] += 1
		case .Wrong_Scope:     exec.scope = .Copy
		case .Wrong_Intent:    exec.intent.target = .App
		case .Old_Start:       exec.started = 99
		case .Deadline:
			exec.finished = 160
			want = .Timeout
		case .Lost_Reap:
			exec.reaped = false
			want = .Recovery_Required
		case .Cleanup:
			exec.cleanup_clean = false
			want = .Recovery_Required
		case .Unknown:
			exec.state = .Unknown
			want = .Recovery_Required
		case .Signal:
			exec.state = .Signalled
			want = .Failed
		case .Nonzero:
			exec.exit_code = 42
			want = .Failed
		case .Lost_Grant:
			exec.authority_current = false
			want = .Authority
		case .Launch:
			exec.exact_launch = false
			want = .Authority
		case .Custody:         exec.operands_held = false
		case .Tool_Before:     exec.tool_before.digest[0] += 1
		case .Tool_After:      exec.tool_after.id.inode += 1
		case .Keychain_Before:
			exec.keychain_before.binding.keychain_id.inode += 1
			want = .Policy
		case .Keychain_After:
			exec.keychain_after.binding.profile = "decoy"
			want = .Policy
		case .Stdout_Overflow:
			exec.stdout_overflow = true
			want = .Bounds
		case .Stderr_Overflow:
			exec.stderr_overflow = true
			want = .Bounds
		case .Wrong_Input:    check.submission.before = f.zip
		case .Byte_Drift:     check.submission.after.digest[0] += 1
		case .Inode_Drift:    check.submission.after.id.inode += 1
		case .Same_ID:
			exec.stdout = transmute([]u8)string("{\"id\":\"A1234567-A123-4123-8123-0123456789AB\",\"status\":\"Accepted\"}")
			want = .Recycled
		case .Retired_ID:
			check.submission.retired_ids = history[:]
			want = .Recycled
		case .Expected_ID:    check.submission.expected_id = FAKE_APP_UUID
		case .Rejected:
			exec.stdout = transmute([]u8)string("{\"id\":\"" + FIXTURE_DMG_ID + "\",\"status\":\"Invalid\"}")
			want = .Rejected
		case .Malformed:
			exec.stdout = transmute([]u8)string("{}")
			want = .Malformed
		}
		receipt, result := interpret_tool_result(&dmg, exec, check)
		testing.expectf(t, result == want && receipt == (Tool_Receipt{}), "%v: %v, wanted %v", control, result, want)
	}

	allocator := context.allocator
	large, alloc_err := make([]u8, MAX_TOOL_STREAM+1, allocator)
	if !testing.expect(t, alloc_err == nil) do return
	defer delete(large, allocator)
	exec := fixture_exec(&f, &dmg, FAKE_DMG_JSON)
	exec.stderr = large[:]
	_, overflow := interpret_tool_result(&dmg, exec)
	testing.expect_value(t, overflow, Tool_Error.Bounds)
	exec.stderr = nil
	exec.stdout = large[:]
	_, overflow = interpret_tool_result(&dmg, exec)
	testing.expect_value(t, overflow, Tool_Error.Bounds)
	_, overflow = parse_notary_reply(large[:])
	testing.expect_value(t, overflow, Tool_Error.Bounds)
	for _, i in large do large[i] = ' '
	copy(large, FAKE_DMG_JSON)
	reply, at_cap := parse_notary_reply(large[:MAX_TOOL_STREAM])
	testing.expect_value(t, at_cap, Tool_Error.None)
	testing.expect_value(t, reply, Notary_Reply{FAKE_DMG_UUID, .Accepted})
}

@(test)
native_tool_signal_and_racing_exit_precedence :: proc(t: ^testing.T) {
	f := fixture()
	inv, err := build_tool(&f.policy, f.authority, f.paths, {.Submit, .App, false},
		fixture_preflight(&f, .Notarytool, 1, f.zip))
	if !testing.expect_value(t, err, Tool_Error.None) do return
	observed := Tool_Observation{submission = {before = f.zip, after = f.zip}}

	allocator := context.allocator
	stream, alloc_err := make([]u8, MAX_TOOL_STREAM + 1, allocator)
	if !testing.expect(t, alloc_err == nil) do return
	defer delete(stream, allocator)
	for _, i in stream do stream[i] = ' '
	copy(stream, FAKE_APP_JSON)

	Evidence :: enum {
		Clean, At_Cap, Stdout_Flag, Stderr_Flag, Stdout_Over, Stderr_Over,
		Grant_Lost, Launch_Mismatch, Operands_Lost, Permission_And_Operands_Lost,
		Overflow_And_Permission_And_Operands_Lost, Overflow_At_Deadline,
	}
	expected_errors := [Evidence]struct { signalled, exited: Tool_Error }{
		.Clean = {.Failed, .None},
		.At_Cap = {.Failed, .None},
		.Stdout_Flag = {.Bounds, .Bounds},
		.Stderr_Flag = {.Bounds, .Bounds},
		.Stdout_Over = {.Bounds, .Bounds},
		.Stderr_Over = {.Bounds, .Bounds},
		.Grant_Lost = {.Authority, .Authority},
		.Launch_Mismatch = {.Authority, .Authority},
		.Operands_Lost = {.Identity, .Identity},
		.Permission_And_Operands_Lost = {.Authority, .Authority},
		.Overflow_And_Permission_And_Operands_Lost = {.Bounds, .Authority},
		.Overflow_At_Deadline = {.Bounds, .Timeout},
	}
	for evidence in Evidence {
		exec := fixture_exec(&f, &inv, FAKE_APP_JSON)
		switch evidence {
		case .Clean:
		case .At_Cap:      exec.stdout, exec.stderr = stream[:MAX_TOOL_STREAM], stream[:MAX_TOOL_STREAM]
		case .Stdout_Flag: exec.stdout, exec.stdout_overflow = stream[:MAX_TOOL_STREAM], true
		case .Stderr_Flag: exec.stderr, exec.stderr_overflow = stream[:MAX_TOOL_STREAM], true
		case .Stdout_Over: exec.stdout = stream
		case .Stderr_Over: exec.stderr = stream
		case .Grant_Lost:  exec.authority_current = false
		case .Launch_Mismatch: exec.exact_launch = false
		case .Operands_Lost:   exec.operands_held = false
		case .Permission_And_Operands_Lost:
			exec.authority_current, exec.exact_launch, exec.operands_held = false, false, false
		case .Overflow_And_Permission_And_Operands_Lost:
			exec.stdout_overflow, exec.stderr_overflow = true, true
			exec.authority_current, exec.exact_launch, exec.operands_held = false, false, false
		case .Overflow_At_Deadline:
			exec.stdout_overflow = true
			exec.finished = inv.deadline
		}

		receipt, result := interpret_tool_result(&inv, exec, observed)
		wanted := expected_errors[evidence].exited
		testing.expectf(t, result == wanted, "Exited %v: got %v, wanted %v", evidence, result, wanted)
		if wanted == .None {
			testing.expect_value(t, receipt.invocation, inv.id)
			testing.expect_value(t, receipt.submission.reply, Notary_Reply{FAKE_APP_UUID, .Accepted})
		} else {
			testing.expect_value(t, receipt, Tool_Receipt{})
		}

		exec.state, exec.exit_code = .Signalled, -1
		receipt, result = interpret_tool_result(&inv, exec, observed)
		wanted = expected_errors[evidence].signalled
		testing.expectf(t, result == wanted, "Signalled %v: got %v, wanted %v", evidence, result, wanted)
		testing.expect_value(t, receipt, Tool_Receipt{})
	}
}

@(test)
native_tool_signal_binding_cleanup_and_stop_precedence :: proc(t: ^testing.T) {
	f := fixture()
	inv, err := build_tool(&f.policy, f.authority, f.paths, {.Submit, .App, false},
		fixture_preflight(&f, .Notarytool, 1, f.zip))
	if !testing.expect_value(t, err, Tool_Error.None) do return
	observed := Tool_Observation{submission = {before = f.zip, after = f.zip}}
	Control :: enum {
		Nil_Invocation, Empty_Vector, Empty_Invocation_ID, Wrong_Attempt, Wrong_Invocation, Wrong_Request,
		Wrong_Scope, Wrong_Intent, Unclean, Unreaped, Unknown, Cancelled, Timed_Out, Not_Started,
	}
	for control in Control {
		checked := inv
		bound := &checked
		exec := fixture_exec(&f, &inv, FAKE_APP_JSON)
		exec.state, exec.exit_code = .Signalled, -1
		exec.stdout_overflow, exec.stderr_overflow = true, true
		exec.authority_current, exec.exact_launch, exec.operands_held = false, false, false
		wanted := Tool_Error.Identity
		// Wrong bindings must win even when cleanup and reap are unproved.
		exec.cleanup_clean, exec.reaped = false, false
		switch control {
		case .Nil_Invocation:       bound, wanted = nil, .Invalid
		case .Empty_Vector:         checked.word_count, wanted = 0, .Invalid
		case .Empty_Invocation_ID:  checked.id, wanted = {}, .Invalid
		case .Wrong_Attempt:        exec.attempt[0] += 1
		case .Wrong_Invocation:     exec.invocation[0] += 1
		case .Wrong_Request:        exec.request_digest[0] += 1
		case .Wrong_Scope:          exec.scope = .Copy
		case .Wrong_Intent:         exec.intent.target = .DMG
		case .Unclean:              exec.reaped, wanted = true, .Recovery_Required
		case .Unreaped:             exec.cleanup_clean, wanted = true, .Recovery_Required
		case .Unknown:
			exec.state, exec.cleanup_clean, exec.reaped, wanted = .Unknown, true, true, .Recovery_Required
		case .Cancelled:
			exec.state, exec.cleanup_clean, exec.reaped, wanted = .Cancelled, true, true, .Cancelled
		case .Timed_Out:
			exec.state, exec.cleanup_clean, exec.reaped, wanted = .Timed_Out, true, true, .Timeout
		case .Not_Started:
			exec.state, exec.cleanup_clean, wanted = .Not_Started, true, .Failed
		}
		receipt, result := interpret_tool_result(bound, exec, observed)
		testing.expectf(t, result == wanted, "%v: got %v, wanted %v", control, result, wanted)
		testing.expect_value(t, receipt, Tool_Receipt{})
	}
}
