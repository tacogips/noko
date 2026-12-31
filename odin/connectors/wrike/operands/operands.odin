package wrike_operands

import "core:mem"
import "core:strconv"
import "core:strings"
import "../admin"
import "../reader"
import "../spec"
import "../writer"

Effect :: union {writer.Change, admin.Group_Removal}

direct_request :: proc(s: ^spec.Selection) -> (reader.Request, bool) {
	if s == nil || s.mode != .Read {return {}, false}
	r := reader.Request{op = s.op}
	if spec.listing(s.op) {
		for option in ([?]spec.Option{.Tenant, .Folder, .Project, .Space, .Task}) {
			if !s.seen[option] {continue}
			if r.target.kind != .Invalid {return {}, false}
			kind := spec.Target_Kind.Invalid
			#partial switch option {
			case .Tenant: kind = .Account
			case .Folder: kind = .Folder
			case .Project: kind = .Project
			case .Space: kind = .Space
			case .Task: kind = .Task
			}
			r.target = {kind, s.options[option]}
		}
		if s.seen[.ID] {return {}, false}
	} else {
		for option in ([?]spec.Option{.Tenant, .Folder, .Project, .Space, .Task}) {
			if s.seen[option] {return {}, false}
		}
		kind := spec.Target_Kind.Invalid
		#partial switch s.op {
		case .Tasks_Get: kind = .Task
		case .Folders_Get: kind = .Folder
		case .Attachments_Get, .Attachments_Download: kind = .Attachment
		}
		r.target = {kind, s.options[.ID]}
	}
	if s.seen[.Page_Size] {
		value, good := strconv.parse_uint(s.options[.Page_Size], 10)
		if !good || value < 1 || value > spec.MAX_PAGE_SIZE {return {}, false}
		r.page_size = int(value)
	}
	r.cursor, r.destination = s.options[.Cursor], s.options[.Destination]
	return r, reader.valid(r) && (r.destination != "") == s.seen[.Sink_Grant] &&
	       (r.destination == "" || r.destination == s.options[.Sink_Grant] && spec.safe_path(r.destination))
}

@(private)
ids :: proc(text: string, allocator: mem.Allocator) -> ([]string, bool) {
	if text == "" {return nil, true}
	parts, err := strings.split(text, ",", allocator)
	if err != nil || len(parts) > writer.MAX_LIST {return nil, false}
	for part in parts {if !spec.identifier(part) {return nil, false}}
	return parts, true
}

effect_from :: proc(s: ^spec.Selection, allocator: mem.Allocator) -> (Effect, bool) {
	if s == nil || !(s.mode == .Plan || s.mode == .Apply) {return nil, false}
	o := s.options
	if s.op == .Groups_Delete {
		for option in ([?]spec.Option{.ID, .Folder, .Task, .Parent, .Title, .Description, .Task_Status, .Importance,
		                             .Responsible, .Follower, .Add_Responsible, .Remove_Responsible, .Custom_Status,
		                             .Share, .Add_Share, .Remove_Share, .Correlation}) {
			if s.seen[option] {return nil, false}
		}
		return admin.Group_Removal{o[.Group], o[.Confirm_Group]}, true
	}
	if s.seen[.Group] || s.seen[.Confirm_Group] {return nil, false}
	target_option: spec.Option
	kind := spec.Target_Kind.Folder
	#partial switch s.op {
	case .Tasks_Create, .Folders_Update: target_option = .Folder
	case .Tasks_Update: target_option, kind = .Task, .Task
	case .Folders_Create: target_option = .Parent
	case: return nil, false
	}
	for option in ([?]spec.Option{.ID, .Folder, .Task, .Parent}) {
		if s.seen[option] != (option == target_option) {return nil, false}
	}
	c := writer.Change{
		op = s.op, target = {kind, o[target_option]}, title = o[.Title], status = o[.Task_Status],
		importance = o[.Importance], custom_status = o[.Custom_Status], correlation = o[.Correlation],
	}
	if s.seen[.Description] {c.description = o[.Description]}
	for field in ([?]struct {into: ^[]string, option: spec.Option}{
		{&c.responsibles, .Responsible}, {&c.followers, .Follower}, {&c.add_responsibles, .Add_Responsible},
		{&c.remove_responsibles, .Remove_Responsible}, {&c.shares, .Share}, {&c.add_shares, .Add_Share},
		{&c.remove_shares, .Remove_Share},
	}) {
		parsed, ok := ids(o[field.option], allocator)
		if !ok {return nil, false}
		field.into^ = parsed
	}
	return c, true
}

// The exact independently granted route required for an uncertain effect.
lookup_request :: proc(op: spec.ID, target: spec.Target) -> (reader.Request, bool) {
	read: spec.ID
	#partial switch op {
	case .Tasks_Create: read = .Tasks_List
	case .Tasks_Update: read = .Tasks_Get
	case .Folders_Create: read = .Folders_List
	case .Folders_Update: read = .Folders_Get
	case: return {}, false
	}
	r := reader.Request{op = read, target = target}
	return r, reader.valid(r)
}

Effect_Request :: struct {
	op: spec.ID,
	target: spec.Target,
	path, body, correlation: string,
	facts: writer.Facts,
	lookup: reader.Request,
}

build_effect :: proc(effect: Effect, account, reader_account: string, reader_grant: spec.ID, a: mem.Allocator) -> (Effect_Request, bool) {
	if !spec.account_name(account) {
		return {}, false
	}
	switch e in effect {
	case writer.Change:
		w, ok := writer.build(e, a)
		if !ok {return {}, false}
		result := Effect_Request{e.op, e.target, w.path, w.body, e.correlation, w.facts, {}}
		if reader_account != "" {
			get, allowed := lookup_request(e.op, e.target)
			if !allowed || reader_grant != get.op || !spec.account_name(reader_account) ||
			   reader_account == account || !writer.valid_correlation(e.correlation) {
				return {}, false
			}
			result.lookup = get
		} else if reader_grant != .Invalid {return {}, false}
		return result, true
	case admin.Group_Removal:
		path, ok := admin.build(e, a)
		if !ok || reader_account != "" || reader_grant != .Invalid {return {}, false}
		return {op = .Groups_Delete, target = {.Group, e.group}, path = path}, true
	case: return {}, false
	}
	return {}, false
}

