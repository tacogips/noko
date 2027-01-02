package connector_googledocs

import "core:mem"
import "core:strings"
import "core:time"
import auth "../auth"
import google "../google"
import transport "../transport"
import spec "spec"
import http "../../../vendor/odin-http-client/odin/http"

// A file and its parent, owned by the local user. Zero inode is absent.
File_Identity :: struct {
	device, inode, owner: u64,
}

Input_Identity :: struct {
	file, parent: File_Identity,
}

Sink :: struct {
	path: string,
	replace: bool,
	parent, previous: File_Identity,
}

// Borrows exact bytes and the verified file and parent identities. For a
// sink, the binder supplies the checked parent and existing target, if any.
Inputs :: struct {
	bytes: []u8,
	input: Input_Identity,
	input_digest: [32]u8,
	sink: Sink,
	ready: bool,
}

// Borrows the prepared owner. Headers exclude credentials.
Saved_Request :: struct {
	method: http.Method,
	host, url, account: string,
	need: google.Need,
	identity: spec.Identity,
	headers: []http.Field,
	body, upload: []u8,
	sink: Sink,
	input: Input_Identity,
}

// Move once into its owner and release with prepared_destroy. The internal
// storage is allocated by the allocator passed to prepare_saved.
Prepared :: struct {
	allocator: mem.Allocator,
	request: Request,
	operation: spec.ID,
	url: string,
	body, upload: []u8,
	input: Input_Identity,
	input_digest: [32]u8,
	sink: Sink,
	ready: bool,
}

// All callbacks run synchronously and borrow ctx through execute_saved.
// acquire transfers an owned lease on success. lease_live must verify the
// current generation and expiry under the same bound login and linked roots.
Guard :: struct {
	ctx: rawptr,
	deadline: time.Tick,
	cancel: ^transport.Cancel,
	login: auth.Login,
	active: proc(ctx: rawptr) -> bool,
	live: proc(ctx: rawptr) -> bool,
	acquire: proc(ctx: rawptr, account: string, need: google.Need, rejected: u64) -> (auth.Lease, google.Status),
	lease_live: proc(ctx: rawptr, lease: ^auth.Lease) -> bool,
	claim: proc(ctx: rawptr, prepared: ^Prepared) -> bool,
	claimed_live: proc(ctx: rawptr) -> bool,
	finish: proc(ctx: rawptr, outcome: Outcome, result: []u8) -> bool,
	sink_live: proc(ctx: rawptr, sink: Sink) -> bool,
	sink_commit: proc(ctx: rawptr, sink: Sink, bytes: []u8) -> transport.Save_Result,
}

Prepare_Saved :: #type proc(selection: spec.Selection, inputs: Inputs, allocator: mem.Allocator) -> (Prepared, Status)
Execute_Saved :: #type proc(env: ^Env, prepared: ^Prepared, guard: ^Guard, out: ^strings.Builder) -> Outcome
Prepared_Destroy :: #type proc(prepared: ^Prepared)
