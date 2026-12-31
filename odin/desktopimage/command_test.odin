#+test

package desktopimage

import dd "../desktopdelivery"
import "core:testing"

@(private)
COMMAND_BUILD_ID :: "11000000000000000000000000000000"
@(private)
COMMAND_BUNDLE_ID :: "22000000000000000000000000000000"
@(private)
COMMAND_BUILD_SHA :: "330000000000000000000000000000000000000000000000000000000000000a"
@(private)
COMMAND_BUNDLE_SHA :: "440000000000000000000000000000000000000000000000000000000000000b"
@(private)
COMMAND_REQUEST_SHA :: "550000000000000000000000000000000000000000000000000000000000000c"
@(private)
COMMAND_MANIFEST_SHA :: "660000000000000000000000000000000000000000000000000000000000000d"
@(private)
COMMAND_ZERO_SHA :: "0000000000000000000000000000000000000000000000000000000000000000"
@(private)
COMMAND_PRODUCE :: [7]string{
	"produce", "--build", COMMAND_BUILD_ID + ":" + COMMAND_BUILD_SHA,
	"--bundle", COMMAND_BUNDLE_ID + ":" + COMMAND_BUNDLE_SHA, "--request", COMMAND_REQUEST_SHA,
}
@(private)
COMMAND_VERIFY :: [5]string{"verify", "--manifest", COMMAND_MANIFEST_SHA, "--request", COMMAND_REQUEST_SHA}

@(test)
image_command_accepts_only_the_documented_forms :: proc(t: ^testing.T) {
	argv := COMMAND_PRODUCE
	produce, valid := parse_image_command(argv[:])
	testing.expect(t, valid)
	testing.expect_value(t, produce, Image_Command{
		verb = .Produce, build = {{0 = 0x11}, {0 = 0x33, 31 = 0x0a}},
		bundle = {{0 = 0x22}, {0 = 0x44, 31 = 0x0b}}, request = {0 = 0x55, 31 = 0x0c},
	})
	argv = {}
	testing.expect_value(t, decide_image_command(produce, false), Image_Command_Decision.Read_Authority)
	verbs := [?]Image_Command_Verb{.Verify, .Handoff}
	for verb in verbs {
		args := COMMAND_VERIFY
		if verb == .Handoff do args[0] = "handoff"
		cmd, ok := parse_image_command(args[:])
		testing.expect(t, ok)
		testing.expect_value(t, cmd, Image_Command{
			verb = verb, request = {0 = 0x55, 31 = 0x0c}, manifest = {0 = 0x66, 31 = 0x0d},
		})
		testing.expect_value(t, decide_image_command(cmd, false), Image_Command_Decision.Read_Authority)
	}
	help, ok := parse_image_command({"--help"})
	testing.expect(t, ok)
	testing.expect_value(t, decide_image_command(help, false), Image_Command_Decision.Help)
}

