package imagenative

import dd "../../desktopdelivery"
import "core:strings"
import "core:unicode/utf8"

MAX_TOOL_STREAM :: 256 * 1024
MAX_TOOL_PATH :: 1023 // Darwin PATH_MAX includes the terminating NUL.
MAX_TOOL_WORDS :: 15
EMPTY_ENTITLEMENTS :: "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n" +
	"<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n" +
	"<plist version=\"1.0\"><dict/></plist>\n"

Apple_Tool :: enum { Invalid, Codesign, Ditto, Notarytool, Stapler, Spctl, Hdiutil }
Tool_Action :: enum {
	Invalid, Sign, Verify_Signature, Zip, Submit, Staple, Validate_Ticket, Assess,
	Create_Image, Verify_Image, Attach, Detach,
}
Tool_Target :: enum { Invalid, Storage, CLI, Main, App, DMG }
Tool_Scope :: enum { Invalid, Production, Candidate, Copy }
Tool_Error :: enum {
	Invalid, None, Policy, Authority, Identity, Bounds, Malformed, Failed,
	Rejected, Recycled, Cancelled, Timeout, Recovery_Required,
}
Network_Effect :: enum { Timestamp, Submit_App, Submit_DMG, Staple_App, Staple_DMG, Validate, Assess }
Network_Permissions :: bit_set[Network_Effect]

Named_Pin :: struct {
	path: string,
	id: dd.Root_ID,
	digest: dd.Digest,
}

Keychain_Binding :: struct {
	policy_digest: dd.Digest,
	keychain_path: string,
	keychain_id: dd.Root_ID,
	selector, profile, team: string,
	leaf: dd.Digest,
}

Keychain_Observation :: struct {
	binding: Keychain_Binding,
	// Security/host preflight independently reobserves the mapping and tests
	// noninteractive access to both facilities against this exact keychain.
	unique_developer_id, trusted_chain, signing_access, notary_access: bool,
}

// Decoded by the authority owner from the independently pinned host policy.
// Paths and selectors in this structure are never populated from request data.
Tool_Policy :: struct {
	signing: Keychain_Binding,
	identity_ref, profile_ref: string,
	storage_id, cli_id: string,
	developer_root: string,
	tools: [Apple_Tool]Named_Pin,
	timeout: [Apple_Tool]u64, // monotonic ticks in the same clock as the authority
}

Tool_Authority :: struct {
	attempt: dd.ID,
	scope: Tool_Scope,
	policy_digest, request_digest: dd.Digest,
	version: string,
	signing_text: string, // Closed Signing_Intent syntax, containing inert references.
	network: Network_Permissions,
	deadline: u64,
}

// Private operand paths chosen by the filesystem owner for this attempt.
Tool_Paths :: struct {
	source, app, zip, dmg, entitlements, mountpoint: string,
}

Tool_Intent :: struct {
	action: Tool_Action,
	target: Tool_Target,
	// Mounted operations are limited to app verification, ticket validation
	// and assessment, with an independently bound attachment.
	mounted: bool,
}

// Observations from the current held source, output and tool descriptors.
// operands_held includes the grant-specific identities of all argv operands.
Tool_Preflight :: struct {
	now: u64,
	invocation_id: dd.ID,
	tool: Named_Pin,
	keychain: Keychain_Observation,
	subject: Named_Pin, // exact ZIP/DMG for Submit, exact DMG for Attach
	prior_app: Submission_Receipt, // required before the DMG submission
	source_only_noko_app: bool, // independent private source inventory before Create_Image
	entitlements: Named_Pin,
	mountpoint_id: dd.Root_ID, // underlying private directory before Attach
	attachment: Attachment,
	verified_mount: Verified_Mount, // required for forward Detach
	current_mount: Mount_Observation,
	authority_current, operands_held, output_absent, mountpoint_fresh: bool,
}

// Construct through build_tool. Argument strings borrow policy, paths and
// preflight storage. Keep those inputs immutable through result interpretation.
Tool_Invocation :: struct {
	authority: Tool_Authority,
	id: dd.ID,
	intent: Tool_Intent,
	tool: Apple_Tool,
	executable: Named_Pin,
	keychain: Keychain_Binding,
	subject, entitlements: Named_Pin,
	prior_app: Submission_Receipt,
	mountpoint: string,
	mountpoint_id: dd.Root_ID,
	attachment: Attachment,
	start_after, deadline: u64,
	network_allowed: bool,
	words: [MAX_TOOL_WORDS]string,
	word_count: int,
	requirement: [512]u8,
	requirement_len: int,
	target_storage: [MAX_TOOL_PATH]u8,
	target_len: int,
}

