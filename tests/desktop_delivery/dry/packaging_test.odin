package desktop_delivery_dry

import delivery "../../../odin/desktopdelivery"
import "core:encoding/xml"
import "core:mem"
import "core:strings"
import "core:testing"

fixture_credentials :: `mode = "developer-id-plan"
identity_ref = "fixture-identity"
team_id = "TESTTEAM01"
bundle_id = "com.tacogips.noko.app"
notary_profile = "fixture-notary"
`
fixture_origin :: `origin = "https://login.example.test"
application_id = "TESTTEAM01.com.tacogips.noko.app"
`
configured :: fixture_credentials + fixture_origin
unprovisioned :: `mode = "unprovisioned"`
no_domains :: fixture_credentials + "domains = 'none'\n"

fake_pin :: delivery.Bundle_Pin{generation = {0 = 7}, digest = {0 = 42}}
fixture_request :: delivery.Request{
	verb = .Package, bundle = fake_pin, signing_file = "fixture.toml", dry_run = true,
}

@(test)
package_admission_refuses_live_or_unpinned_input :: proc(t: ^testing.T) {
	for flag in ([]bool{false, true}) {
		testing.expect_value(t, delivery.package_dry_run(flag, nil), flag)
		testing.expect(t, delivery.package_dry_run(flag, "1"))
		for setting in ([]string{"", "0", "2", " 1", "true"}) {
			testing.expect(t, !delivery.package_dry_run(flag, setting))
		}
	}
	bundle := delivery.Bundle{version = "1.2.3", tree_digest = fake_pin.digest}
	for leaf in ([]string{"", ".", "..", "../fixture.toml", "/fixture.toml", "a/b", "a\\b", "a\x00b", "--help"}) {
		request := fixture_request
		request.signing_file = leaf
		result, err := delivery.plan_package(request, fake_pin, &bundle, configured, context.allocator)
		testing.expect_value(t, err, delivery.Error.Invalid)
		testing.expect_value(t, result.provisioning, delivery.Provisioning.Invalid)
	}
	req := fixture_request
	req.dry_run = false
	_, live := delivery.plan_package(req, fake_pin, &bundle, configured, context.allocator)
	testing.expect_value(t, live, delivery.Error.Authority)
	req = fixture_request
	req.review[0] = 1
	_, irrelevant := delivery.plan_package(req, fake_pin, &bundle, configured, context.allocator)
	testing.expect_value(t, irrelevant, delivery.Error.Invalid)
	inspected := fake_pin
	inspected.generation[0] += 1
	_, generation := delivery.plan_package(fixture_request, inspected, &bundle, configured, context.allocator)
	testing.expect_value(t, generation, delivery.Error.Pin)
	bundle.tree_digest[0] += 1
	_, mismatch := delivery.plan_package(fixture_request, fake_pin, &bundle, configured, context.allocator)
	testing.expect_value(t, mismatch, delivery.Error.Pin)
}

@(test)
package_plan_has_no_provisioned_capabilities :: proc(t: ^testing.T) {
	bundle := delivery.Bundle{version = "1.2.3", tree_digest = fake_pin.digest}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	for text in ([]string{
		fixture_credentials + "origin = 'https://login.example.test'\napplication_id = 'OTHERTEAM1.com.tacogips.noko.app'",
		"mode = 'developer-id-plan'\nidentity_ref = 'fixture'\nbundle_id = 'com.tacogips.noko.app'\nnotary_profile = 'fixture'\n" + fixture_origin,
		configured + "allow_jit = 'true'\n",
		configured + "team_id = 'TESTTEAM01'\n",
	}) {
		result, err := delivery.plan_package(fixture_request, fake_pin, &bundle, text, a)
		testing.expect(t, err != .None)
		testing.expect_value(t, result.provisioning, delivery.Provisioning.Invalid)
	}
	plain, plain_err := delivery.plan_package(fixture_request, fake_pin, &bundle, unprovisioned, a)
	testing.expect_value(t, plain_err, delivery.Error.None)
	testing.expect_value(t, plain.provisioning, delivery.Provisioning.Unprovisioned)
	testing.expect(t, !plain.passkeys_available && len(plain.entitlements) == 0 && len(plain.actions) == 0 &&
		plain.artifact_name == "" && plain.bundle_digest == fake_pin.digest)

	for configuration in ([]string{no_domains, configured}) {
		result, err := delivery.plan_package(fixture_request, fake_pin, &bundle, configuration, a)
		if !testing.expect_value(t, err, delivery.Error.None) {return}
		testing.expect(t, !result.passkeys_available)
		testing.expect_value(t, result.provisioning, delivery.Provisioning.Plan_Only)
		assert_decoded_plist(t, result.entitlements, configuration == configured, a)
	}
}

