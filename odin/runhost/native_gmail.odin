package runhost

import "core:time"
import fpl "../flowplan"

// Nonsecret identity of the sign-in and its private app and credential roots.
// A checked refresh may change token generation without changing this value.
Native_Gmail_Binding :: struct {
	login: [16]u8,
	app_device, app_inode, credential_device, credential_inode, google_device, google_inode: u64,
}

// Dispatch borrows all strings, cancellation and authority from the physical
// worker until it returns. Every effect requires live authority and a deadline.
Native_Gmail_Work :: struct {
	view: fpl.Gmail_View,
	binding: Native_Gmail_Binding,
	dispatch: Native_Connector_Dispatch,
	started, deadline: time.Tick,
	live_ctx: rawptr,
	live: proc(rawptr) -> bool,
	// For use under the credential lock. This checks stop, job and time only.
	active: proc(rawptr) -> bool,
	cancel: ^Native_Cancel,
	apply, confirm: string,
	approval: [32]u8,
}

Native_Gmail_Collection :: struct {
	pages, messages: int,
	complete: bool,
}

Native_Gmail_Draft :: struct {
	// Copy the safe provider ID here before releasing the response owner.
	id: [128]u8,
	length: int,
}

// The host owns these callbacks and ctx through physical join. Reads use
// collect for both operations. Drafts require approval and a durable receipt.
// All callbacks are synchronous and may only borrow their arguments.
Native_Gmail_Adapter :: struct {
	ctx: rawptr,
	accepts: proc(rawptr, fpl.Native_Op, fpl.Gmail_View) -> bool,
	binding: proc(rawptr, fpl.Native_Op, fpl.Gmail_View) -> (Native_Gmail_Binding, bool),
	collect: proc(rawptr, ^Native_Gmail_Work) -> (Native_Gmail_Collection, Native_Result),
	approval: proc(ctx: rawptr, view: fpl.Gmail_View, binding: Native_Gmail_Binding, preview: Native_Connector_Preview,
	               apply, confirm: string, fresh: bool) -> ([32]u8, bool),
	draft: proc(rawptr, ^Native_Gmail_Work) -> (Native_Gmail_Draft, Native_Result),
}

GMAIL_READER_SCOPE :: "https://www.googleapis.com/auth/gmail.readonly"
GMAIL_COMPOSE_SCOPE :: "https://www.googleapis.com/auth/gmail.compose"
GMAIL_INVOCATION_LIMIT :: 10 * time.Minute
GMAIL_READ_LIMIT :: 30 * time.Second

@(private)
Native_Gmail_Config :: struct {
	binding: Native_Gmail_Binding,
	preview: Native_Connector_Preview,
	approval, identity: [32]u8,
}

@(private)
native_gmail_grant :: proc(grant: ^Native_Grant, op: fpl.Native_Op, view: fpl.Gmail_View) -> bool {
	if grant == nil || !fpl.gmail_view_valid(op, view) || grant.gmail != op || grant.account != view.account ||
	   grant.service != nil || grant.connector != .Invalid || grant.home != {} || grant.providers != {} || grant.host_count != 0 {
		return false
	}
	if op == .Gmail_Draft_Create {return connector_hex(grant.apply, 32) && connector_hex(grant.confirm, 64)}
	return grant.apply == "" && grant.confirm == ""
}


@(private)
native_gmail_plan :: proc(plan: ^fpl.Plan) -> bool {
	summary, known := fpl.summary(plan)
	if !known || summary.natives != 1 {return false}
	for i in 0..<summary.nodes {
		op, _, valid := fpl.native(plan, fpl.Node_Index(i))
		if valid && fpl.gmail_operation(op) {return true}
	}
	return false
}
