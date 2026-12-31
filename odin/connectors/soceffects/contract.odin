// Synchronous typed seams for native social provider adapters.
package soc_effects

import "core:mem"
import "core:sys/posix"
import "core:time"
import http "../../../vendor/odin-http-client/odin/http"
import transport "../transport"
import phase "decide"

Digest :: phase.Digest
Intent_ID :: phase.Intent_ID
Family :: phase.Family
Category :: phase.Category

VERSION :: 1
APPROVAL_SECONDS :: 300
MAX_PHASES :: 65_536
MAX_ID :: 512
MAX_CURSOR :: 4096
MAX_TARGET :: 16 * 1024

Access :: struct {
	family: Family,
	operation: u16,
	owner: Digest, // canonical subject including provider tenant and account alias
	rights: Digest, // exact typed grants, targets, file rights and assertions
	generation: Digest, // all policy bindings and lease generations
}

Point :: enum u8 {
	Invalid, Preview, Apply, Read, Reconcile, Before_Send, Publish, Status,
}

Authorization :: struct {
	point: Point,
	access: Access,
	intent: Intent_ID,
	phase: u32,
	launch: Digest, // host's dispatch commitment; empty for standalone
	http_authority: string,
}

Fault :: enum u8 {
	Before_Consume, After_Consume, After_Action_Claim, After_Phase_Claim, Before_Wire,
	After_Wire, Before_Receipt, After_Receipt,
}

// All callbacks are foreground and borrowed until the entry point returns.
// The host owns the private directory, signing key, session and deadline.
Context :: struct {
	user: rawptr,
	dir: posix.FD,
	key: ^Digest,
	cancel: ^transport.Cancel,
	deadline: time.Tick,
	live: proc(user: rawptr) -> bool,
	authorize: proc(user: rawptr, request: Authorization) -> bool,
	wall_seconds: proc(user: rawptr) -> i64,
	fault: proc(user: rawptr, at: Fault, ordinal: u32) -> bool,
}

Method :: http.Method
Field :: http.Field
Credential :: transport.Credential
Wire_Limits :: transport.Limits
Response :: transport.Response

// origin is represented by a static family authority and an exact ordered
// origin-form target. The credentials are supplied by the checked lease.
Wire :: struct {
	method: Method,
	authority, target: string,
	headers: []Field,
	body: []u8,
	file: ^Checked_File,
	region: Region,
	credential: Maybe(Credential),
	limits: Wire_Limits,
}

Mode :: enum u8 {Invalid, Exact, From_Predecessor}

Phase :: struct {
	mode: Mode,
	wire: Digest, // exact wire digest or a typed, immutable recipe digest
	reply: Digest, // typed allowed reply and matching requirements
}

Plan :: struct {
	access: Access,
	action: Digest, // stable effect identity on this owner/resource
	operands: Digest, // committed typed operands, input files, prior state and assertions
	preview: Digest, // saved catalog and step, zero for standalone
	previous: Intent_ID, // prior attempt verified to have made no effect, if any
	phases: []Phase, // one-based implicit predecessor chain
	user: rawptr,
	materialize: Materialize,
	match: Match,
}

Approval :: struct {
	id: Intent_ID,
	confirm: Digest,
	issued, expires: i64,
}

Receipt :: struct {
	category: Category,
	correlation: string,
	evidence: Digest,
	acknowledged: u64,
}

Outcome :: struct {
	category: Category,
	intent: Intent_ID,
	phase, confirmed: u32,
	correlation: [MAX_ID]u8,
	correlation_len: u16,
	evidence: Digest,
	acknowledged: u64,
	durable: bool,
}

// For a dynamic phase produced from a durable predecessor, materialize must
// validate the recipe and derive coordinates exclusively from the checked
// plan and predecessor. Returned borrows last through the exchange.
Materialize :: #type proc(user: rawptr, phase: u32, recipe: Phase, predecessor: ^Outcome,
	allocator: mem.Allocator) -> (Wire, bool)

// Decode success or documented rejection and independently match the allowed
// reply, target, accepted prefix and correlation. No match means Unknown.
Match :: #type proc(user: rawptr, phase: u32, recipe: Phase, wire: ^Wire,
	reply: ^Response, allocator: mem.Allocator) -> Receipt

Region :: struct {offset, length: u64}

File_Ref :: struct {
	path: string,
	length: u64,
	digest: Digest,
	identity: Digest,
}

// Owns an anonymous snapshot until file_close. Fields are private to the package.
Checked_File :: struct {
	fd: posix.FD,
	length: u64,
	digest: Digest,
	identity: Digest,
	open: bool,
}

Read_Bounds :: struct {
	pages: int,
	bytes: u64,
	cursor_bytes: int,
}

Page :: struct {
	next: string,
	items: u64,
	partial: bool,
}

Build_Page :: #type proc(user: rawptr, cursor: string, allocator: mem.Allocator) -> (Wire, bool)
Decode_Page :: #type proc(user: rawptr, response: ^Response, allocator: mem.Allocator) -> (Page, bool)
Verified_Verdict :: enum u8 {Invalid, Pending, Effect, No_Effect}

Reconcile_Match :: #type proc(user: rawptr, original: ^Outcome, response: ^Response,
	allocator: mem.Allocator) -> (Verified_Verdict, Receipt)