@(test)
image_command_refuses_malformed_words_and_pins :: proc(t: ^testing.T) {
	cases := [?][]string{
		nil, {"help"}, {"-h"}, {"--help", "produce"}, {"verify", "--help"},
		{"produce", "--bundle", COMMAND_PRODUCE[4], "--build", COMMAND_PRODUCE[2], "--request", COMMAND_REQUEST_SHA},
		{"verify", "--request", COMMAND_REQUEST_SHA, "--manifest", COMMAND_MANIFEST_SHA},
		{"produce", "--build", COMMAND_PRODUCE[2], "--build", COMMAND_PRODUCE[4], "--request", COMMAND_REQUEST_SHA},
		{"produce", "--build", COMMAND_PRODUCE[2], "--bundle", COMMAND_PRODUCE[4], "--manifest", COMMAND_MANIFEST_SHA},
		{"verify", "--manifest", COMMAND_MANIFEST_SHA, "--manifest", COMMAND_REQUEST_SHA},
		{"verify", "--manifest", COMMAND_MANIFEST_SHA, "--request", COMMAND_REQUEST_SHA, "--live"},
		{"verify", "--manifest", COMMAND_MANIFEST_SHA, "--request", COMMAND_REQUEST_SHA, "--dry-run"},
		{"verify", "--manifest", COMMAND_MANIFEST_SHA, "--request", COMMAND_REQUEST_SHA, "--"},
		{"noko-desktop-image", "verify", "--manifest", COMMAND_MANIFEST_SHA, "--request", COMMAND_REQUEST_SHA},
		{"handoff", "--manifest", COMMAND_MANIFEST_SHA, "--request"},
		{"verify", "--manifest=" + COMMAND_MANIFEST_SHA, "--request", COMMAND_REQUEST_SHA},
		{"verify", "--manifest", COMMAND_PRODUCE[4], "--request", COMMAND_REQUEST_SHA},
		{"verify", "--manifest", COMMAND_MANIFEST_SHA, "--request", COMMAND_PRODUCE[2]},
		{"verify", "--manifest", COMMAND_ZERO_SHA, "--request", COMMAND_REQUEST_SHA},
		{"verify", "--manifest", COMMAND_MANIFEST_SHA, "--request", COMMAND_ZERO_SHA},
		{"verify", "--manifest", COMMAND_MANIFEST_SHA, "--request", COMMAND_REQUEST_SHA[:63]},
		{"verify", "--manifest", COMMAND_MANIFEST_SHA, "--request", COMMAND_REQUEST_SHA[:63] + "C"},
		{"verify", "--manifest", COMMAND_MANIFEST_SHA, "--request", COMMAND_REQUEST_SHA[:63] + "\x00"},
		{"verify", "--manifest", COMMAND_MANIFEST_SHA, "--request", COMMAND_REQUEST_SHA + " "},
		{"produce", "--build", COMMAND_BUILD_SHA, "--bundle", COMMAND_PRODUCE[4], "--request", COMMAND_REQUEST_SHA},
		{"produce", "--build", COMMAND_BUILD_ID + "-" + COMMAND_BUILD_SHA, "--bundle", COMMAND_PRODUCE[4], "--request", COMMAND_REQUEST_SHA},
		{"produce", "--build", COMMAND_ZERO_SHA[:32] + ":" + COMMAND_BUILD_SHA, "--bundle", COMMAND_PRODUCE[4], "--request", COMMAND_REQUEST_SHA},
		{"produce", "--build", COMMAND_PRODUCE[2], "--bundle", COMMAND_BUNDLE_ID + ":" + COMMAND_ZERO_SHA, "--request", COMMAND_REQUEST_SHA},
	}
	for args, index in cases {
		cmd, valid := parse_image_command(args)
		testing.expectf(t, !valid && cmd == (Image_Command{}), "malformed invocation %d", index)
		decision := decide_image_command(cmd, true)
		testing.expect_value(t, decision, Image_Command_Decision.Usage)
		testing.expect_value(t, int(image_command_exit_status(cmd, decision, .Incomplete, .Invalid, .None, .IO)), 2)
	}
}

@(test)
image_command_denies_present_dry_run_and_requires_matching_completion :: proc(t: ^testing.T) {
	help_args := [?]string{"--help"}
	produce_args := COMMAND_PRODUCE
	verify_args := COMMAND_VERIFY
	handoff_args := COMMAND_VERIFY
	handoff_args[0] = "handoff"
	cases := [?]struct {args: []string, completion: Image_Command_Completion}{
		{help_args[:], .Help_Written}, {produce_args[:], .Candidate_Closed},
		{verify_args[:], .Observations_Complete}, {handoff_args[:], .Handoff_Complete},
	}
	for item in cases {
		cmd, valid := parse_image_command(item.args)
		testing.expect(t, valid)
		// Env lookup supplies presence even for an empty string.
		settings := [?]Maybe(string){ "", "0", "1", "arbitrary" }
		for setting in settings {
			_, present := setting.?
			decision := decide_image_command(cmd, present)
			testing.expect_value(t, decision, Image_Command_Decision.Denied)
			testing.expect_value(t, int(image_command_exit_status(cmd, decision, item.completion, .None, .None, .None)), 1)
		}
		decision := decide_image_command(cmd, false)
		for completion in Image_Command_Completion {
			expected := 0 if completion == item.completion else 1
			testing.expect_value(t, int(image_command_exit_status(cmd, decision, completion, .None, .None, .None)), expected)
		}
		testing.expect_value(t, int(image_command_exit_status(cmd, decision, item.completion, .Allocation, .None, .None)), 1)
		testing.expect_value(t, int(image_command_exit_status(cmd, decision, item.completion, .None, .IO, .None)), 1)
		testing.expect_value(t, int(image_command_exit_status(cmd, decision, item.completion, .None, .None, .IO)), 1)
	}
}

