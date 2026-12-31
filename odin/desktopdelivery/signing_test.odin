#+test
package desktopdelivery

import "core:mem"
import "core:strings"
import "core:testing"

@(test)
dry_configuration_is_closed_and_bounded :: proc(t: ^testing.T) {
	intent, err := parse_signing_intent(" # fixture\r\nmode = 'unprovisioned' # only mode\r\n")
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, intent, Signing_Intent{mode = .Unprovisioned})

	base :: "mode = \"developer-id-plan\"\nidentity_ref = 'fixture'\nteam_id = 'TESTTEAM01'\n" +
		"bundle_id = 'com.tacogips.noko.app'\nnotary_profile = 'fixture-notary'\n"
	for text in ([]string{
		"", "mode = 'unprovisioned'\nidentity_ref = ''", "mode = 'live'",
		"mode = 'unprovisioned'\nmode = 'unprovisioned'",
		"mode = 'unprovisioned'\n[signing]", "\"mode\" = 'unprovisioned'",
		"mode = 'unprovisioned'\x00", "mode = 'unprovisioned'\r",
		base, base + "domains = 'none'\norigin = ''",
		base + "domains = 'none'\nentitlements = 'anything'",
		base + "domains = 'none'\nkeychain = 'anything'",
		base + "domains = 'none'\ncommand = 'anything'",
		base + "origin = 'https://login.example.test'\n",
	}) {
		result, problem := parse_signing_intent(text)
		testing.expect_value(t, problem, Error.Invalid)
		testing.expect_value(t, result, Signing_Intent{})
	}
	no_domains, no_domains_err := parse_signing_intent(base + "domains = 'none'")
	testing.expect_value(t, no_domains_err, Error.None)
	testing.expect_value(t, no_domains.domains, Domains_Choice.None)

	bounds, alloc_err := make([]u8, MAX_RECORD_BYTES + 1)
	if !testing.expect(t, alloc_err == nil) {return}
	defer delete(bounds)
	for &b in bounds {b = ' '}
	copy(bounds, "mode = 'unprovisioned' #")
	_, exact := parse_signing_intent(string(bounds[:MAX_RECORD_BYTES]))
	testing.expect_value(t, exact, Error.None)
	_, over := parse_signing_intent(string(bounds))
	testing.expect_value(t, over, Error.Bounds)
}

@(test)
dry_origin_and_entitlement_must_match_exactly :: proc(t: ^testing.T) {
	configured := Origin("https://login.example.test")
	good := Entitlement_View{true, .Array, true, {"webcredentials:login.example.test"}}
	testing.expect_value(t, compare_domains("", {}), Decision.Allow)
	testing.expect_value(t, compare_domains("", good), Decision.Mismatch)
	testing.expect_value(t, compare_domains(configured, {}), Decision.Mismatch)
	testing.expect_value(t, compare_domains(configured, good), Decision.Allow)
	for invalid in ([]Origin{
		"http://login.example.test", "https://localhost", "https://a.localhost", "https://test",
		"https://127.0.0.1", "https://127.1", "https://[::1]", "https://login.example.test:443",
		"https://login.example.test:8443", "https://Login.example.test", "https://*.example.test",
		"https://login.example.test/", "https://login.example.test?x", "https://login.example.test#x",
		"https://user@login.example.test", "https://login.example.test.", "https://a..test",
		"https://aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.test",
	}) {
		testing.expect_value(t, compare_domains(invalid, good), Decision.Malformed)
	}
	for wrong in ([][]string{
		{}, {"applinks:login.example.test"}, {"webcredentials:wrong.example.test"},
		{"webcredentials:example.test"}, {"webcredentials:login.example.test:443"},
		{"webcredentials:login.example.test?mode=developer"},
		{"webcredentials:login.example.test", "webcredentials:login.example.test"},
	}) {
		testing.expect_value(t, compare_domains(configured, {true, .Array, true, wrong}), Decision.Mismatch)
	}
	testing.expect_value(t, compare_domains(configured, {true, .Other, true, good.strings}), Decision.Malformed)
	testing.expect_value(t, compare_domains(configured, {true, .Array, false, good.strings}), Decision.Malformed)
	testing.expect_value(t, compare_domains(configured, {false, .Array, true, good.strings}), Decision.Malformed)

	label :: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
	max_host :: label + "." + label + "." + label + "." +
		"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
	testing.expect_value(t, len(max_host), 253)
	max_view := Entitlement_View{true, .Array, true, {"webcredentials:" + max_host}}
	testing.expect_value(t, compare_domains("https://" + max_host, max_view), Decision.Allow)
	testing.expect_value(t, compare_domains("https://" + max_host + "a", max_view), Decision.Malformed)
}

