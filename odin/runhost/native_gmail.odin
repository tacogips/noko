package runhost

import "core:time"
import fpl "../flowplan"

// Nonsecret identity of the sign-in and its private app and credential roots.
// A checked refresh may change token generation without changing this value.
Native_Gmail_Binding :: struct {
	login: [16]u8,
	app_device, app_inode, credential_device, credential_inode: u64,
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
	approval: proc(rawptr, fpl.Gmail_View, Native_Gmail_Binding, Native_Connector_Preview,
	               apply, confirm: string, fresh: bool) -> ([32]u8, bool),
	draft: proc(rawptr, ^Native_Gmail_Work) -> (Native_Gmail_Draft, Native_Result),
}