assert_decoded_plist :: proc(t: ^testing.T, plist: []u8, with_domain: bool, a: mem.Allocator) {
	options := xml.DEFAULT_OPTIONS
	options.flags += {.Trim_Whitespace}
	doc, err := xml.parse(string(plist), options, allocator = a)
	defer xml.destroy(doc)
	if !testing.expect(t, err == .None && doc != nil) {return}
	dict, ok := xml.find_child_by_ident(doc, 0, "dict")
	if !testing.expect(t, ok && doc.elements[0].ident == "plist") {return}
	if !with_domain {
		testing.expect_value(t, len(doc.elements[dict].value), 0)
		return
	}
	testing.expect_value(t, len(doc.elements[dict].value), 2)
	key, has_key := xml.find_child_by_ident(doc, dict, "key")
	array, has_array := xml.find_child_by_ident(doc, dict, "array")
	if !testing.expect(t, has_key && has_array) {return}
	if !testing.expect_value(t, len(doc.elements[key].value), 1) {return}
	testing.expect(t, doc.elements[key].value[0] == xml.Value("com.apple.developer.associated-domains"))
	testing.expect_value(t, len(doc.elements[array].value), 1)
	item, has_item := xml.find_child_by_ident(doc, array, "string")
	if !testing.expect(t, has_item) {return}
	if !testing.expect_value(t, len(doc.elements[item].value), 1) {return}
	entry, is_string := doc.elements[item].value[0].(string)
	if !testing.expect(t, is_string) {return}
	testing.expect_value(t, entry, "webcredentials:login.example.test")
	view := delivery.Entitlement_View{true, .Array, true, {entry}}
	testing.expect_value(t, delivery.compare_domains("https://login.example.test", view), delivery.Decision.Allow)
	testing.expect_value(t, delivery.compare_domains("https://sibling.example.test", view), delivery.Decision.Mismatch)
}

