package flowrun

// Pure checks of the typed HTTP turn requests of run_with_turns
// (docs/migration/noko-workflow-http-grants.md, Gate A). A request is reviewed
// host data for one agent node. It never comes from authored provider
// configuration. It holds no prompt, no attempt identity and no credential,
// because the actual effect prompt and the ticket identity exist only at
// dispatch and are filled in there. Nothing here performs an effect.

import policy "../agentpolicy"
import "../turnprofile"

// Bound of distinct agent nodes a typed run accepts.
MAX_TURN_NODES :: 16

// One reviewed request for one agent node. `request` and `authority.request`
// name the same template, with a zero attempt and an empty prompt. The
// independent consent, launcher and workspace are carried as the host built
// them. Every string is borrowed and must stay immutable until the run returns.
Turn_Request :: struct {
	node_id:   string,
	request:   policy.Request,
	authority: policy.Policy,
	launcher:  policy.Launcher,
	workspace: policy.Workspace,
	limits:    policy.Limits,
}

// The attempt used only to probe a template through the production resolver.
@(private)
PROBE_ATTEMPT :: policy.Attempt{run = 1, generation = 1, owner = 1, execution = 1, step = 1, node = 1}

// True when the template is a complete, consistent HTTP Turn request. The
// production resolver decides every admission rule, so no rule is repeated
// here. It runs on a probe prompt, and the real prompt is checked again at
// dispatch. Strings are bounded before they are compared.
turn_request_ok :: proc(r: Turn_Request) -> bool {
	q := r.request
	if !node_ok(r.node_id) {
		return false
	}
	if len(q.vendor) > turnprofile.MAX_ENDPOINT_BYTES || len(q.model) > turnprofile.MAX_MODEL_BYTES || len(q.endpoint) > turnprofile.MAX_ENDPOINT_BYTES {
		return false
	}
	profile := turnprofile.profile_of(q.vendor)
	if profile == .None || q.endpoint != turnprofile.base_of(profile) {
		return false
	}
	if q.attempt != (policy.Attempt{}) || len(q.prompt) != 0 {
		return false
	}
	p := r.authority.request
	if len(p.vendor) != len(q.vendor) || len(p.model) != len(q.model) || len(p.endpoint) != len(q.endpoint) || len(p.prompt) != 0 || p != q {
		return false
	}
	probe := q
	probe.attempt = PROBE_ATTEMPT
	probe.prompt = "x"
	authority := r.authority
	authority.request = probe
	_, why := policy.resolve(probe, authority, r.launcher, r.workspace, r.limits)
	return why == .None
}
