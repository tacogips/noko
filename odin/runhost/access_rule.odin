package runhost

// The record generation of the access level (docs/migration/noko-full-access.md
// section 6). The marker is the version string inside the policy digest preimage.
// The zero value is the old generation, so a path that forgets to set a rule
// runs locked and never widens.

import fr "../flowrun"
import "../agentaccess"

Access_Rule :: enum u8 {
	Locked_V1, // records sealed before agentSandbox existed: every agent Deny_All
	Node_Access_V2, // each node's stated or default level
}

// Creating an old record needs the driver build: a test-only way to make one.
RUNHOST_LEGACY_ACCESS :: #config(RUNHOST_LEGACY_ACCESS, false)
#assert(!RUNHOST_LEGACY_ACCESS || RUNHOST_DRIVER)

when RUNHOST_LEGACY_ACCESS {
	ACCESS_CREATE_RULE :: Access_Rule.Locked_V1
} else {
	ACCESS_CREATE_RULE :: Access_Rule.Node_Access_V2
}

// Lock a reopened legacy plan. A current record keeps the compiled levels.
apply_access_rule :: proc(plan: ^fr.Plan, rule: Access_Rule) {
	if rule != .Node_Access_V2 && plan != nil {
		fr.plan_lock_access(plan)
	}
}

// The level of one dispatch. Fails closed independently of apply_access_rule.
effect_access :: proc(rule: Access_Rule, plan: ^fr.Plan, step: u32) -> agentaccess.Level {
	if rule != .Node_Access_V2 {
		return .Locked
	}
	return fr.plan_step_access(plan, step)
}

// The longest rendering of "agentAccess" for a plan.
ACCESS_JSON_MAX :: 32 + fr.MAX_NODES * (ACCESS_ID_BYTES + 96)
ACCESS_ID_BYTES :: 128
// The view output buffer is 1 << 17 and also holds the receipts.
#assert(ACCESS_JSON_MAX <= 1 << 15)

// `[{"node":…,"agentSandbox":…,"source":…}]` for the agent nodes of the applied
// plan; a typed HTTP run has no sandbox field, printed as null. Zero length when
// the plan has no agent node. Node IDs are validated ASCII and need no escaping.
render_agent_access :: proc(dst: []u8, plan: ^fr.Plan, http: bool) -> int {
	if plan == nil || plan.agents == 0 {
		return 0
	}
	n := 0
	put :: proc(dst: []u8, n: ^int, s: string) -> bool {
		if len(s) > len(dst) - n^ {return false}
		n^ += copy(dst[n^:], s)
		return true
	}
	ok := put(dst, &n, "[")
	first := true
	for i in 0 ..< plan.n_nodes {
		node := &plan.nodes[i]
		if node.kind != .Agent {
			continue
		}
		if !first {ok = ok && put(dst, &n, ",")}
		first = false
		ok = ok && put(dst, &n, `{"node":"`) && put(dst, &n, fr.plan_text(plan, node.id)) &&
		     put(dst, &n, `","agentSandbox":`)
		if http {
			ok = ok && put(dst, &n, "null")
		} else {
			ok = ok && put(dst, &n, `"`) && put(dst, &n, agentaccess.name(node.access.level)) && put(dst, &n, `"`)
		}
		ok = ok && put(dst, &n, `,"source":"`) && put(dst, &n, agentaccess.source_name(node.access.source)) && put(dst, &n, `"}`)
	}
	ok = ok && put(dst, &n, "]")
	if !ok || first {
		return 0
	}
	return n
}

// Refusal storage for a report: the node ID is copied because the report
// outlives the session.
Access_Detail :: struct {
	set:      bool,
	node:     [ACCESS_ID_BYTES]u8,
	node_len: int,
	route:    string, // static literal
	level:    agentaccess.Level,
}

@(private)
report_access :: proc(out: ^Report, r: fr.Access_Refusal) {
	report_error(out, "access_unsupported")
	out.access = {set = true, route = r.route, level = r.level}
	out.access.node_len = copy(out.access.node[:], r.node)
}

// The first route and node that cannot express a level. Profiles are all sealed
// routes, because a model switch can later move a step to any of them.
@(private)
session_access_refusal :: proc(s: ^Session, plan: ^fr.Plan) -> fr.Access_Refusal {
	if s.profile_on {
		for i in 0 ..< int(s.pmanifest.catalog.count) {
			if r := fr.grant_access_check(plan, &s.pfr[i]); r.refused {
				return r
			}
		}
		return {}
	}
	if !s.has_grant {
		return {}
	}
	if r := fr.grant_access_check(plan, &s.grant); r.refused {
		return r
	}
	return {}
}

// Report and refuse an inexpressible level. True means refused.
@(private)
refuse_access :: proc(s: ^Session, out: ^Report, plan: ^fr.Plan) -> bool {
	if plan == nil {
		return false
	}
	r := session_access_refusal(s, plan)
	if !r.refused {
		r = command_access_check(plan)
	}
	if r.refused {
		report_access(out, r)
	}
	return r.refused
}
