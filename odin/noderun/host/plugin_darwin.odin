#+build darwin
package host

import nr ".."
import runhost "../../runhost"

@(private)
Plugin_Run :: struct {
	target: runhost.Standalone_Plugin_Target,
	timeout: u32,
}

@(private)
run_plugin :: proc(r: ^Run, req: ^nr.Request, inputs: ^nr.Inputs) -> int {
	if failure := nr.plugin_selection(req, inputs); failure != .None {
		return fail(r, failure, "")
	}
	plugin: Plugin_Run
	defer runhost.standalone_plugin_destroy(&plugin.target)
	switch runhost.standalone_plugin_resolve(req.values[.Plugins], req.id, &plugin.target, r.a) {
	case .None:
	case .Memory: return fail(r, .Out_Of_Memory, "")
	case .Store: return fail(r, .Storage, "")
	case .Missing, .Ambiguous, .Disabled, .Version, .Changed, .Untrusted, .Scopes, .Sandbox, .Arguments:
		return fail(r, .Unsupported, "")
	}
	selection := runhost.standalone_plugin_selection(&plugin.target)
	if failure := nr.plugin_policy(req, selection.executable, selection.seatbelt_compatible); failure != .None {
		return fail(r, failure, "")
	}
	timeout, valid := nr.plugin_timeout(inputs, selection.base_timeout_ms)
	if !valid {return fail(r, .Unsupported, "")}
	plugin.timeout = timeout
	prepared, failure := nr.prepare_plugin(req, inputs, selection.version, selection.integrity, timeout, r.a)
	if failure != .None {return fail(r, failure, "")}
	defer nr.prepared_destroy(&prepared)
	return execute_prepared(r, req, &prepared, &plugin)
}
