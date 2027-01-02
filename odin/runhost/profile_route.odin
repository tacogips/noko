package runhost

// Typed mapping from a launch-profile ID to the adapter protocol route and the
// explicit-model rule of the five protocol profiles. Pure. The wire drivers
// stay in adapter and Miko: this file never names a command, a flag or a
// frame. A profile with no verified adapter mapping fails closed.

import "../adapter"
import fr "../flowrun"
import ms "../modelswitch"

// The adapter route of a protocol profile. The operator-visible name must
// agree with adapter.protocol_profile_name and the route must have a driver.
profile_adapter_route :: proc(id: ms.Profile_ID) -> (adapter.Route, bool) {
	spec, ok := ms.profile_spec(id)
	if !ok || !spec.explicit_model {
		return .Unspecified, false
	}
	route: adapter.Route
	#partial switch spec.adapter {
	case .Pi_Rpc: route = .Pi_Rpc
	case .Cursor_Acp: route = .Cursor_Acp
	case .Kiro_Acp: route = .Kiro_Acp
	case .OpenCode_Acp: route = .OpenCode_Acp
	case .Muse_Acp: route = .Muse_Acp
	case: return .Unspecified, false
	}
	_, _, mapped := adapter.protocol_vendor(route)
	if !mapped || adapter.protocol_profile_name(route) != spec.id {
		return .Unspecified, false
	}
	return route, true
}

// The flowrun grant route of a profile. Zero is never produced for a protocol
// profile; legacy profiles keep their existing mapping.
profile_grant_route :: proc(id: ms.Profile_ID) -> (fr.Grant_Route, bool) {
	spec, ok := ms.profile_spec(id)
	if !ok {
		return .Claude_Code, false
	}
	#partial switch spec.adapter {
	case .Claude_Code: return .Claude_Code, true
	case .Codex: return .Codex, true
	case .Antigravity: return .Antigravity, true
	case .Pi_Rpc: return .Pi_Rpc, true
	case .Cursor_Acp: return .Cursor_Acp, true
	case .Kiro_Acp: return .Kiro_Acp, true
	case .OpenCode_Acp: return .OpenCode_Acp, true
	case .Muse_Acp: return .Muse_Acp, true
	}
	return .Claude_Code, false
}

// The concrete model of one profile, always supplied: by the grant of a new
// run or by the sealed bytes of an existing one. Nothing here invents a
// default. Claude and Codex take what their drivers take, Antigravity any
// visible text and a protocol profile its route rule.
profile_model_resolve :: proc(id: ms.Profile_ID, supplied: string) -> (model: string, ok: bool) {
	spec, sok := ms.profile_spec(id)
	if !sok || len(supplied) == 0 || len(supplied) > fr.MAX_MODEL_BYTES {
		return "", false
	}
	if !spec.explicit_model {
		valid := adapter.antigravity_model_valid(supplied) if id == .Agy else adapter.model_valid(supplied)
		return supplied, valid
	}
	route, rok := profile_adapter_route(id)
	if !rok || !adapter.protocol_model_valid(route, supplied) {
		return "", false
	}
	return supplied, true
}
