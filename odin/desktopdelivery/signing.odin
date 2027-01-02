package desktopdelivery

import au "../authusers"
import wa "../webauth"
import "core:mem"
import "core:strings"

PACKAGE_HELP :: "noko-desktop-delivery package --bundle PIN --dry-run --signing FILE\n" +
	"  Plan only. NOKO_PACKAGING_DRY_RUN=1 can supply --dry-run.\n" +
	"  FILE is a signing configuration leaf in the pinned workspace.\n"

MAX_SIGNING_LEAF_BYTES :: 255
MAX_SIGNING_REFERENCE_BYTES :: 128

// A present empty environment value is invalid, even with the flag.
package_dry_run :: proc(flag: bool, setting: Maybe(string)) -> bool {
	if value, present := setting.?; present {return value == "1"}
	return flag
}

// Call before opening the workspace or resolving the signing file. The command
// must first reject duplicate/unknown options and normalize the dry-run flag.
validate_package_request :: proc(request: Request) -> Error {
	if request.verb != .Package ||
	   request.build_request != (Build_Request{}) || request.build != (Build_Pin{}) ||
	   request.expect != (State{}) || request.transaction != (ID{}) ||
	   request.review != (Digest{}) {
		return .Invalid
	}
	if !request.dry_run {return .Authority}
	if request.bundle.generation == (ID{}) || request.bundle.digest == (Digest{}) {return .Pin}
	if len(request.signing_file) > MAX_SIGNING_LEAF_BYTES {return .Bounds}
	if !inert_signing_name(request.signing_file) {return .Invalid}
	return .None
}

// The platform caller reads only from the pinned workspace and supplies the
// exact Bundle_Pin returned by independent inspection of the requested slot.
plan_package :: proc(
	request: Request, inspected_pin: Bundle_Pin, bundle: ^Bundle, signing_text: string,
	allocator: mem.Allocator,
) -> (Plan, Error) {
	if err := validate_package_request(request); err != .None {return {}, err}
	if bundle == nil || inspected_pin != request.bundle || bundle.tree_digest != inspected_pin.digest {
		return {}, .Pin
	}
	intent, err := parse_signing_intent(signing_text)
	if err != .None {return {}, err}
	return plan(bundle, intent, allocator)
}

@(private)
signing_alnum :: proc(c: u8) -> bool {
	return ('a' <= c && c <= 'z') || ('A' <= c && c <= 'Z') || ('0' <= c && c <= '9')
}

@(private)
inert_signing_name :: proc(text: string) -> bool {
	if len(text) == 0 || !signing_alnum(text[0]) {return false}
	for i in 0 ..< len(text) {
		c := text[i]
		if !signing_alnum(c) && c != '.' && c != '_' && c != '-' {return false}
	}
	return true
}

@(private)
signing_host :: proc(origin: Origin) -> (string, bool) {
	text := string(origin)
	scheme :: "https://"
	if len(text) > len(scheme) + au.MAX_HOST_BYTES || !strings.has_prefix(text, scheme) {
		return "", false
	}
	parsed, ok := au.parse_origin(text)
	if !ok || au.origin_text(&parsed) != text {return "", false}
	host := wa.rp_id_of(text)
	if host != text[len(scheme):] || strings.index_byte(host, '.') < 0 ||
	   strings.has_suffix(host, ".localhost") {
		return "", false
	}
	return host, true
}

DOMAIN_SERVICE :: "webcredentials:"
DOMAIN_ENTITLEMENT_KEY :: "com.apple.developer.associated-domains"

