package runhost

import "core:mem"
import ga "../connectors/gmail/spec"
import fp "../flowplan"

#assert(u8(ga.Allowance.None) == u8(Productivity_Allowance.None))
#assert(u8(ga.Allowance.Send) == u8(Productivity_Allowance.Send))
#assert(u8(ga.Allowance.Modify) == u8(Productivity_Allowance.Modify))
#assert(u8(ga.Allowance.Delete) == u8(Productivity_Allowance.Delete))
#assert(u8(ga.Allowance.Labels) == u8(Productivity_Allowance.Labels))
#assert(u8(ga.Allowance.Import) == u8(Productivity_Allowance.Import))
#assert(u8(ga.Allowance.Insert) == u8(Productivity_Allowance.Insert))

@(private)
gmail_action_target_required :: proc(row: ga.Row) -> bool {
	return row.allowance == .Modify || row.allowance == .Delete || row.allowance == .Labels
}

@(private)
gmail_action_rights :: proc(g: Gmail_Action_Grant, approval: bool) -> bool {
	row := ga.get(g.operation)
	return row.id != .Invalid && ga.account_name(g.account) &&
	       g.allowance == Productivity_Allowance(row.allowance) &&
	       g.has_reader == (row.reader != "") && g.reader_grant == row.reader &&
	       g.store_read == (row.id == .Digest) &&
	       g.has_target == gmail_action_target_required(row) && g.has_target == (g.target != "") &&
	       g.has_create == (g.create_grant != "") &&
	       (!g.has_create || row.id == .Attachment_Get && ga.save_path(g.create_grant)) &&
	       native_approval_fields(approval && row.effect != .Read, g.apply, g.confirm)
}

@(private)
gmail_action_selector :: proc(sel: Service_Selectors, operation, account, apply, confirm: string) -> (Gmail_Action_Grant, bool) {
	g := Gmail_Action_Grant{
		operation = ga.resolve(operation), account = account, apply = apply, confirm = confirm,
		create_grant = sel.create_grant, reader_grant = sel.reader_grant, target = sel.target,
		has_create = sel.create_grant != "", has_reader = sel.reader_grant != "", has_target = sel.target != "",
		store_read = sel.store_read, allowance = sel.allowance,
	}
	if !gmail_action_rights(g, true) {return {}, false}
	return g, true
}

@(private)
gmail_action_matches :: proc(g: ^Gmail_Action_Grant, v: fp.Gmail_Action_View) -> bool {
	return gmail_action_view_rights(g, v, true)
}

// Review uses the same exact secondary rights without launch credentials.
gmail_action_review_matches :: proc(g: ^Gmail_Action_Grant, v: fp.Gmail_Action_View) -> bool {
	return fp.gmail_action_view_valid(v) && ga.get(v.operation).effect != .Read &&
	       gmail_action_view_rights(g, v, false)
}

@(private)
gmail_action_view_rights :: proc(g: ^Gmail_Action_Grant, v: fp.Gmail_Action_View, approval: bool) -> bool {
	if g == nil || !gmail_action_rights(g^, approval) || g.operation != v.operation ||
	   g.account != v.account || g.create_grant != v.selection.values[.Save] {return false}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	return ga.target_matches(v.operation, v.selection, g.target, mem.dynamic_arena_allocator(&arena))
}

@(private)
gmail_action_value_option :: proc(sel: ^Native_Selectors, flag: string) -> ^string {
	if flag == "--connector-target" {return &sel.services.target}
	return nil
}

@(private)
gmail_action_switch :: proc(flag: string) -> (Productivity_Allowance, bool) {
	switch flag {
	case "--connector-store-read": return .None, true
	case "--allow-send": return .Send, true
	case "--allow-modify": return .Modify, true
	case "--allow-delete": return .Delete, true
	case "--allow-labels": return .Labels, true
	case "--allow-import": return .Import, true
	case "--allow-insert": return .Insert, true
	}
	return .None, false
}

@(private)
gmail_action_take_switch :: proc(sel: ^Native_Selectors, allowance: Productivity_Allowance) -> bool {
	if allowance == .None {
		if sel.services.store_read {return false}
		sel.services.store_read = true
	} else {
		if sel.services.allowance != .None {return false}
		sel.services.allowance = allowance
	}
	return true
}
