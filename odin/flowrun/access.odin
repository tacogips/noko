package flowrun

// Whether the granted routes can express the access levels of a plan. Pure: it
// runs before any child, directory, store entry or provider process exists. The
// adapter checks the same table again at admission.

import "../adapter"
import "../agentaccess"
import agent "../../vendor/miko/agent"

// `node` borrows the plan. A caller that outlives the plan copies it.
Access_Refusal :: struct {
	refused: bool,
	node:    string,
	route:   string,
	level:   agentaccess.Level,
}

// The only conversion from a workflow level to Miko's.
miko_access :: proc "contextless" (level: agentaccess.Level) -> agent.Access_Level {
	switch level {
	case .Locked:             return .Locked
	case .Read_Only:          return .ReadOnly
	case .Workspace_Write:    return .WorkspaceWrite
	case .Danger_Full_Access: return .DangerFullAccess
	}
	return .Locked
}

@(private = "file")
access_route :: proc "contextless" (route: Grant_Route) -> adapter.Route {
	#partial switch route {
	case .Claude_Code: return .Claude_Code
	case .Codex:       return .Codex
	case .Antigravity: return .Antigravity
	}
	r, _ := grant_adapter_route(route)
	return r
}

// The operator-visible name of a granted route.
route_name :: proc "contextless" (route: Grant_Route) -> string {
	#partial switch route {
	case .Claude_Code: return "claude-code"
	case .Codex:       return "codex"
	case .Antigravity: return "antigravity"
	}
	return adapter.protocol_profile_name(access_route(route))
}

route_expresses :: proc "contextless" (route: Grant_Route, level: agentaccess.Level) -> bool {
	return adapter.access_supported(access_route(route), miko_access(level))
}

// Every agent node against the one grant. The first refused node wins.
grant_access_check :: proc(plan: ^Plan, g: ^Grant) -> Access_Refusal {
	for i in 0 ..< plan.n_nodes {
		n := &plan.nodes[i]
		if n.kind == .Agent && !route_expresses(g.route, n.access.level) {
			return {true, plan_text(plan, n.id), route_name(g.route), n.access.level}
		}
	}
	return {}
}

// HTTP turns have no tools: an omitted or legacy level passes no sandbox field,
// while any stated value, including danger-full-access, is an error.
turns_access_check :: proc(plan: ^Plan) -> Access_Refusal {
	for i in 0 ..< plan.n_nodes {
		n := &plan.nodes[i]
		if n.kind == .Agent && n.access.source == .Stated {
			return {true, plan_text(plan, n.id), "http", n.access.level}
		}
	}
	return {}
}

// The text after "VERB: ". Empty when there is no refusal or it does not fit.
access_refusal_text :: proc(buf: []u8, r: Access_Refusal) -> string {
	if !r.refused {
		return ""
	}
	n := 0
	for part in ([]string{"access_unsupported node=", r.node, " route=", r.route, " agentSandbox=", agentaccess.name(r.level)}) {
		if len(part) > len(buf) - n {
			return ""
		}
		n += copy(buf[n:], part)
	}
	return string(buf[:n])
}