@(test)
package_action_vectors_match_the_reviewed_order :: proc(t: ^testing.T) {
	bundle := delivery.Bundle{version = "1.2.3-rc.1+fixture", tree_digest = fake_pin.digest}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	result, err := delivery.plan_package(fixture_request, fake_pin, &bundle, configured, a)
	if !testing.expect_value(t, err, delivery.Error.None) {return}
	testing.expect_value(t, result.artifact_name, "noko-app-1.2.3-rc.1+fixture-darwin-arm64.dmg")
	expected := [?]struct{ kind: delivery.Action_Kind, tool: delivery.Tool, argv: string }{
		{.Sign_Storage, .Codesign, "--force --sign <identity-ref> --options runtime --timestamp <app>/Contents/MacOS/noko-storage"},
		{.Sign_CLI, .Codesign, "--force --sign <identity-ref> --options runtime --timestamp <app>/Contents/MacOS/noko"},
		{.Sign_App_Executable, .Codesign, "--force --sign <identity-ref> --options runtime --timestamp <app>/Contents/MacOS/noko-app"},
		{.Sign_App, .Codesign, "--force --sign <identity-ref> --options runtime --timestamp --entitlements <app-entitlements> <app>"},
		{.Verify_Storage, .Codesign, "--verify --strict --verbose=2 -R <storage-requirement> <app>/Contents/MacOS/noko-storage"},
		{.Verify_CLI, .Codesign, "--verify --strict --verbose=2 -R <cli-requirement> <app>/Contents/MacOS/noko"},
		{.Verify_App_Executable, .Codesign, "--verify --strict --verbose=2 -R <app-requirement> <app>/Contents/MacOS/noko-app"},
		{.Verify_App, .Codesign, "--verify --strict --verbose=2 -R <app-requirement> <app>"},
		{.Zip_App, .Ditto, "-c -k --keepParent <app> <app-zip>"},
		{.Notarize_App, .Notarytool, "submit <app-zip> --keychain-profile <notary-profile-ref> --wait"},
		{.Staple_App, .Stapler, "staple <app>"},
		{.Validate_App, .Stapler, "validate <app>"},
		{.Create_DMG, .Hdiutil, "create -volname Noko -srcfolder <dmg-source> -format UDZO <dmg>"},
		{.Sign_DMG, .Codesign, "--sign <identity-ref> --timestamp <dmg>"},
		{.Notarize_DMG, .Notarytool, "submit <dmg> --keychain-profile <notary-profile-ref> --wait"},
		{.Staple_DMG, .Stapler, "staple <dmg>"},
		{.Validate_DMG, .Stapler, "validate <dmg>"},
		{.Assess_DMG, .Spctl, "--assess --type open --context context:primary-signature <dmg>"},
		{.Checksum_DMG, .SHA256, "<dmg> <dmg-sha256>"},
	}
	if !testing.expect_value(t, len(result.actions), len(expected)) {return}
	for want, i in expected {
		action := result.actions[i]
		testing.expect_value(t, action.kind, want.kind)
		testing.expect_value(t, action.tool, want.tool)
		remaining := want.argv
		count := 0
		for word in strings.split_iterator(&remaining, " ") {
			if !testing.expect(t, count < len(action.arguments)) {break}
			testing.expect_value(t, action.arguments[count], word)
			count += 1
		}
		testing.expect_value(t, count, len(action.arguments))
	}
	for kind in ([]delivery.Action_Kind{.Notarize_App, .Notarize_DMG}) {
		testing.expect(t, strings.contains(delivery.action_requirement(kind), "Accepted"))
	}

	// A modified consumer-owned plan must not corrupt later calls.
	result.actions[0].arguments[0] = "<unexpected>"
	second, second_err := delivery.plan_package(fixture_request, fake_pin, &bundle, configured, a)
	if testing.expect_value(t, second_err, delivery.Error.None) {
		testing.expect_value(t, second.actions[0].arguments[0], "--force")
	}
}

@(test)
package_cask_preview_keeps_the_legacy_tar_separate :: proc(t: ^testing.T) {
	bundle := delivery.Bundle{version = "1.2.3", tree_digest = fake_pin.digest}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	plan, plan_err := delivery.plan_package(fixture_request, fake_pin, &bundle, configured, a)
	if !testing.expect_value(t, plan_err, delivery.Error.None) {return}
	dmg, dmg_err := delivery.render_cask(.Planned_DMG, {version = bundle.version}, a)
	tar, tar_err := delivery.render_cask(.Legacy_Tar, {version = "1.0", digest = fake_pin.digest}, a)
	testing.expect_value(t, dmg_err, delivery.Error.None)
	testing.expect_value(t, tar_err, delivery.Error.None)
	testing.expect_value(t, plan.artifact_name, "noko-app-1.2.3-darwin-arm64.dmg")
	testing.expect(t, strings.has_prefix(dmg, "=begin\n") && strings.contains(dmg, "-darwin-#{arch}.dmg"))
	testing.expect(t, strings.contains(dmg, "sha256 \"<final-dmg-sha256>\""))
	testing.expect(t, strings.contains(tar, "-darwin-#{arch}.tar.gz") && !strings.contains(tar, "  binary "))
}