@(private = "file")
Dry_Test_Allocator :: struct {
	backing: mem.Allocator,
	count, fail_at: int,
}

@(private = "file")
fail_dry_allocation :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]u8, mem.Allocator_Error) {
	failure := cast(^Dry_Test_Allocator)data
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		failure.count += 1
		if failure.count == failure.fail_at {return nil, .Out_Of_Memory}
	}
	return failure.backing.procedure(failure.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(test)
dry_output_constructors_fail_closed :: proc(t: ^testing.T) {
	bundle := Bundle{version = "1.2.3", tree_digest = {0 = 42}}
	intent := Signing_Intent{
		mode = .Developer_ID_Plan, domains = .Configured,
		bundle_id = BUNDLE_ID, team_id = "TESTTEAM01", identity_ref = "fixture-signing",
		notary_profile = "fixture-profile", origin = "https://login.example.test",
		application_id = "TESTTEAM01.com.tacogips.noko.app",
	}
	success := false
	for fail_at in 1 ..= 16 {
		backing: [8192]u8
		arena: mem.Arena
		mem.arena_init(&arena, backing[:])
		failure := Dry_Test_Allocator{mem.arena_allocator(&arena), 0, fail_at}
		allocator := mem.Allocator{fail_dry_allocation, &failure}
		result, err := plan(&bundle, intent, allocator)
		if err == .None {
			testing.expect_value(t, failure.count, fail_at - 1)
			testing.expect_value(t, result.provisioning, Provisioning.Plan_Only)
			success = true
			break
		}
		testing.expect_value(t, err, Error.Allocation)
		testing.expect_value(t, failure.count, fail_at)
		testing.expect(t, result.provisioning == .Invalid && result.bundle_digest == (Digest{}) &&
			result.artifact_name == "" && !result.passkeys_available && len(result.entitlements) == 0 &&
			len(result.actions) == 0)
	}
	testing.expect(t, success)

	for kind in ([]Cask_Kind{.Legacy_Tar, .Planned_DMG}) {
		failure := Dry_Test_Allocator{context.allocator, 0, 1}
		text, err := render_cask(kind, {version = "1.2.3"}, {fail_dry_allocation, &failure})
		testing.expect_value(t, text, "")
		testing.expect_value(t, err, Error.Allocation)
		testing.expect_value(t, failure.count, 1)
	}
}

@(test)
dry_version_does_not_expand_cli_version_contract :: proc(t: ^testing.T) {
	for unsafe in ([]string{
		"1.2", "01.2.3", "1.2.3-01", "1.2.3-.", "1.2.3+a..b", "1.2.3+x+y",
		"1.2.3/other", "1.2.3+\x00", "1.2.3\nend", "1.2.3+\"",
	}) {
		testing.expect(t, !valid_dry_desktop_version(unsafe))
	}
	base := "1.2.3-beta.0+"
	padded: [MAX_VERSION_BYTES + 1]u8
	for &b in padded {b = 'a'}
	copy(padded[:], base)
	testing.expect(t, valid_dry_desktop_version(string(padded[:MAX_VERSION_BYTES])))
	testing.expect(t, !valid_dry_desktop_version(string(padded[:])))
	testing.expect(t, strings.has_prefix(PACKAGE_HELP, "noko-desktop-delivery package "))
}
