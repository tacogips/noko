#+build darwin
package imagenative

import di ".."
import dd "../../desktopdelivery"

@(private)
ENGINE_SIGNED_LAYOUT :: [11]di.Inventory_Member{
	{path = "", kind = .Directory, mode = 0o755},
	{path = "Contents", kind = .Directory, mode = 0o755},
	{path = "Contents/Info.plist", kind = .Plist, mode = 0o644},
	{path = "Contents/MacOS", kind = .Directory, mode = 0o755},
	{path = "Contents/MacOS/noko", kind = .Executable, role = .CLI, mode = 0o755},
	{path = "Contents/MacOS/noko-app", kind = .Executable, role = .App, mode = 0o755},
	{path = "Contents/MacOS/noko-storage", kind = .Executable, role = .Storage, mode = 0o755},
	{path = "Contents/Resources", kind = .Directory, mode = 0o755},
	{path = "Contents/Resources/NokoAppIcon.icns", kind = .Icon, mode = 0o644},
	{path = "Contents/_CodeSignature", kind = .Directory, mode = 0o755},
	{path = di.APP_SEAL_PATH, kind = .Seal, mode = 0o644},
}

@(private)
engine_stage_valid :: proc(stage: ^dd.Bundle) -> bool {
	layout := ENGINE_SIGNED_LAYOUT
	for member, i in stage.members {
		expected := layout[i+1]
		if member.name != expected.path || member.mode != expected.mode || member.role != expected.role {
			return false
		}
		limit: u64
		#partial switch member.kind {
		case .Directory:
			if expected.kind != .Directory || member.length != 0 || member.digest != {} do return false
			continue
		case .Executable:
			if expected.kind != .Executable do return false
			limit = dd.MAX_IMAGE_BYTES
		case .Plist:
			if expected.kind != .Plist do return false
			limit = dd.MAX_RECORD_BYTES
		case .Icon:
			if expected.kind != .Icon do return false
			limit = dd.MAX_ICON_BYTES
		case:
			return false
		}
		if member.length == 0 || member.length > limit || member.digest == {} do return false
	}
	return true
}

// The pre-ticket tree has its own exact shape. The final app uses the shared
// desktopimage inventory validator and cannot proceed without a real ticket.
@(private)
engine_signed_walk :: proc(stage: ^dd.Bundle, walk: Engine_Walk) -> (di.Final_Inventory, dd.Digest, Engine_Outcome) {
	if !walk.only_noko_app || len(walk.members) != len(ENGINE_SIGNED_LAYOUT) ||
	   len(walk.attributes) != 0 || walk.signed_subject == {} {
		return {}, {}, engine_refuse(.Membership)
	}
	out := di.Final_Inventory{count = len(ENGINE_SIGNED_LAYOUT)}
	for expected, i in ENGINE_SIGNED_LAYOUT {
		for m in walk.members {
			if m.path != expected.path do continue
			if out.members[i].kind != .Invalid || m.kind != expected.kind || m.role != expected.role ||
			   m.mode != expected.mode {
				return {}, {}, engine_refuse(.Membership)
			}
			switch m.kind {
			case .Directory:
				if m.length != 0 || m.digest != {} do return {}, {}, engine_refuse(.Identity)
			case .Executable:
				if m.length == 0 || m.length > dd.MAX_IMAGE_BYTES || m.digest == {} do return {}, {}, engine_refuse(.Image)
			case .Plist, .Icon:
				// The signed layout begins with root followed by the eight stage members.
				part := stage.members[i-1]
				if part.name != m.path || part.length != m.length || part.digest != m.digest {
					return {}, {}, engine_refuse(.Stale)
				}
			case .Seal:
				if m.length == 0 || m.length > dd.MAX_RECORD_BYTES || m.digest == {} do return {}, {}, engine_refuse(.Identity)
			case .Invalid, .Ticket: return {}, {}, engine_refuse(.Membership)
			}
			out.members[i] = m
			out.members[i].path = expected.path
		}
		if out.members[i].kind == .Invalid do return {}, {}, engine_refuse(.Membership)
	}
	return out, walk.signed_subject, engine_ok()
}
