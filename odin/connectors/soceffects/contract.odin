// Synchronous typed seams for native social provider adapters.
package soc_effects

import "core:mem"
import "core:sys/posix"
import "core:time"
import http "../../../vendor/odin-http-client/odin/http"
import transport "../transport"
import secret "../secret"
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
MAX_FILE_REFS :: 128
MAX_CONTINUATION :: 8192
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
	purpose: Point, // origin of a before-send or publication check
	access: Access,
	intent: Intent_ID,
	phase: u32,
	launch: Digest, // host's dispatch commitment; empty for standalone
	http_authority, http_target, file_path: string,
	method: Method,
	wire: Digest,
	x_upload: X_Upload, // dedicated OAuth1 audience and phase
}

Fault :: enum u8 {
	Before_Consume, After_Consume, After_Action_Claim, After_Phase_Claim, Before_Wire,
	After_Wire, Before_Receipt, After_Receipt, Before_Resolution, After_Resolution,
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
	anchor: Anchor, // required for Meta effect claims, publication and restart
	review_chain: Review_Chain_Check, // Plan_Apply journal proof under the family lock
	post_claim: Post_Claim, // required for Meta Plan_Apply and Instagram Upload
	test_transport: ^transport.Test_Setup, // offline fixtures only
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
	sealed_target: secret.Secret, // optional protected full target; target holds only its path
	correlation: string, // safe provider identifier expected by reconciliation
	headers: []Field,
	body: []u8,
	file: ^Checked_File,
	prefix, suffix: []u8, // optional bounded multipart framing around a file region
	region: Region,
	credential: Maybe(Credential),
	developer_token: Maybe(Credential), // Ads only; secret stays outside wire commitment
	limits: Wire_Limits,
	streamed: bool, // body goes only to a bounded foreground stream callback
	transient_attempts: u8, // reviewed per-family attempts, 0 selects 1
	x_upload: X_Upload, // zero for ordinary API wires
}

Mode :: enum u8 {Invalid, Exact, From_Predecessor}

Phase :: struct {
	mode: Mode,
	inspect: bool, // separately authorized read-only phase
	wire: Digest, // exact wire digest or a typed, immutable recipe digest
	reply: Digest, // typed allowed reply and matching requirements
}

Plan :: struct {
	access: Access,
	resource: Digest, // resource shared by concurrent presentations
	action: Digest, // stable effect identity on this owner/resource
	operands: Digest, // committed typed operands, input files, prior state and assertions
	preview: Digest, // saved catalog and step, zero for standalone
	previous: Intent_ID, // prior attempt verified to have made no effect, if any
	phases: []Phase, // one-based implicit predecessor chain
	files: []File_Ref, // same canonical order at preview and apply
	// X can borrow identically named relative files from different policy
	// roots. These absolute policy coordinates identify the ordered pins.
	x_file_coordinates: []string,
	pinned: []^Checked_File, // apply borrows a verified handle per file
	user: rawptr,
	materialize: Materialize,
	match: Match,
	// X attached publication opts into the authenticated resolution chain.
	materialize_prefix: Materialize_Prefix,
	processing: []Processing_Step, // ordered by ordinal, one per attachment
	build_check: Build_Processing,
	match_check: Match_Processing,
	check_delay: Check_Delay, // optional bounded delay from the first Pending reply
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
	continuation: [MAX_CONTINUATION]u8,
	continuation_len: u16,
	poll_after: time.Duration, // live Pending reply only
	written: int, // bytes rendered in the caller's output buffer
	durable: bool,
}

// For a dynamic phase produced from a durable predecessor, materialize must
// validate the recipe and derive coordinates exclusively from the checked
// plan and predecessor. Returned borrows last through the exchange.
Materialize :: #type proc(user: rawptr, phase: u32, recipe: Phase, predecessor: ^Outcome,
	allocator: mem.Allocator) -> (Wire, bool)

// Compact, authenticated outcomes in original phase order. The slice and all
// derived borrows expire with the synchronous materializer.
Phase_Result :: struct {
	correlation: [MAX_ID]u8,
	correlation_len: u16,
	evidence: Digest,
	acknowledged: u64,
}

Materialize_Prefix :: #type proc(user: rawptr, phase: u32, recipe: Phase,
	prefix: []Phase_Result, allocator: mem.Allocator) -> (Wire, bool)

Processing_Step :: struct {
	ordinal: u32,
	status: Access, // separately bound media.status access with the same plan generation
	authority: string,
	polls: u8,
	initial_delay, max_delay: time.Duration,
}

Check_Delay :: #type proc(user: rawptr, ordinal: u32, response: ^Response) -> time.Duration

Build_Processing :: #type proc(user: rawptr, step: Processing_Step, media_id: string,
	allocator: mem.Allocator) -> (Wire, bool)
Match_Processing :: #type proc(user: rawptr, pending: ^Outcome, response: ^Response,
	allocator: mem.Allocator) -> (Verified_Verdict, Receipt, time.Duration)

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
	root: posix.FD,
	path: string, // borrowed through file_close
}

Read_Bounds :: struct {
	pages: int,
	bytes: u64,
	items: u64, // zero uses the row decoder's own item limit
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

Anchor_Point :: enum u8 {Claim, Recover, Receipt, Reconcile}
Anchor :: #type proc(user: rawptr, at: Anchor_Point, intent: Intent_ID,
	phase: u32, plan, evidence: Digest) -> bool

// Value projection of the authenticated phase claim. No key, credential,
// filesystem handle or mutable record crosses these callbacks.
Attempt :: struct {
	family: Family,
	operation: u16,
	owner, generation: Digest,
	intent: Intent_ID,
	ordinal: u32,
	launch, plan, wire, tag: Digest,
}

Decision_Status :: enum u8 {Invalid, Pending, Unavailable, Effect, No_Effect}

Decision :: struct {
	status: Decision_Status,
	attempt, evidence, audit: Digest,
}

// Both callbacks run under submission_lock. Bind checks the exact authenticated
// preview association and original access. Lookup uses only broker custody.
Proof_Source :: struct {
	user: rawptr,
	bind: #type proc(user: rawptr, original: Access, intent: Intent_ID, plan: Digest, previous: Intent_ID) -> bool,
	lookup: #type proc(user: rawptr, attempt: Attempt) -> Decision,
}

Resolution_Kind :: enum u8 {None, Verified_Effect, Verified_No_Effect}
Review_Outcome :: struct {
	out: Outcome,
	resolution: Resolution_Kind,
}

// Read-side journal expectation. A zero tag requires absence, except that
// an absent local Resolution may have an exact interrupted Reconcile anchor.
Review_Chain :: struct {
	intent: Intent_ID,
	plan, claim, receipt, resolution: Digest,
}

// Recover and verify the broker chain under its journal lock, then release
// that lock before returning. Return the verified Reconcile tag (zero if
// absent) and false on gaps, conflicting events or unconfirmed custody.
Review_Chain_Check :: #type proc(user: rawptr, chain: Review_Chain) -> (Digest, bool)
Post_Claim :: #type proc(user: rawptr, attempt: Attempt) -> bool

// The correlation borrows the locked claim through the callback. Complete
// validation and any predecessor-side publication before returning.
Upload_Inspection :: #type proc(user: rawptr, attempt: Attempt, correlation: string,
	allocator: mem.Allocator) -> bool
