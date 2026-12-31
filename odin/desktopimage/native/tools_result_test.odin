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
