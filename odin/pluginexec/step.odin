// The pure rules of a plugin workflow step (docs/migration/noko-plugin-steps.md
// sections 4 and 7.1): id matching, admission, the time limit and the digest
// that seals a target. Performs no effect.
package pluginexec

import "core:crypto/sha2"
import "core:strings"

MAX_STEP_ARGS      :: 256
MAX_STEP_ARG_BYTES :: 64 * 1024
DEFAULT_STEP_MS    :: 120_000
MAX_STEP_SECONDS   :: 3600

@(private)
STEP_DIGEST_TAG :: "noko-plugin-target-1"

// The members "sandbox" and "timeout_seconds" of an action. valid is false for
// a wrong type, word or range. Only a step refuses it; the older commands go on.
Confine :: struct {
	backend:         Backend,
	timeout_seconds: int, // 0: not stated
	valid:           bool,
}

Backend :: enum u8 {Auto, Seatbelt, Bubblewrap, Container}

// Borrowed from the plan.
Step_Want :: struct {
	id, version, integrity: string, // "": not stated
}

Step_Refusal :: enum u8 {
	None,
	Memory,
	Store,
	Missing,
	Ambiguous,
	Disabled,
	Version,
	Changed,
	Untrusted,
	Scopes,
	Sandbox,
	Arguments,
}

step_refusal_code :: proc(r: Step_Refusal) -> string {
	switch r {
	case .None: return ""
	case .Memory: return "out_of_memory"
	case .Store: return "plugin_store"
	case .Missing: return "plugin_missing"
	case .Ambiguous: return "plugin_ambiguous"
	case .Disabled: return "plugin_disabled"
	case .Version: return "plugin_version"
	case .Changed: return "plugin_changed"
	case .Untrusted: return "plugin_untrusted"
	case .Scopes: return "plugin_scopes"
	case .Sandbox: return "plugin_sandbox"
	case .Arguments: return "plugin_arguments"
	}
	return "plugin_store"
}

@(private)
step_name_ok :: proc(name: string) -> bool {
	if len(name) < 1 || len(name) > 63 || name[0] == '-' {return false}
	return slug(name)
}

// "name" or "name/name".
step_id_ok :: proc(id: string) -> bool {
	at := strings.index_byte(id, '/')
	if at < 0 {return step_name_ok(id)}
	return step_name_ok(id[:at]) && step_name_ok(id[at + 1:])
}

@(private)
reserved_namespace :: proc(namespace: string) -> bool {
	switch namespace {
	case "noko", "riela", "vemna", "kaiba", "apple":
		return true
	}
	return false
}

// Whether the id names this action of this plugin. An action without
// workflow_ids never matches. A workflow id matches only outside the reserved
// namespaces; the action name and PLUGIN/ACTION always match.
step_matches :: proc(want: string, plugin: string, action: ^Action) -> bool {
	if len(action.workflow_ids) == 0 {return false}
	if want == action.name {return true}
	at := strings.index_byte(want, '/')
	if at < 0 {return false}
	if want[:at] == plugin && want[at + 1:] == action.name {return true}
	if reserved_namespace(want[:at]) {return false}
	for id in action.workflow_ids {
		if id == want {return true}
	}
	return false
}

// The one order of refusals: drift, disabled, trust, scopes, backend and
// arguments. The trust rule is decide_launch.
step_admit :: proc(action: ^Action, facts: Launch_Facts) -> Step_Refusal {
	present := facts
	present.denied, present.disabled, present.ambiguous = false, false, false
	#partial switch decide_launch(present) {
	case .Manifest_Drift, .Identity_Drift, .Binary_Drift:
		return .Changed
	}
	switch decide_launch(facts) {
	case .None:
	case .Disabled: return .Disabled
	case .Ambiguous: return .Ambiguous
	case .Manifest_Drift, .Identity_Drift, .Binary_Drift: return .Changed
	case .Denied, .Untiered, .Under_Tier: return .Untrusted
	}
	if len(action.host_scopes) > 0 {return .Scopes}
	confine := action.confine
	if !confine.valid || (confine.backend != .Auto && confine.backend != .Seatbelt) {return .Sandbox}
	if len(action.args) > MAX_STEP_ARGS {return .Arguments}
	bytes := 0
	for arg in action.args {
		if len(arg) > MAX_STEP_ARG_BYTES - bytes {return .Arguments}
		bytes += len(arg)
		if strings.index_byte(arg, 0) >= 0 {return .Arguments}
	}
	return .None
}

// The shorter of the node's limit and the action's limit. 0 means not stated.
step_timeout_ms :: proc(stated_ms: u32, seconds: int) -> u64 {
	limit := u64(DEFAULT_STEP_MS)
	if seconds > 0 {limit = u64(min(seconds, MAX_STEP_SECONDS)) * 1000}
	if stated_ms > 0 {limit = min(limit, u64(stated_ms))}
	return limit
}

// Everything that decides what will run.
Step_Facts :: struct {
	store, plugin, action, version, root, executable: string,
	manifest_digest, executable_digest:               string, // lowercase hex
	args:                                             []string,
	timeout_seconds:                                  int,
}

@(private)
step_put_u32 :: proc(ctx: ^sha2.Context_256, v: u32) {
	bytes := [4]u8{u8(v), u8(v >> 8), u8(v >> 16), u8(v >> 24)}
	sha2.update(ctx, bytes[:])
}

@(private)
step_put_text :: proc(ctx: ^sha2.Context_256, s: string) {
	step_put_u32(ctx, u32(len(s)))
	sha2.update(ctx, transmute([]u8)s)
}

// SHA-256 over the tag, each text with its length, the argument count and
// arguments, and the seconds.
step_digest :: proc(f: Step_Facts) -> [32]u8 {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	tag := STEP_DIGEST_TAG
	sha2.update(&ctx, transmute([]u8)tag)
	texts := [8]string {
		f.store, f.plugin, f.action, f.version, f.root, f.executable, f.manifest_digest, f.executable_digest,
	}
	for text in texts {step_put_text(&ctx, text)}
	step_put_u32(&ctx, u32(len(f.args)))
	for arg in f.args {step_put_text(&ctx, arg)}
	step_put_u32(&ctx, u32(f.timeout_seconds))
	out: [32]u8
	sha2.final(&ctx, out[:])
	return out
}
