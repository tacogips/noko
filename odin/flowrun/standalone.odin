package flowrun

// Standalone provider selection for `noko workflow run FILE` (design in
// docs/migration/noko-standalone-profiles.md). Pure. One operator offer names
// one route, one exact node and one model. The decision returns that route
// only when exactly one offer exists, it is complete and every static fact and
// every agent node agrees. Nothing here reads a file, a path or the
// environment, and no file content can create an offer.

import "core:unicode/utf8"
import "../adapter"
import pm "../profilemodels"

STANDALONE_CODEX_MODEL :: pm.CODEX_PROFILE_MODEL // reviewed durable tuple, medium effort
STANDALONE_AGY_MODEL   :: pm.AGY_PROFILE_MODEL // reviewed durable tuple, no effort
MAX_NODE_ID_BYTES      :: 128

// What the operator typed for one route. `complete` is true when every
// required option was present and no option foreign to the route was.
Offer :: struct {
	route:       Grant_Route,
	complete:    bool,
	launcher:    string, // --grant-launcher, protocol routes only
	model:       string,
	grant_model: string, // --grant-model, protocol routes only
	node_id:     string,
}

grant_protocol_route :: proc "contextless" (r: Grant_Route) -> bool {
	#partial switch r {
	case .Pi_Rpc, .Cursor_Acp, .Kiro_Acp, .OpenCode_Acp, .Muse_Acp:
		return true
	}
	return false
}

grant_adapter_route :: proc "contextless" (r: Grant_Route) -> (adapter.Route, bool) {
	#partial switch r {
	case .Pi_Rpc:       return .Pi_Rpc, true
	case .Cursor_Acp:   return .Cursor_Acp, true
	case .Kiro_Acp:     return .Kiro_Acp, true
	case .OpenCode_Acp: return .OpenCode_Acp, true
	case .Muse_Acp:     return .Muse_Acp, true
	}
	return .Unspecified, false
}

// Inverse of grant_adapter_route on exact profile names.
parse_grant_profile :: proc "contextless" (id: string) -> (Grant_Route, bool) {
	r, ok := adapter.parse_protocol_profile(id)
	if !ok {
		return .Claude_Code, false
	}
	#partial switch r {
	case .Pi_Rpc:       return .Pi_Rpc, true
	case .Cursor_Acp:   return .Cursor_Acp, true
	case .Kiro_Acp:     return .Kiro_Acp, true
	case .OpenCode_Acp: return .OpenCode_Acp, true
	case .Muse_Acp:     return .Muse_Acp, true
	}
	return .Claude_Code, false
}

// Nonempty, bounded, no NUL, no leading dash, valid UTF-8 text without
// control bytes. Compared byte for byte against plan node IDs.
node_ok :: proc(s: string) -> bool {
	if len(s) < 1 || len(s) > MAX_NODE_ID_BYTES || s[0] == '-' {
		return false
	}
	for i in 0 ..< len(s) {
		if s[i] < 0x20 || s[i] == 0x7f {
			return false
		}
	}
	return utf8.valid_string(s)
}

// The static, plan-independent part of eligibility.
offer_static_ok :: proc(o: Offer) -> bool {
	if !o.complete || !node_ok(o.node_id) {
		return false
	}
	#partial switch o.route {
	case .Codex:
		return o.model == STANDALONE_CODEX_MODEL
	case .Antigravity:
		return o.model == STANDALONE_AGY_MODEL
	case .Pi_Rpc, .Cursor_Acp, .Kiro_Acp, .OpenCode_Acp, .Muse_Acp:
		ar, _ := grant_adapter_route(o.route)
		return adapter.protocol_profile_name(ar) == o.launcher &&
		       o.model == o.grant_model && adapter.protocol_model_valid(ar, o.model)
	}
	return false
}

// Selection over the finite offer list and the node ID of every agent step in
// the effective plan, including untaken branches. A route comes back iff one
// offer exists, it is statically eligible, the plan has at least one agent step
// and every agent step uses the offer's node.
standalone_select :: proc(offers: []Offer, agent_nodes: []string) -> (Grant_Route, bool) {
	if len(offers) != 1 || !offer_static_ok(offers[0]) || len(agent_nodes) == 0 {
		return .Claude_Code, false
	}
	for id in agent_nodes {
		if id != offers[0].node_id {
			return .Claude_Code, false
		}
	}
	return offers[0].route, true
}

// Admission of a parsed standalone grant against the effective plan.
standalone_admit :: proc(g: ^Grant, agent_nodes: []string) -> bool {
	if g == nil || !g.standalone.active || !grant_valid(g) {
		return false
	}
	ar, is_protocol := grant_adapter_route(g.route)
	offer := Offer {
		route       = g.route,
		complete    = true,
		node_id     = g.standalone.node_id,
		model       = g.standalone.model if is_protocol else g.model,
		grant_model = g.standalone.model,
	}
	if is_protocol {
		offer.launcher = adapter.protocol_profile_name(ar)
	}
	offers := [1]Offer{offer}
	r, ok := standalone_select(offers[:], agent_nodes)
	return ok && r == g.route
}

// The effect that may start a worker under this grant. Legacy grants accept
// every agent effect. A standalone grant accepts exactly its bound node.
standalone_effect_ok :: proc(g: ^Grant, eff: Effect) -> bool {
	if g == nil {
		return false
	}
	if !g.standalone.active {
		return true
	}
	return eff.kind == .Agent && eff.node_id == g.standalone.node_id
}

@(private)
standalone_fields_valid :: proc(g: ^Grant) -> bool {
	st := g.standalone
	if !st.active {
		// A durable profile protocol grant carries its model in Grant.model and
		// no standalone binding; the route requirements are checked in grant_valid.
		return len(st.node_id) == 0 && len(st.model) == 0
	}
	if g.route == .Claude_Code || !g.child_per_dispatch || !node_ok(st.node_id) {
		return false
	}
	if ar, is_protocol := grant_adapter_route(g.route); is_protocol {
		return len(g.model) == 0 && !g.effort_medium && adapter.protocol_model_valid(ar, st.model)
	}
	return len(st.model) == 0
}