@(private)
APPLE_PATH :: #partial [Apple_Tool]string{
	.Codesign = "/usr/bin/codesign",
	.Ditto = "/usr/bin/ditto",
	.Spctl = "/usr/sbin/spctl",
	.Hdiutil = "/usr/bin/hdiutil",
}

@(private)
root_pin_valid :: proc(id: dd.Root_ID) -> bool {
	return id.device != 0 && id.inode != 0
}

@(private)
named_pin_valid :: proc(pin: Named_Pin) -> bool {
	return tool_path_valid(pin.path) && root_pin_valid(pin.id) && pin.digest != (dd.Digest{})
}

@(private)
tool_path_valid :: proc(path: string) -> bool {
	if len(path) < 2 || len(path) > MAX_TOOL_PATH || path[0] != '/' || !utf8.valid_string(path) {
		return false
	}
	start := 1
	for i in 1 ..= len(path) {
		if i == len(path) || path[i] == '/' {
			if path[start:i] == "" || path[start:i] == "." || path[start:i] == ".." do return false
			start = i + 1
		} else if path[i] < ' ' || path[i] == 127 {
			return false
		}
	}
	return true
}

@(private)
tool_child :: proc(path, parent, leaf: string) -> bool {
	return strings.has_prefix(path, parent) && len(path) > len(parent) &&
		path[len(parent)] == '/' && path[len(parent)+1:] == leaf
}

@(private)
tool_under :: proc(path, parent: string) -> bool {
	return strings.has_prefix(path, parent) && len(path) > len(parent) && path[len(parent)] == '/'
}

@(private)
tool_distinct :: proc(a, b: string) -> bool {
	return a != b && !tool_under(a, b) && !tool_under(b, a)
}

@(private)
policy_word :: proc(s: string) -> bool {
	// One non-option, printable UTF-8 word. The host mapping supplies this
	// whole argv element and its independent identity/access observation.
	if len(s) == 0 || len(s) > dd.MAX_SIGNING_LEAF_BYTES || s[0] <= ' ' ||
	   s[0] == '-' || !utf8.valid_string(s) {
		return false
	}
	for i in 0 ..< len(s) {
		if s[i] < ' ' || s[i] == 127 do return false
	}
	return true
}

@(private)
identifier_word :: proc(s: string) -> bool {
	if len(s) == 0 || len(s) > dd.MAX_SIGNING_REFERENCE_BYTES do return false
	for i in 0 ..< len(s) {
		c := s[i]
		if ('A' <= c && c <= 'Z') || ('a' <= c && c <= 'z') || ('0' <= c && c <= '9') ||
		   c == '.' || c == '-' {
			continue
		}
		return false
	}
	return true
}

validate_tool_policy :: proc(policy: ^Tool_Policy, authority: Tool_Authority) -> Tool_Error {
	if policy == nil || authority.attempt == (dd.ID{}) || authority.policy_digest == (dd.Digest{}) ||
	   authority.deadline == 0 || authority.request_digest == (dd.Digest{}) ||
	   (authority.scope != .Production && authority.scope != .Candidate && authority.scope != .Copy) {
		return .Authority
	}
	signing := policy.signing
	intent, syntax := dd.parse_signing_intent(authority.signing_text)
	if syntax == .Bounds do return .Bounds
	if _, version_error := dd.short_version(authority.version); version_error != .None do return .Policy
	if signing.policy_digest != authority.policy_digest || syntax != .None || intent.mode != .Developer_ID_Plan ||
	   intent.domains != .None || signing.team != intent.team_id || policy.identity_ref != intent.identity_ref ||
	   policy.profile_ref != intent.notary_profile || !tool_path_valid(signing.keychain_path) ||
	   !root_pin_valid(signing.keychain_id) || signing.leaf == (dd.Digest{}) ||
	   !policy_word(signing.selector) || !policy_word(signing.profile) ||
	   !identifier_word(policy.storage_id) || !identifier_word(policy.cli_id) ||
	   policy.storage_id == policy.cli_id || policy.storage_id == dd.BUNDLE_ID ||
	   policy.cli_id == dd.BUNDLE_ID || !tool_path_valid(policy.developer_root) {
		return .Policy
	}
	apple_paths := APPLE_PATH
	for tool in Apple_Tool {
		if tool == .Invalid do continue
		pin := policy.tools[tool]
		if !named_pin_valid(pin) || policy.timeout[tool] == 0 do return .Policy
		switch tool {
		case .Notarytool, .Stapler:
			leaf := "notarytool" if tool == .Notarytool else "stapler"
			if !tool_under(pin.path, policy.developer_root) ||
			   pin.path[strings.last_index_byte(pin.path, '/')+1:] != leaf {
				return .Policy
			}
		case .Codesign, .Ditto, .Spctl, .Hdiutil:
			if pin.path != apple_paths[tool] do return .Policy
		case .Invalid:
			return .Policy
		}
	}
	return .None
}

