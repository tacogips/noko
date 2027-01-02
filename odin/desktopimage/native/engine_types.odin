#+build darwin
package imagenative

import di ".."
import dd "../../desktopdelivery"
import local "../../desktopdelivery/local"
import "core:mem"

Engine_Operation :: enum { Invalid, Produce, Verify, Handoff }
Engine_Status :: enum { Invalid, Complete, Refused, Failed, Unknown }

// A callback reports its primary and cleanup errors separately. Unknown means
// the effect may have occurred; Refused/Failed require a known effect outcome.
Engine_Outcome :: struct {
	status: Engine_Status,
	primary, cleanup: dd.Error,
}

Engine_Grant :: struct {
	operation: Engine_Operation,
	namespace: di.Manifest_Namespace,
	caller, run, nonce, attempt, review: dd.ID,
	request, policy, manifest: dd.Digest,
	workspace, metadata_owner, parent: dd.Root_ID,
	destination: di.Manifest_Destination,
	network: Network_Permissions,
	deadline: u64,
}

Engine_Approval :: struct {
	binding: di.Manifest_Handoff_Binding,
	reviewer, decision: dd.ID,
	verification: dd.ID, // nonce of the independently retained Verify issuance
}

Engine_File :: struct {
	id: dd.Root_ID,
	size: u64,
	digest: dd.Digest,
}

// The adapter checks exact membership, types, ownership, modes, metadata,
// named/held identity, volume and absence of aliases when returning this set.
// Zero cask and casks_dir denote the three-file form. Parent is the holder of
// root; it remains the same across an exclusive move.
Engine_Set :: struct {
	parent, root, casks_dir: dd.Root_ID,
	image, checksum, manifest, cask: Engine_File,
}

Engine_Produced :: struct {
	grant: Engine_Grant,
	set: Engine_Set,
	submissions: di.Manifest_Submissions,
	receipts: [2]Submission_Receipt,
}

Engine_Verified :: struct {
	grant: Engine_Grant,
	produced: Engine_Produced,
	set: Engine_Set,
}

Engine_Moved :: struct {
	grant: Engine_Grant,
	verified: Engine_Verified,
	approval: Engine_Approval,
	set: Engine_Set,
}

// Returned only by launcher-side completion. Namespace identifies fixture
// receipts even when the entire protocol has been exercised by a test owner.
Engine_Receipt :: struct {
	moved: Engine_Moved,
	child: dd.ID,
}

Engine_Submission_Dispatch :: struct {
	invocation: dd.ID,
	kind: Submission_Kind,
	input: di.Image_Measurement,
}

Engine_Result :: struct {
	row: di.Row,
	outcome: Engine_Outcome,
	tool: Tool_Error,
	// Retain the exact parsed IDs on uncertain results for reconciliation only.
	notary_ids: [2]dd.ID,
	submissions: [2]Submission_Receipt,
	submission_dispatches: [2]Engine_Submission_Dispatch,
	produced: Engine_Produced,
	verified: Engine_Verified,
	moved: Engine_Moved,
	receipt: Engine_Receipt,
}

Engine_Input :: struct {
	grant: Engine_Grant,
	authority: ^di.Manifest_Authority,
	stage: ^dd.Bundle, // independently admitted stage description
	source: ^local.Release_Source_Expected, // producer only, from the independent reviewed export
	policy: ^Tool_Policy,
	signing_text: string,
	paths: Tool_Paths, // paths for this operation's private tree
	asset: string,
	allocator: mem.Allocator,
}

// Request views and callback arguments borrow for the duration of the call.
// The owner keeps returned observations immutable and alive throughout the
// operation. The engine keeps no handles and never calls callbacks concurrently.
Engine_Boundary :: struct {
	grant: Engine_Grant,
	step: di.Effect,
}

Engine_Records :: struct {
	set: Engine_Set,
	checksum, manifest, cask: []u8,
}

Engine_Stage_Copy :: struct {
	root: dd.Root_ID,
	members: [dd.BUNDLE_MEMBER_COUNT]dd.Member,
	files: [dd.BUNDLE_MEMBER_COUNT][]u8,
}

Engine_Walk :: struct {
	mount: Mount_Observation, // includes a fresh, exact single-app top-level check below
	only_noko_app: bool,
	root: dd.Root_ID,
	signed_subject: dd.Digest, // stable tree subject for the pre-ticket signed walk
	members: []di.Inventory_Member, // full independent walk including the root
	attributes: []di.Inventory_Attribute,
	executables: [dd.Role][]u8, // fresh held file reads, not a structural probe
	seal_valid: bool, // independent static code resource validation
}

Engine_Code_Observation :: struct {
	// The independently held app root for app targets, or image inode for DMG.
	object: dd.Root_ID,
	signature: di.Signature_Observation,
}

Engine_Files_At :: enum { Invalid, Candidate, Copy, Copy_With_Cask, Sealed, Durable }
Engine_Measure_Kind :: enum { Invalid, Archive, Image }
Engine_Record_Kind :: enum { Invalid, Checksum, Manifest, Cask }
ENGINE_CHECKSUM_SUFFIX :: ".sha256"
ENGINE_MANIFEST_NAME :: "image.record"
ENGINE_CASK_PATH :: "Casks/noko-app.rb"

