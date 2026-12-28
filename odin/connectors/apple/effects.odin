// Typed boundary for operations hosted by the signed Apple helper.
package connector_apple

import "core:mem"
import "core:strings"
import "core:unicode"
import "core:unicode/utf8"
import registry "../registry"

Effect_Request :: struct {
	op: Operation,
	selector, leaf: string,
}

// A successful adapter returns the operation's typed result encoded as JSON.
// The result is owned by allocator. Request strings borrow from the arguments
// for the duration of the call.
Effect_Adapter :: #type proc(ctx: rawptr, request: Effect_Request, allocator: mem.Allocator) -> ([]u8, Failure)

@(private)
effect_scopes := #partial [Operation]string {
	.Notes_Attachments = "notes_attachments",
	.Attachments_Export = "file_export",
	.Notifications_List = "notifications_read",
	.Notifications_Settings = "notifications_read",
	.Notifications_Dismiss = "notifications_dismiss",
	.Phone_Call = "continuity_call",
	.Phone_End = "continuity_end",
	.Phone_Audio = "phone_audio",
}

@(private)
is_effect_operation :: proc(op: Operation) -> bool {
	return op >= .Notes_Attachments && op <= .Phone_Audio
}

@(private)
valid_tel :: proc(uri: string) -> bool {
	if !strings.has_prefix(uri, "tel:") {return false}
	number := uri[4:]
	if strings.has_prefix(number, "+") {number = number[1:]}
	_, valid := decimal(number, 15)
	return valid
}

@(private)
safe_leaf :: proc(leaf: string) -> bool {
	if len(leaf) == 0 || len(leaf) > 255 || leaf == "." || leaf == ".." || strings.has_prefix(leaf, ".noko-export-") || !utf8.valid_string(leaf) {return false}
	for character in leaf {
		if unicode.is_control(character) || character == '/' || character == '\\' || character == ':' {return false}
	}
	return true
}

@(private)
dispatch_effect :: proc(sys: ^System, r: ^Request, allocator: mem.Allocator) -> ([]u8, Failure) {
	req := Effect_Request{op = r.op}
	#partial switch r.op {
	case .Notes_Attachments, .Notifications_Dismiss, .Phone_End: req.selector = r.id.?
	case .Notifications_List, .Notifications_Settings:
	case .Attachments_Export: req.selector, req.leaf = r.handle, r.to.?
	case .Phone_Call: req.selector = r.uri
	case .Phone_Audio: req.selector = r.device
	case: return nil, not_sent(failure(.Native))
	}
	family, found := registry.find("apple")
	if !found {return nil, not_sent(failure(.Platform))}
	row := COMMANDS[r.op]
	for operation in family.operations {
		if operation.id != row.id {continue}
		if operation.effect != row.effect || operation.scope != effect_scopes[r.op] {break}
		if sys.effects == nil {return nil, not_sent(failure(.Platform))}
		return sys.effects(sys.ctx, req, allocator)
	}
	return nil, not_sent(failure(.Platform))
}