@(private)
keychain_current :: proc(binding: Keychain_Binding, observed: Keychain_Observation) -> bool {
	return observed.binding == binding && observed.unique_developer_id && observed.trusted_chain &&
		observed.signing_access && observed.notary_access
}

@(private)
tool_for :: proc(intent: Tool_Intent) -> Apple_Tool {
	target := intent.target
	app := target == .App
	dmg := target == .DMG
	code := app || target == .Storage || target == .CLI || target == .Main
	if intent.mounted {
		#partial switch intent.action {
		case .Verify_Signature:
			if !code do return .Invalid
		case .Validate_Ticket, .Assess:
			if !app do return .Invalid
		case:
			return .Invalid
		}
	}
	switch intent.action {
	case .Sign, .Verify_Signature:
		if code || dmg do return .Codesign
	case .Zip:
		if app do return .Ditto
	case .Submit:
		if app || dmg do return .Notarytool
	case .Staple, .Validate_Ticket:
		if app || dmg do return .Stapler
	case .Assess:
		if app || dmg do return .Spctl
	case .Create_Image, .Verify_Image, .Attach, .Detach:
		if dmg do return .Hdiutil
	case .Invalid:
		return .Invalid
	}
	return .Invalid
}

@(private)
production_only :: proc(action: Tool_Action) -> bool {
	return action == .Sign || action == .Zip || action == .Submit ||
		action == .Staple || action == .Create_Image
}

@(private)
tool_network :: proc(intent: Tool_Intent) -> (Network_Effect, bool, bool) {
	app := intent.target == .App
	#partial switch intent.action {
	case .Sign:            return .Timestamp, true, true
	case .Submit:          return (.Submit_App if app else .Submit_DMG), true, true
	case .Staple:          return (.Staple_App if app else .Staple_DMG), true, true
	case .Validate_Ticket: return .Validate, true, false
	case .Assess:          return .Assess, true, false
	case:                  return {}, false, false
	}
}

@(private)
dmg_name_matches :: proc(path, version: string) -> bool {
	if !tool_path_valid(path) do return false
	leaf := path[strings.last_index_byte(path, '/')+1:]
	prefix :: "noko-app-"
	suffix :: "-darwin-arm64.dmg"
	return len(leaf) == len(prefix) + len(version) + len(suffix) &&
		strings.has_prefix(leaf, prefix) && strings.has_suffix(leaf, suffix) &&
		leaf[len(prefix):len(leaf)-len(suffix)] == version
}

// Resolve a path below its approved app root without allocating or accepting
// an arbitrary executable operand. The caller supplies storage for derived words.
@(private)
executable_path :: proc(app: string, target: Tool_Target, storage: ^[MAX_TOOL_PATH]u8) -> int {
	suffix: string
	#partial switch target {
	case .Storage: suffix = "/Contents/MacOS/" + dd.ROLE_LEAVES[.Storage]
	case .CLI:     suffix = "/Contents/MacOS/" + dd.ROLE_LEAVES[.CLI]
	case .Main:    suffix = "/Contents/MacOS/" + dd.ROLE_LEAVES[.App]
	case:         return 0
	}
	if len(app) + len(suffix) > len(storage) do return 0
	n := copy(storage[:], app)
	return n + copy(storage[n:], suffix)
}

@(private)
tool_identifier :: proc(policy: ^Tool_Policy, target: Tool_Target) -> string {
	switch target {
	case .Storage: return policy.storage_id
	case .CLI:     return policy.cli_id
	case .Main, .App: return dd.BUNDLE_ID
	case .Invalid, .DMG: return ""
	}
	return ""
}