@(private)
COMMAND_SIGNING_BASE :: "mode = 'developer-id-plan'\nidentity_ref = 'test.identity'\n" +
	"team_id = 'TEST123456'\nbundle_id = 'com.tacogips.noko.app'\nnotary_profile = 'test.profile'\n"
@(private)
COMMAND_SIGNING :: COMMAND_SIGNING_BASE + "domains = 'none'\n"

// Synthetic comparison values only. These do not represent an authenticated
// grant, independent approval, a checked stage or a native signing identity.
@(private)
image_command_inputs :: proc() -> (Manifest_Authority, dd.Bundle) {
	return {
		request = {
			namespace = .Release, request = {0 = 0x55, 31 = 0x0c}, attempt = {0 = 1},
			build = {{0 = 0x11}, {0 = 0x33, 31 = 0x0a}}, bundle = {{0 = 0x22}, {0 = 0x44, 31 = 0x0b}},
			stage_tree = {0 = 2}, policy = {0 = 3}, revision = "abcdef0123456789abcdef0123456789abcdef01",
			version = "1.2.3", target = "darwin-arm64", build_number = 1,
		},
		policy = {
			digest = {0 = 3}, leaf = {0 = 4}, trust = .Developer_ID_Application, domains = .None,
			signer = "Synthetic policy signer", team = "TEST123456",
			identifiers = {
				.Storage = "test.storage", .CLI = "test.cli", .Main = dd.BUNDLE_ID,
				.Outer = dd.BUNDLE_ID, .Image = "test.image",
			},
			entitlements = {
				.Storage = {0 = 5}, .CLI = {0 = 5}, .Main = {0 = 5}, .Outer = {0 = 5}, .Image = {0 = 5},
			},
			app_layout = {ticket = .Separate_File}, image_layout = .Embedded,
		},
	}, {build_digest = {0 = 0x33, 31 = 0x0a}, version = "1.2.3", build_number = 1, tree_digest = {0 = 2}}
}

@(test)
image_command_matches_grant_fields_and_signing_syntax :: proc(t: ^testing.T) {
	authority, stage := image_command_inputs()
	produce := COMMAND_PRODUCE
	compare := COMMAND_VERIFY
	verbs := [?]Image_Command_Verb{.Produce, .Verify, .Handoff}
	for verb in verbs {
		args := produce[:]
		if verb != .Produce {
			compare[0] = "verify" if verb == .Verify else "handoff"
			args = compare[:]
		}
		cmd, ok := parse_image_command(args)
		testing.expect(t, ok)
		manifest: Command_Manifest_Digest
		if verb != .Produce do manifest = {0 = 0x66, 31 = 0x0d}
		grant := Command_Grant_Binding{verb, {0 = 1}, {0 = 0x55, 31 = 0x0c}, manifest}
		decision := decide_image_command(cmd, false)
		intent, err := validate_image_command_authority(cmd, decision, grant, &authority, &stage, COMMAND_SIGNING)
		testing.expect_value(t, err, dd.Error.None)
		testing.expect_value(t, intent, dd.Signing_Intent{
			mode = .Developer_ID_Plan, domains = .None, team_id = "TEST123456",
			bundle_id = dd.BUNDLE_ID, identity_ref = "test.identity", notary_profile = "test.profile",
		})
		testing.expect_value(t, image_command_exit_status(cmd, decision, .Incomplete, .None, .None, .None), Image_Command_Exit.Failure)
	}
}

