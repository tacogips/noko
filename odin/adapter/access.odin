package adapter

// The access level of one step. The route table mirrors Miko's
// (vendor/miko/docs/migration/miko-full-access.md) as a pure check, so a route
// that cannot express a level is refused before any process exists. Miko checks
// again at open.

import agent "../../vendor/miko/agent"

// Locked is expressible on every known route.
access_supported :: proc "contextless" (route: Route, level: agent.Access_Level) -> bool {
	if u8(level) > u8(agent.Access_Level.DangerFullAccess) || route == .Unspecified || u8(route) > u8(max(Route)) {
		return false
	}
	if level == .Locked {
		return true
	}
	switch route {
	case .Claude_Code, .Codex:
		return true
	case .Cursor, .Pi_Rpc:
		return level != .WorkspaceWrite
	case .Antigravity, .Cursor_Acp, .Kiro_Acp, .OpenCode_Acp, .Muse_Acp:
		return level == .DangerFullAccess
	case .Cursor_Api, .OpenAi, .Anthropic, .Gemini, .OpenRouter, .Unspecified:
		return false
	}
	return false
}

// Raises a Fresh authorization to an exact tool level. False, and the value is
// unchanged, for Locked, an unknown level, a route that cannot express it or a
// value that is not Fresh.
authorize_access :: proc(auth: ^Authorization, level: agent.Access_Level) -> bool {
	if auth.state != .Fresh || level == .Locked || !access_supported(auth.route, level) {
		return false
	}
	auth.permission = .Node_Access
	auth.access = level
	return true
}