// Empty origin denotes the explicit choice to omit the entitlement. Allow
// denotes a byte-for-byte entitlement match, independent of native capability.
compare_domains :: proc(origin: Origin, view: Entitlement_View) -> Decision {
	host: string
	if origin != "" {
		ok: bool
		host, ok = signing_host(origin)
		if !ok {return .Malformed}
	}
	if !view.present {
		if view.kind != .Invalid || view.all_strings || len(view.strings) != 0 {return .Malformed}
		return .Allow if origin == "" else .Mismatch
	}
	if view.kind != .Array || !view.all_strings {return .Malformed}
	if origin == "" || len(view.strings) != 1 {return .Mismatch}
	entry := view.strings[0]
	if !strings.has_prefix(entry, DOMAIN_SERVICE) || entry[len(DOMAIN_SERVICE):] != host {
		return .Mismatch
	}
	return .Allow
}

@(private)
validate_signing_intent :: proc(intent: Signing_Intent) -> Error {
	if intent.mode == .Unprovisioned {
		if intent != (Signing_Intent{mode = .Unprovisioned}) {return .Invalid}
		return .None
	}
	if intent.mode != .Developer_ID_Plan {return .Invalid}
	if len(intent.identity_ref) > MAX_SIGNING_REFERENCE_BYTES ||
	   len(intent.notary_profile) > MAX_SIGNING_REFERENCE_BYTES ||
	   len(intent.origin) > len("https://") + au.MAX_HOST_BYTES {
		return .Bounds
	}
	if !inert_signing_name(intent.identity_ref) || !inert_signing_name(intent.notary_profile) {
		return .Invalid
	}
	if len(intent.team_id) != 10 || intent.bundle_id != BUNDLE_ID {return .Identity}
	for i in 0 ..< len(intent.team_id) {
		c := intent.team_id[i]
		if !('A' <= c && c <= 'Z') && !('0' <= c && c <= '9') {return .Identity}
	}
	switch intent.domains {
	case .None:
		if intent.origin != "" || intent.application_id != "" {return .Invalid}
	case .Configured:
		if _, ok := signing_host(intent.origin); !ok {return .Invalid}
		id := intent.application_id
		if !strings.has_prefix(id, intent.team_id) || id[len(intent.team_id):] != "." + BUNDLE_ID {
			return .Identity
		}
	case .Invalid:
		return .Invalid
	}
	return .None
}

@(private)
Signing_Field :: enum { Mode, Identity, Team, Bundle, Profile, Domains, Origin, Application }

@(private)
signing_field :: proc(key: string) -> (Signing_Field, bool) {
	switch key {
	case "mode":           return .Mode, true
	case "identity_ref":   return .Identity, true
	case "team_id":        return .Team, true
	case "bundle_id":      return .Bundle, true
	case "notary_profile": return .Profile, true
	case "domains":        return .Domains, true
	case "origin":         return .Origin, true
	case "application_id": return .Application, true
	}
	return {}, false
}

@(private)
trim_signing_space :: proc(text: string) -> string {
	return strings.trim(text, " \t")
}