Engine_Tool_Request :: struct {
	paths: Tool_Paths,
	intent: Tool_Intent,
	subject: Named_Pin, // expected submitted or attached file, independently reobserved
	attachment: Attachment,
	verified_mount: Verified_Mount,
}

Engine_Cleanup_Request :: struct {
	boundary: Engine_Boundary,
	set: Engine_Set,
	attachment: Attachment,
	attach_invocation: dd.ID,
	attach_subject: Named_Pin,
	mountpoint: string,
	mountpoint_id: dd.Root_ID,
	move_attempted: bool,
	notary_ids: [2]dd.ID,
	submissions: [2]Submission_Receipt,
	submission_dispatches: [2]Engine_Submission_Dispatch,
}

// Synchronous trusted adapter. consume authenticates under the lease and
// burns the nonce once. current rechecks the exact consumed grant, lease,
// cancellation, clock and the current decision referenced by a handoff grant.
// validate_* compares independently retained issuance
// or decisions on the authority channel, never candidate-derived evidence.
// read_source performs deliverylocal.read_release_source on the exact supplied
// expectations. copy_source and walk_stage_copy create and independently
// reread the exact private stage copy with no hardlinks or extra metadata.
// preflight and execute bind pinned descriptors for all operands and unaffected
// members under the lease. signature independently checks static code for the
// role below the supplied app root, or the supplied image for target DMG.
// Copy_With_Cask is the exact open four-file set. Sealed is the closed and
// synced private set. Durable reopens the approved destination by name.
// move_exclusive checks the exact sealed inode and absent destination under
// exclusive custody. cleanup removes only proven owned scratch and contains
// mounts, never deletes or retries an uncertain destination/submission.
// A successful close/move/sync/cleanup attests the specified filesystem
// postcondition. The engine additionally checks identity and bytes on reads.
Engine_Effects :: struct {
	data: rawptr,
	consume: proc(rawptr, Engine_Grant) -> Engine_Outcome,
	current: proc(rawptr, Engine_Boundary) -> (Engine_Grant, u64, Engine_Outcome),
	validate_produced: proc(rawptr, Engine_Produced) -> Engine_Outcome,
	validate_verified: proc(rawptr, Engine_Verified) -> Engine_Outcome,
	validate_approval: proc(rawptr, Engine_Approval) -> Engine_Outcome,

	read_source: proc(rawptr, Engine_Boundary, ^local.Release_Source_Expected) -> (^local.Release_Source, Engine_Outcome),
	copy_source: proc(rawptr, Engine_Boundary, ^local.Release_Source) -> Engine_Outcome,
	walk_stage_copy: proc(rawptr, Engine_Boundary) -> (Engine_Stage_Copy, Engine_Outcome),
	keychain: proc(rawptr, Engine_Boundary) -> (Keychain_Observation, Engine_Outcome),

	preflight: proc(rawptr, Engine_Boundary, Engine_Tool_Request) -> (Tool_Preflight, Engine_Outcome),
	execute: proc(rawptr, Engine_Boundary, ^Tool_Invocation) -> (Tool_Execution, Tool_Observation, Engine_Outcome),
	measure: proc(rawptr, Engine_Boundary, Engine_Measure_Kind, string) -> (Engine_File, Engine_Outcome),
	walk_app: proc(rawptr, Engine_Boundary, string, Attachment) -> (Engine_Walk, Engine_Outcome),
	signature: proc(rawptr, Engine_Boundary, Tool_Target, string, Attachment) -> (Engine_Code_Observation, Engine_Outcome),

	write_record: proc(rawptr, Engine_Boundary, Engine_Record_Kind, []u8) -> Engine_Outcome,
	read_set: proc(rawptr, Engine_Boundary, Engine_Files_At) -> (Engine_Records, Engine_Outcome),
	close_candidate: proc(rawptr, Engine_Boundary) -> Engine_Outcome,
	copy_candidate: proc(rawptr, Engine_Boundary, Engine_Set) -> Engine_Outcome,
	seal: proc(rawptr, Engine_Boundary, Engine_Set) -> Engine_Outcome,
	move_exclusive: proc(rawptr, Engine_Boundary, Engine_Set, di.Manifest_Destination) -> (di.Destination, Engine_Outcome),
	sync_parent: proc(rawptr, Engine_Boundary, Engine_Set) -> Engine_Outcome,
	cleanup: proc(rawptr, Engine_Cleanup_Request) -> Engine_Outcome,
}

Engine_Child_Exit :: struct {
	child: dd.ID,
	handoff_nonce: dd.ID,
	clean_exit, reaped, descendants_gone: bool,
}

Engine_Launcher :: struct {
	data: rawptr,
	// Independent launcher observations, available only after waiting for the
	// exact child. Reinspect reopens the destination after that exit.
	current: proc(rawptr, Engine_Boundary) -> (Engine_Grant, u64, Engine_Outcome),
	validate_moved: proc(rawptr, Engine_Moved) -> Engine_Outcome,
	waited: proc(rawptr, Engine_Moved) -> (Engine_Child_Exit, Engine_Outcome),
	reinspect: proc(rawptr, Engine_Moved) -> (Engine_Records, Engine_Outcome),
	// Atomically reserve the only receipt for this handoff nonce under lease.
	// The launcher releases the receipt only after engine_finish returns it.
	reserve_receipt: proc(rawptr, Engine_Moved, Engine_Child_Exit) -> Engine_Outcome,
}