@(private)
make_requirement :: proc(out: ^[512]u8, identifier, team: string) -> int {
	n := 0
	if identifier != "" {
		n += copy(out[n:], "identifier \"")
		n += copy(out[n:], identifier)
		n += copy(out[n:], "\" and ")
	}
	n += copy(out[n:], "anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists" +
		" and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"")
	n += copy(out[n:], team)
	n += copy(out[n:], "\"")
	return n
}

@(private)
set_tool_words :: proc(invocation: ^Tool_Invocation, words: ..string) {
	invocation.words[0] = invocation.executable.path
	assert(len(words) < len(invocation.words))
	invocation.word_count = 1 + copy(invocation.words[1:], words)
}

// Includes argv[0]. The view borrows immutable invocation storage for the
// lifetime of the child. Only build_tool and this accessor construct argv.
tool_argv :: proc(invocation: ^Tool_Invocation) -> (words: [MAX_TOOL_WORDS]string, count: int) {
	if invocation == nil || invocation.word_count < 2 || invocation.word_count > MAX_TOOL_WORDS do return {}, 0
	words = invocation.words
	count = invocation.word_count
	if invocation.target_len != 0 {
		words[count-1] = string(invocation.target_storage[:invocation.target_len])
	}
	if invocation.requirement_len != 0 {
		words[5] = string(invocation.requirement[:invocation.requirement_len])
	}
	return
}

// The source, grant, path/descriptor and process owners supply normalized
// observations. This call prepares one invocation and performs no IO.
build_tool :: proc(policy: ^Tool_Policy, authority: Tool_Authority, paths: Tool_Paths,
                   intent: Tool_Intent, preflight: Tool_Preflight) -> (Tool_Invocation, Tool_Error) {
	if err := validate_tool_policy(policy, authority); err != .None do return {}, err
	tool := tool_for(intent)
	if tool == .Invalid || (production_only(intent.action) && authority.scope != .Production) {
		return {}, .Invalid
	}
	if !preflight.authority_current || !preflight.operands_held ||
	   preflight.invocation_id == (dd.ID{}) {
		return {}, .Authority
	}
	if preflight.now >= authority.deadline do return {}, .Timeout
	if preflight.tool != policy.tools[tool] do return {}, .Identity
	network_effect, network_possible, network_required := tool_network(intent)
	network_allowed := network_possible && network_effect in authority.network
	if network_required && !network_allowed do return {}, .Authority
	if (intent.action == .Sign || intent.action == .Submit) &&
	   !keychain_current(policy.signing, preflight.keychain) {
		return {}, .Policy
	}

	invocation := Tool_Invocation{
		authority = authority, id = preflight.invocation_id, intent = intent, tool = tool,
		executable = preflight.tool, keychain = policy.signing, start_after = preflight.now,
		deadline = preflight.now + min(policy.timeout[tool], authority.deadline - preflight.now),
		network_allowed = network_allowed,
	}
	if intent.mounted {
		if !attachment_for(preflight.attachment, authority) ||
		   !mount_current(preflight.attachment, preflight.current_mount) ||
		   !tool_child(paths.app, preflight.attachment.mountpoint, dd.BUNDLE_NAME) {
			return {}, .Identity
		}
		invocation.attachment = preflight.attachment
	} else if intent.target != .DMG {
		if authority.scope != .Production || !tool_path_valid(paths.source) ||
		   !tool_child(paths.app, paths.source, dd.BUNDLE_NAME) {
			return {}, .Identity
		}
	}

	target := paths.app
	if intent.target == .DMG {
		target = paths.dmg
		if !dmg_name_matches(target, authority.version) do return {}, .Identity
	} else {
		if !tool_path_valid(paths.app) do return {}, .Identity
		if intent.target != .App {
			invocation.target_len = executable_path(paths.app, intent.target, &invocation.target_storage)
			if invocation.target_len == 0 do return {}, .Bounds
			target = "" // Resolved by the accessor after the invocation is placed in its owner's storage.
		}
	}
	keychain := policy.signing.keychain_path
	selector := policy.signing.selector
	identifier := tool_identifier(policy, intent.target)
	switch intent.action {
	case .Sign:
		if intent.target == .DMG {
			set_tool_words(&invocation, "--sign", selector, "--keychain", keychain, "--timestamp", target)
		} else if intent.target == .App {
			if !tool_path_valid(paths.entitlements) || !tool_distinct(paths.entitlements, paths.source) ||
			   !named_pin_valid(preflight.entitlements) || preflight.entitlements.path != paths.entitlements ||
			   preflight.entitlements.digest != dd.digest_bytes(transmute([]u8)string(EMPTY_ENTITLEMENTS)) {
				return {}, .Identity
			}
			invocation.entitlements = preflight.entitlements
			set_tool_words(&invocation, "--force", "--sign", selector, "--keychain", keychain,
				"--options", "runtime", "--timestamp", "--identifier", identifier,
				"--entitlements", paths.entitlements, target)
		} else {
			set_tool_words(&invocation, "--force", "--sign", selector, "--keychain", keychain,
				"--options", "runtime", "--timestamp", "--identifier", identifier, target)
		}
	case .Verify_Signature:
		invocation.requirement_len = make_requirement(&invocation.requirement, identifier, policy.signing.team)
		set_tool_words(&invocation, "--verify", "--strict", "--verbose=2", "-R", "", target)
	case .Zip:
		if !zip_path_valid(paths) || !preflight.output_absent do return {}, .Identity
		set_tool_words(&invocation, "-c", "-k", "--keepParent", target, paths.zip)
	case .Submit:
		submitted := target
		if intent.target == .App {
			if !zip_path_valid(paths) do return {}, .Identity
			submitted = paths.zip
		}
		if !named_pin_valid(preflight.subject) || preflight.subject.path != submitted do return {}, .Identity
		if intent.target == .DMG {
			if !app_submission_for(preflight.prior_app, authority, invocation.id) do return {}, .Identity
			invocation.prior_app = preflight.prior_app
		}
		invocation.subject = preflight.subject
		set_tool_words(&invocation, "submit", submitted, "--keychain-profile", policy.signing.profile,
			"--keychain", keychain, "--wait", "--output-format", "json")
	case .Staple:
		set_tool_words(&invocation, "staple", target)
	case .Validate_Ticket:
		set_tool_words(&invocation, "validate", target)
	case .Assess:
		if intent.target == .DMG {
			set_tool_words(&invocation, "--assess", "--type", "open", "--context", "context:primary-signature", target)
		} else {
			set_tool_words(&invocation, "--assess", "--type", "execute", target)
		}
	case .Create_Image:
		if !preflight.output_absent || !preflight.source_only_noko_app || !tool_path_valid(paths.source) || !tool_distinct(paths.source, target) ||
		   !tool_path_valid(paths.app) || !tool_child(paths.app, paths.source, dd.BUNDLE_NAME) ||
		   paths.source[:strings.last_index_byte(paths.source, '/')] != target[:strings.last_index_byte(target, '/')] {
			return {}, .Identity
		}
		set_tool_words(&invocation, "create", "-volname", "Noko", "-srcfolder", paths.source, "-format", "UDZO", target)
	case .Verify_Image:
		set_tool_words(&invocation, "verify", target)
	case .Attach:
		if !preflight.mountpoint_fresh || !tool_path_valid(paths.mountpoint) ||
		   len(paths.mountpoint) > MAX_TOOL_PATH-len("/" + dd.BUNDLE_NAME) ||
		   !tool_distinct(paths.mountpoint, target) ||
		   (paths.source != "" && !tool_distinct(paths.mountpoint, paths.source)) ||
		   !root_pin_valid(preflight.mountpoint_id) ||
		   !named_pin_valid(preflight.subject) || preflight.subject.path != target {
			return {}, .Identity
		}
		invocation.subject = preflight.subject
		invocation.mountpoint = paths.mountpoint
		invocation.mountpoint_id = preflight.mountpoint_id
		set_tool_words(&invocation, "attach", "-readonly", "-nobrowse", "-noautoopen", "-plist",
			"-mountpoint", paths.mountpoint, target)
	case .Detach:
		mount := preflight.verified_mount.attachment
		if !attachment_for(mount, authority) || preflight.verified_mount.inventory == (dd.Digest{}) ||
		   mount.image.path != target || mount.mountpoint != paths.mountpoint ||
		   !mount_current(mount, preflight.current_mount) {
			return {}, .Identity
		}
		invocation.attachment = mount
		set_tool_words(&invocation, "detach", mount.device)
	case .Invalid:
		return {}, .Invalid
	}
	return invocation, .None
}

@(private)
zip_path_valid :: proc(paths: Tool_Paths) -> bool {
	return tool_path_valid(paths.zip) && strings.has_suffix(paths.zip, ".zip") &&
		tool_distinct(paths.zip, paths.source)
}
