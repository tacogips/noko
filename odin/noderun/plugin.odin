package noderun

import fpl "../flowplan"
import ds "../datastep"
import "core:mem"
import "core:strings"

// The launch pair is explicit consent to resolve one qualified action.
// Store access and the full ID grammar are checked by the host.
plugin_selection :: proc(req: ^Request, in_: ^Inputs) -> Failure {
	_, native_data := ds.op_of(req.id)
	if .Plugins not_in req.present || .Authorize_Launch not_in req.present || native_data ||
	   strings.index_byte(req.id, '/') <= 0 ||
	   .Mock_Scenario in req.present ||
	   !object_empty(in_, .Config) || !object_empty(in_, .Env) {
		return .Unsupported
	}
	return .None
}

// Registry trust authorizes running a binary and supplies no risk tier.
plugin_policy :: proc(req: ^Request, executable: string, seatbelt_compatible: bool) -> Failure {
	if req.allow_n < 0 || req.allow_n > len(req.allow) || req.deny_n < 0 || req.deny_n > len(req.deny) {
		return .Unsupported
	}
	for bin in req.deny[:req.deny_n] {
		if bin == executable {return .Plugin_Denied}
	}
	allowed := req.allow_n == 0
	for bin in req.allow[:req.allow_n] {
		if bin == executable {allowed = true}
	}
	if !allowed {return .Plugin_Denied}
	if .Max_Tier in req.present && req.values[.Max_Tier] != "admin" {
		return .Plugin_Tier
	}
	if !seatbelt_compatible || req.values[.Sandbox] == "bubblewrap" {
		return .Unsupported
	}
	return .None
}

// The base was measured on the admitted action, in milliseconds.
plugin_timeout :: proc(in_: ^Inputs, base: u64) -> (u32, bool) {
	if base == 0 || base > fpl.MAX_PLUGIN_TIMEOUT_MS {return 0, false}
	limit := base
	if in_.has_timeout {limit = min(base, in_.timeout_ms)}
	if limit == 0 {return 0, false}
	return u32(limit), true
}

prepare_plugin :: proc(
	req: ^Request, in_: ^Inputs, version, integrity: string, timeout: u32, a: mem.Allocator,
) -> (Prepared, Failure) {
	if failure := plugin_selection(req, in_); failure != .None {return {}, failure}
	if timeout == 0 || timeout > fpl.MAX_PLUGIN_TIMEOUT_MS {return {}, .Unsupported}
	vars: [MAX_LITERAL_BYTES]u8
	defer mem.zero_explicit(raw_data(vars[:]), len(vars))
	v := Out{buf = vars[:], ok = true}
	if .Variables in in_.present {
		put_value(&v, &in_.docs[.Variables], 0)
	} else {
		put_text(&v, "{}")
	}
	if !v.ok {return {}, .Unsupported}

	buf, err := make([]u8, 6 * MAX_LITERAL_BYTES + 4096, a)
	if err != nil {return {}, .Out_Of_Memory}
	defer {
		mem.zero_explicit(raw_data(buf), len(buf))
		delete(buf, a)
	}
	o := Out{buf = buf, ok = true}
	put_text(&o, `{"format":"noko-plan-2","id":"noko-node-plugin","entryStepId":"input","nodes":[{"id":"input","kind":"literal","text":`)
	put_string(&o, string(vars[:v.n]))
	put_text(&o, `},{"id":"node","kind":"plugin","plugin":{"id":`)
	put_string(&o, req.id)
	put_text(&o, `,"version":`)
	put_string(&o, version)
	put_text(&o, `,"integrityDigest":`)
	put_string(&o, integrity)
	put_text(&o, `,"timeoutMs":`)
	put_u64(&o, u64(timeout))
	put_text(&o, `,"inputAs":"json","repeatable":false}}],"steps":[{"id":"input","nodeId":"input"},{"id":"node","nodeId":"node"}],`)
	put_text(&o, `"transitions":[{"fromStepId":"input","target":{"kind":"local","toStepId":"node"}}]}`)
	if !o.ok {return {}, .Unsupported}
	source, serr := make([]u8, o.n, a)
	if serr != nil {return {}, .Out_Of_Memory}
	copy(source, buf[:o.n])
	return {kind = .Plugin, source = source, steps = 2, a = a}, .None
}
