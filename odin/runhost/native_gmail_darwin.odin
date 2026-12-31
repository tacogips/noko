#+build darwin
package runhost

import "core:crypto/sha2"
import "core:time"
import "core:strconv"
import fpl "../flowplan"
import fr "../flowrun"

@(private)
native_gmail_config :: proc(adapter: Native_Gmail_Adapter, view: fpl.Gmail_View, grant: ^Native_Grant,
                            preview: Native_Connector_Preview, fresh: bool) -> (Native_Gmail_Config, bool) {
	op := view.operation
	draft := op == .Gmail_Draft_Create
	if !native_gmail_grant(grant, op, view) ||
	   (draft && (adapter.approval == nil || adapter.draft == nil)) || (!draft && adapter.collect == nil) {
		return {}, false
	}
	binding, live := native_gmail_binding(adapter, op, view)
	if !live {return {}, false}
	approval: [32]u8
	if draft {
		ok: bool
		approval, ok = adapter.approval(adapter.ctx, view, binding, preview, grant.apply, grant.confirm, fresh)
		if !ok || approval == {} {return {}, false}
	}
	hash: sha2.Context_256
	sha2.init_256(&hash)
	for text in ([14]string{
		"noko-native-gmail-identity-1", fpl.native_op_name(op), view.account, view.query, view.mail_sha256,
		GMAIL_READER_SCOPE, GMAIL_COMPOSE_SCOPE if draft else "", NATIVE_CATALOG_OWNER, preview.snapshot.id, preview.step,
		grant.apply, grant.confirm, transmute(string)binding.login[:], transmute(string)approval[:],
	}) {catalog_launch_hash_text(&hash, text)}
	for number in ([9]u64{
		u64(view.version), u64(view.first), u64(preview.snapshot.sequence),
		binding.app_device, binding.app_inode, binding.credential_device, binding.credential_inode,
		binding.google_device, binding.google_inode,
	}) {catalog_launch_hash_number(&hash, number)}
	digests := [2][32]u8{preview.source, preview.instance}
	for &digest in digests {catalog_launch_hash_text(&hash, transmute(string)digest[:])}
	authority := preview.snapshot.authority
	catalog_launch_hash_text(&hash, transmute(string)authority[:])
	identity: [32]u8
	sha2.final(&hash, identity[:])
	return {binding, preview, approval, identity}, true
}

@(private)
native_gmail_binding :: proc(adapter: Native_Gmail_Adapter, op: fpl.Native_Op, view: fpl.Gmail_View) -> (Native_Gmail_Binding, bool) {
	if !fpl.gmail_view_valid(op, view) || adapter.accepts == nil || adapter.binding == nil ||
	   !adapter.accepts(adapter.ctx, op, view) {return {}, false}
	binding, live := adapter.binding(adapter.ctx, op, view)
	if !live || binding.login == {} || binding.app_inode == 0 || binding.credential_inode == 0 || binding.google_inode == 0 {return {}, false}
	return binding, true
}

@(private)
native_gmail_work :: proc(slot: ^Native_Slot, view: fpl.Gmail_View, started: time.Tick, out: []u8) -> (int, Native_Result) {
	adapter := slot.adapter.gmail
	dispatch := slot.connector
	ticket := dispatch.ticket
	if !native_gmail_grant(&slot.grant, slot.op, view) || dispatch.policy == {} || dispatch.inode == 0 ||
	   ticket.run_id == 0 || ticket.serial == 0 || ticket.wave != 0 || ticket.item != 0 {
		return 0, .Refused
	}
	work := Native_Gmail_Work{
		view = view, binding = slot.gmail.binding, dispatch = dispatch, started = started, deadline = slot.deadline,
		live_ctx = slot, live = native_job_live, active = native_job_active, cancel = &slot.cancel,
		apply = slot.grant.apply, confirm = slot.grant.confirm, approval = slot.gmail.approval,
	}
	if !work.live(work.live_ctx) {return 0, .Stopped}
	if slot.op == .Gmail_Draft_Create {
		if adapter.draft == nil || work.approval == {} {return 0, .Refused}
		receipt, result := adapter.draft(adapter.ctx, &work)
		if result != .Ok {return 0, result}
		if receipt.length < 1 || receipt.length > len(receipt.id) {return 0, .Lost}
		id := receipt.id[:receipt.length]
		for c in id {
			if !(c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || c == '_' || c == '-') {
				return 0, .Lost
			}
		}
		n, written := gmail_result(out, `{"ok":true,"data":{"id":"`, string(id), `","status":"created"}}`)
		if !written {return 0, .Lost}
		return n, .Ok
	}
	if adapter.collect == nil {return 0, .Refused}
	receipt, result := adapter.collect(adapter.ctx, &work)
	if result != .Ok {return 0, result}
	if receipt.pages < 0 || receipt.pages > 100 || receipt.messages < 0 || receipt.messages > 1000 || !receipt.complete {
		return 0, .Failed
	}
	pages, messages: [20]u8
	n, written := gmail_result(out, `{"ok":true,"data":{"pages":`, strconv.write_uint(pages[:], u64(receipt.pages), 10),
		`,"messages":`, strconv.write_uint(messages[:], u64(receipt.messages), 10), `,"complete":true}}`)
	if !written {return 0, .Failed}
	return n, .Ok
}

@(private)
gmail_result :: proc(out: []u8, parts: ..string) -> (int, bool) {
	limit := min(len(out), fr.result_limit(.Plugin, 0))
	n := 0
	for part in parts {
		if len(part) > limit-n {return 0, false}
		n += len(part)
	}
	at := 0
	for part in parts {at += copy(out[at:], transmute([]u8)part)}
	return n, true
}
