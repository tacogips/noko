package imagenative

import "core:strings"
import image ".."
import dd "../../desktopdelivery"

@(private)
held_metadata_binding :: proc(scope: Held_Metadata_Scope) -> (Held_Metadata_Binding, dd.Error) {
	if scope.run == {} || scope.request == {} || scope.attempt == {} ||
	   !held_metadata_id_valid(scope.root) || !held_metadata_id_valid(scope.parent) ||
	   scope.root.device != scope.parent.device ||
	   (scope.kind != .File && scope.kind != .Directory) ||
	   len(scope.slot) > image.MAX_INVENTORY_PATH || strings.index_byte(scope.slot, 0) >= 0 {
		return {}, .Pin
	}
	if scope.slot == "" {
		if scope.kind != .Directory do return {}, .Pin
	} else {
		remaining := scope.slot
		for {
			slash := strings.index_byte(remaining, '/')
			part := remaining if slash < 0 else remaining[:slash]
			if part == "" || part == "." || part == ".." do return {}, .Pin
			if slash < 0 do break
			remaining = remaining[slash + 1:]
		}
	}
	binding := Held_Metadata_Binding{
		run = scope.run, attempt = scope.attempt, request = scope.request,
		root = scope.root, parent = scope.parent, kind = scope.kind,
	}
	copy(binding.slot[:], scope.slot)
	return binding, .None
}

@(private)
held_metadata_ticket_slot :: proc(scope: Held_Metadata_Scope, selected: Held_Metadata_Ticket) -> (Held_Metadata_Ticket_Slot, dd.Error) {
	switch selected.mode {
	case .Invalid: return {}, .Pin
	case .No_Ticket:
		if selected.host != "" || selected.name != "" do return {}, .Pin
		return {mode = .No_Ticket}, .None
	case .Forbidden, .Required:
	}
	name := selected.name
	if selected.host != scope.slot || len(name) == 0 || len(name) > image.MAX_TICKET_ATTRIBUTE_NAME ||
	   name[0] == '.' || name[0] == '-' || name[0] == '_' || name[len(name) - 1] == '.' {
		return {}, .Pin
	}
	for c in transmute([]u8)name {
		if !(c >= '0' && c <= '9') && !(c >= 'a' && c <= 'z') && !(c >= 'A' && c <= 'Z') &&
		   c != '.' && c != '-' && c != '_' {
			return {}, .Pin
		}
	}
	// Reserved OS metadata cannot become an allowed ticket, including aliases
	// of the reserved spellings. A toolchain still has to approve the token.
	reserved := [?]string{
		"com.apple.provenance", "com.apple.quarantine", "com.apple.FinderInfo",
		"com.apple.ResourceFork", "com.apple.decmpfs", "com.apple.Macl",
		"com.apple.rootless", "com.apple.system.Security", "com.apple.TextEncoding",
		"com.apple.fscompression", "com.apple.diskimages.fsck",
	}
	for item in reserved {
		if strings.equal_fold(name, item) do return {}, .Pin
	}
	for prefix in ([?]string{"com.apple.metadata.", "com.apple.cs.", "com.apple.fscompression."}) {
		if len(name) >= len(prefix) && strings.equal_fold(name[:len(prefix)], prefix) do return {}, .Pin
	}
	slot := Held_Metadata_Ticket_Slot{mode = selected.mode}
	copy(slot.name[:], name)
	return slot, .None
}