// Accept a closed, flat TOML subset with bare keys and single-line quoted
// values. Returned field strings borrow from text.
parse_signing_intent :: proc(text: string) -> (Signing_Intent, Error) {
	if len(text) > MAX_RECORD_BYTES {return {}, .Bounds}
	for i in 0 ..< len(text) {
		c := text[i]
		if c == '\r' && i + 1 < len(text) && text[i + 1] == '\n' {continue}
		if c != '\n' && c != '\t' && (c < ' ' || c > '~') {return {}, .Invalid}
	}
	rest := text
	seen: bit_set[Signing_Field]
	fields: [Signing_Field]string
	for source in strings.split_iterator(&rest, "\n") {
		line := trim_signing_space(strings.trim_suffix(source, "\r"))
		if line == "" || line[0] == '#' {continue}
		eq := strings.index_byte(line, '=')
		if eq < 0 {return {}, .Invalid}
		field, recognized := signing_field(trim_signing_space(line[:eq]))
		if !recognized || field in seen {return {}, .Invalid}
		value := trim_signing_space(line[eq + 1:])
		if len(value) < 2 || (value[0] != '"' && value[0] != '\'') {return {}, .Invalid}
		end := strings.index_byte(value[1:], value[0]) + 1
		if end == 0 {return {}, .Invalid}
		trailing := trim_signing_space(value[end + 1:])
		if trailing != "" && trailing[0] != '#' {return {}, .Invalid}
		fields[field] = value[1:end]
		seen += {field}
	}
	switch fields[.Mode] {
	case "unprovisioned":
		if seen != {.Mode} {return {}, .Invalid}
		return {mode = .Unprovisioned}, .None
	case "developer-id-plan":
		required: bit_set[Signing_Field] = {.Mode, .Identity, .Team, .Bundle, .Profile}
		intent := Signing_Intent{
			mode = .Developer_ID_Plan,
			identity_ref = fields[.Identity], team_id = fields[.Team],
			bundle_id = fields[.Bundle], notary_profile = fields[.Profile],
		}
		switch seen {
		case required + {.Domains}:
			if fields[.Domains] != "none" {return {}, .Invalid}
			intent.domains = .None
		case required + {.Origin, .Application}:
			intent.domains = .Configured
			intent.origin = Origin(fields[.Origin])
			intent.application_id = fields[.Application]
		case:
			return {}, .Invalid
		}
		if err := validate_signing_intent(intent); err != .None {return {}, err}
		return intent, .None
	}
	return {}, .Invalid
}

@(private)
dry_plist_head :: "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n" +
	"<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n" +
	"<plist version=\"1.0\">\n<dict>\n"
@(private)
dry_plist_tail :: "</dict>\n</plist>\n"

// Bundle borrows an independently inspected description. All allocated output
// belongs to the call's arena, including partial allocations on failure.
plan :: proc(bundle: ^Bundle, intent: Signing_Intent, allocator: mem.Allocator) -> (Plan, Error) {
	if bundle == nil || bundle.tree_digest == (Digest{}) {return {}, .Pin}
	if !valid_dry_desktop_version(bundle.version) {return {}, .Version}
	if err := validate_signing_intent(intent); err != .None {return {}, err}

	result := Plan{provisioning = .Unprovisioned, bundle_digest = bundle.tree_digest}
	if intent.mode == .Unprovisioned {return result, .None}

	name, name_err := strings.concatenate({"noko-app-", bundle.version, "-darwin-arm64.dmg"}, allocator)
	if name_err != nil {return {}, .Allocation}
	plist: string
	plist_err: mem.Allocator_Error
	if intent.domains == .Configured {
		host, _ := signing_host(intent.origin)
		plist, plist_err = strings.concatenate({
			dry_plist_head, "<key>", DOMAIN_ENTITLEMENT_KEY, "</key>\n<array>\n<string>",
			DOMAIN_SERVICE, host, "</string>\n</array>\n", dry_plist_tail,
		}, allocator)
	} else {
		plist, plist_err = strings.concatenate({dry_plist_head, dry_plist_tail}, allocator)
	}
	if plist_err != nil {return {}, .Allocation}
	actions, action_err := make_signing_actions(allocator)
	if action_err != .None {return {}, action_err}
	result.provisioning = .Plan_Only
	result.artifact_name = name
	result.entitlements = transmute([]u8)plist
	result.actions = actions
	return result, .None
}

