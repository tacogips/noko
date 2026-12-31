package quotaquery

import q "../agentquota"

// Match the profile catalog grammar, without opening a catalog.
selector :: proc(profile: string, route: q.Route, source: q.Source) -> (Selector, q.Code) {
	if len(profile) == 0 || len(profile) > 32 || profile[0] < 'a' || profile[0] > 'z' {
		return {}, .Invalid
	}
	for ch in transmute([]u8)profile {
		if !(ch >= 'a' && ch <= 'z') && !(ch >= '0' && ch <= '9') && ch != '_' && ch != '-' {
			return {}, .Invalid
		}
	}
	if !q.supported({route = route, source = source}) { return {}, .Unsupported }
	s := Selector{route = route, source = source, profile_len = u8(len(profile))}
	copy(s.profile[:], profile)
	return s, .Ok
}

// Borrows the selector's inline bytes until that value is replaced or freed.
profile_name :: proc(s: ^Selector) -> string {
	if s == nil || s.profile_len == 0 || s.profile_len > len(s.profile) { return "" }
	return string(s.profile[:s.profile_len])
}

vendor_route :: proc(vendor: string) -> q.Route {
	switch vendor {
	case "claude-code": return .Claude
	case "codex": return .Codex
	case "gemini": return .Gemini
	case "antigravity": return .Antigravity
	case "muse-acp": return .Muse
	case "kiro-acp": return .Kiro
	}
	return .Invalid
}

vendor_name :: proc(route: q.Route) -> string {
	#partial switch route {
	case .Claude: return "claude-code"
	case .Codex: return "codex"
	case .Gemini: return "gemini"
	case .Antigravity: return "antigravity"
	case .Muse: return "muse-acp"
	case .Kiro: return "kiro-acp"
	}
	return ""
}

source_of :: proc(source: string) -> q.Source {
	switch source {
	case "oauth": return .OAuth
	case "wham": return .Wham
	case "session": return .Session
	case "status": return .Status
	case "allowance": return .Allowance
	case "text": return .Text
	}
	return .Invalid
}