@(test)
image_command_refuses_foreign_authority_and_fixture_namespace :: proc(t: ^testing.T) {
	initial, stage := image_command_inputs()
	args := COMMAND_VERIFY
	cmd, ok := parse_image_command(args[:])
	testing.expect(t, ok)
	grant := Command_Grant_Binding{.Verify, {0 = 1}, {0 = 0x55, 31 = 0x0c}, {0 = 0x66, 31 = 0x0d}}
	Fault :: enum {
		Denied, Absent, Fixture, Invalid_Namespace, Operation, Zero_Attempt, Foreign_Attempt,
		Grant_Request, Swapped_Digests, Request, Manifest, Policy_Digest, Policy_Leaf, Policy_Team,
		Policy_Identifier, Policy_Domains, Stage, Nil_Stage,
	}
	for fault in Fault {
		authority := initial
		input_grant := grant
		bound_authority := &authority
		observed_stage := stage
		bound_stage := &observed_stage
		decision := decide_image_command(cmd, fault == .Denied)
		expected := dd.Error.Authority
		switch fault {
		case .Denied:
		case .Absent:            bound_authority = nil
		case .Fixture:           authority.request.namespace = .Fixture
		case .Invalid_Namespace: authority.request.namespace = .Invalid
		case .Operation:         input_grant.verb = .Handoff
		case .Zero_Attempt:      input_grant.attempt = {}
		case .Foreign_Attempt:   input_grant.attempt = {0 = 9}
		case .Grant_Request:     input_grant.request = {0 = 8}; expected = .Pin
		case .Swapped_Digests:
			input_grant.request = Command_Request_Digest(grant.manifest)
			input_grant.manifest = Command_Manifest_Digest(grant.request)
			expected = .Pin
		case .Request:           authority.request.request = {0 = 8}; expected = .Pin
		case .Manifest:          input_grant.manifest = {}; expected = .Pin
		case .Policy_Digest:     authority.policy.digest = {0 = 8}; expected = .Pin
		case .Policy_Leaf:       authority.policy.leaf = {}; expected = .Identity
		case .Policy_Team:       authority.policy.team = "OTHR123456"; expected = .Identity
		case .Policy_Identifier: authority.policy.identifiers[.Outer] = "test.other"; expected = .Identity
		case .Policy_Domains:    authority.policy.domains = .Configured; expected = .Unsupported
		case .Stage:            observed_stage.tree_digest = {0 = 9}; expected = .Pin
		case .Nil_Stage:         bound_stage = nil; expected = .Pin
		}
		result, err := validate_image_command_authority(cmd, decision, input_grant, bound_authority, bound_stage, COMMAND_SIGNING)
		testing.expectf(t, result == (dd.Signing_Intent{}) && err == expected, "%v: got %v, want %v", fault, err, expected)
	}
}

@(test)
image_command_produce_refuses_substituted_pins_and_signing :: proc(t: ^testing.T) {
	authority, stage := image_command_inputs()
	args := COMMAND_PRODUCE
	cmd, ok := parse_image_command(args[:])
	testing.expect(t, ok)
	grant := Command_Grant_Binding{.Produce, {0 = 1}, {0 = 0x55, 31 = 0x0c}, {}}
	decision := decide_image_command(cmd, false)
	for field in 0..<5 {
		input := authority
		changed := grant
		switch field {
		case 0: input.request.build.generation[0] = 9
		case 1: input.request.build.digest[0] = 9
		case 2: input.request.bundle.generation[0] = 9
		case 3: input.request.bundle.digest[0] = 9
		case 4: changed.manifest = {0 = 9}
		}
		intent, err := validate_image_command_authority(cmd, decision, changed, &input, &stage, COMMAND_SIGNING)
		testing.expect_value(t, intent, dd.Signing_Intent{})
		testing.expect_value(t, err, dd.Error.Pin)
	}

	signing_cases := [?]struct {text: string, expected: dd.Error}{
		{"mode = 'unprovisioned'", .Authority},
		{COMMAND_SIGNING_BASE, .Invalid},
		{COMMAND_SIGNING_BASE + "origin = 'https://example.test'\napplication_id = 'TEST123456.com.tacogips.noko.app'\n", .Authority},
		{COMMAND_SIGNING + "origin = 'https://example.test'\n", .Invalid},
		{COMMAND_SIGNING + "domains = 'none'\n", .Invalid},
		{COMMAND_SIGNING + "keychain = '/private/test'\n", .Invalid},
		{"mode = 'developer-id-plan'\nidentity_ref = 'test.id'\nteam_id = 'TEST123456'\n" +
		 "bundle_id = 'test.other'\nnotary_profile = 'test.profile'\ndomains = 'none'\n", .Identity},
	}
	for item in signing_cases {
		intent, err := validate_image_command_authority(cmd, decision, grant, &authority, &stage, item.text)
		testing.expect_value(t, intent, dd.Signing_Intent{})
		testing.expect_value(t, err, item.expected)
	}
}