@(private)
make_signing_actions :: proc(allocator: mem.Allocator) -> ([]Action, Error) {
	app :: "<app>"
	storage :: "<app>/Contents/MacOS/noko-storage"
	cli :: "<app>/Contents/MacOS/noko"
	main_executable :: "<app>/Contents/MacOS/noko-app"
	identity :: "<identity-ref>"
	profile :: "<notary-profile-ref>"
	entitlements :: "<app-entitlements>"
	zip :: "<app-zip>"
	dmg :: "<dmg>"
	// A verifier resolves each requirement independently from the approved
	// identity, team, and target. No raw signing reference appears in the plan.
	targets := [?]Action{
		{.Sign_Storage, .Codesign, {"--force", "--sign", identity, "--options", "runtime", "--timestamp", storage}},
		{.Sign_CLI, .Codesign, {"--force", "--sign", identity, "--options", "runtime", "--timestamp", cli}},
		{.Sign_App_Executable, .Codesign, {"--force", "--sign", identity, "--options", "runtime", "--timestamp", main_executable}},
		{.Sign_App, .Codesign, {"--force", "--sign", identity, "--options", "runtime", "--timestamp", "--entitlements", entitlements, app}},
		{.Verify_Storage, .Codesign, {"--verify", "--strict", "--verbose=2", "-R", "<storage-requirement>", storage}},
		{.Verify_CLI, .Codesign, {"--verify", "--strict", "--verbose=2", "-R", "<cli-requirement>", cli}},
		{.Verify_App_Executable, .Codesign, {"--verify", "--strict", "--verbose=2", "-R", "<app-requirement>", main_executable}},
		{.Verify_App, .Codesign, {"--verify", "--strict", "--verbose=2", "-R", "<app-requirement>", app}},
		{.Zip_App, .Ditto, {"-c", "-k", "--keepParent", app, zip}},
		{.Notarize_App, .Notarytool, {"submit", zip, "--keychain-profile", profile, "--wait"}},
		{.Staple_App, .Stapler, {"staple", app}},
		{.Validate_App, .Stapler, {"validate", app}},
		{.Create_DMG, .Hdiutil, {"create", "-volname", "Noko", "-srcfolder", "<dmg-source>", "-format", "UDZO", dmg}},
		{.Sign_DMG, .Codesign, {"--sign", identity, "--timestamp", dmg}},
		{.Notarize_DMG, .Notarytool, {"submit", dmg, "--keychain-profile", profile, "--wait"}},
		{.Staple_DMG, .Stapler, {"staple", dmg}},
		{.Validate_DMG, .Stapler, {"validate", dmg}},
		{.Assess_DMG, .Spctl, {"--assess", "--type", "open", "--context", "context:primary-signature", dmg}},
		{.Checksum_DMG, .SHA256, {dmg, "<dmg-sha256>"}},
	}
	// Allocate descriptor and argument storage once each. Argument text is
	// immutable static data. The copied slices can be changed by their owner.
	count := 0
	for target in targets {count += len(target.arguments)}
	actions, actions_err := make([]Action, len(targets), allocator)
	if actions_err != nil {return nil, .Allocation}
	args, args_err := make([]string, count, allocator)
	if args_err != nil {return nil, .Allocation}
	used := 0
	for target, i in targets {
		size := len(target.arguments)
		copy(args[used:][:size], target.arguments)
		actions[i] = {target.kind, target.tool, args[used:][:size]}
		used += size
	}
	return actions, .None
}

// Checks that remain outstanding even when the plan is rendered successfully.
action_requirement :: proc(kind: Action_Kind) -> string {
	#partial switch kind {
	case .Verify_Storage, .Verify_CLI:
		return "Verify approved signing identity and team, hardened runtime, timestamp and sealed bytes. Require empty effective entitlements."
	case .Verify_App_Executable, .Verify_App:
		return "Verify approved identity, team and bundle ID, hardened runtime, timestamp, sealed resources and exact effective entitlements. For a configured origin require matching profile and site webcredentials association."
	case .Notarize_App, .Notarize_DMG:
		return "Wait for an Accepted result for this submission before continuing."
	case .Create_DMG:
		return "Use a private image source containing only the verified, stapled Noko.app at the top level."
	case .Assess_DMG:
		return "Require successful Gatekeeper assessment and verify the approved DMG signing identity and team."
	case .Checksum_DMG:
		return "Hash final bytes after stapling, validation and assessment. Require a freshly inspected, independently approved final manifest of signed resources."
	case:
		return ""
	}
}
