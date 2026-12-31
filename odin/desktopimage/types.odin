package desktopimage

// This is the finite release protocol. A native adapter must independently bind
// each observation class to its pinned attempt, real bytes, process and custody.
// A class by itself supplies no native evidence or authority.
Attempt :: enum u8 { None, A, B }
Submission_ID :: enum u8 { None, A, B }

Evidence :: enum u8 {
	Absent,
	A,
	B,
	Good,
	Stage_Bytes,
	Signed_App,
	Stapled_App,
	Unsigned_Image,
	Signed_Image,
	Stapled_Image_A,
	Changed_Bytes,
	Occupied,
	Approved_Effects,
	Destination_Binding,
	Archived_Zip,
	Reviewed_Build,
	Sealed_Pins,
	Held_Custody,
	Pinned_Keychain,
	Frozen_App_A,
	Frozen_App_B,
	Stapled_Image_B,
}

// Stable effect IDs match the successful prefix lengths in specs/desktopimage.qnt.
Effect :: enum u8 {
	None,
	Produce_Grant,
	Build_Argv,
	Darwin_Stage,
	Creation_Pins,
	Source_Custody,
	Explicit_Keychain,
	Source_Recheck,
	Private_Copy,
	Sign_Storage,
	Sign_Cli,
	Sign_Main,
	Sign_Outer,
	Verify_Storage,
	Verify_Cli,
	Verify_Main,
	Verify_Outer,
	App_Zip,
	App_Accept,
	App_Staple,
	App_Ticket,
	App_Recheck,
	App_Assess,
	Freeze_App,
	Create_Dmg,
	Sign_Dmg,
	Verify_Dmg_Signature,
	Dmg_Accept,
	Dmg_Staple,
	Dmg_Ticket,
	Dmg_Recheck,
	Dmg_Assess,
	Verify_Image,
	Attach_Production,
	Observe_Production,
	Detach_Production,
	Measure_Final,
	Checksum,
	Manifest,
	Candidate_Close,
	Verify_Grant,
	Candidate_Records,
	Candidate_Image,
	Attach_Candidate,
	Observe_Candidate,
	Detach_Candidate,
	Candidate_Reopen,
	Review_Approval,
	Handoff_Grant,
	Copy_Records,
	Copy_Image,
	Attach_Copy,
	Observe_Copy,
	Detach_Copy,
	Copy_Reopen,
	Cask,
	Seal_Set,
	Move,
	Parent_Sync,
	Durable_Reopen,
	Child_Exit,
	Launcher_Reinspect,
	Receipt,
}

Operation :: enum u8 {
	Invalid, Init, Begin, Complete, Crash, Lost_Acknowledgement, Cancel,
	Custody_Lost, Expired, Restart, Contain, Observe,
}
Completion :: enum u8 { None, Clean, Failed, Unknown }
Reply :: enum u8 {
	Invalid, Ready, Started, Accepted, Refused, Observed, Recovery, Contained, Failed, Unknown,
}
Phase :: enum u8 { Invalid, Idle, Active, Failed, Refused, Recovery, Received }
Mount_Status :: enum u8 { None, Open, Checked, Detached, Unknown }
Destination :: enum u8 { Absent, Occupied, Moved, Unknown }
Cleanup :: enum u8 { None, Pending, Contained }

// Keep the issued request with the invocation and return it with the outcome,
// including late or failed callbacks. Complete takes observations as values.
Request :: struct {
	attempt: Attempt,
	effect: Effect,
}
Outcome :: struct {
	completion: Completion,
	observed, binding: Evidence,
	explicit_keychain: bool,
}
Input :: struct {
	request: Request,
	outcome: Outcome,
}
Progress :: struct {
	count: u8,
	last, stopped_at: Effect,
	cut: u8,
	custody: bool,
	consumed: u8,
}
Ticket :: struct {
	id: Submission_ID,
	submitted: Evidence,
	validated: bool,
}
Content :: struct {
	app, frozen, zip, image, measured, checksum_revision, cask_revision: Evidence,
	manifest_attempt: Attempt,
	manifest_revision: Evidence,
}
Publication :: struct {
	destination: Destination,
	moves: u8,
	approved_attempt: Attempt,
	approved_destination: Evidence,
	receipt_attempt: Attempt,
}
Mount :: struct {
	status: Mount_Status,
	observed: Evidence,
	detaches: u8,
}
Reconciliation :: struct {
	submission: Effect,
	id: Submission_ID,
	drift: Effect,
}
State :: struct {
	phase: Phase,
	attempt: Attempt,
	progress: Progress,
	content: Content,
	app_result, dmg_result: Ticket,
	mounted: Mount,
	publication: Publication,
	cleanup: Cleanup,
	reconciliation: Reconciliation,
	orig_stage: Evidence,
	orig_install: Attempt,
}
Row :: struct {
	op: Operation,
	input: Input,
	s: State,
	reply: Reply,
	requested: Effect,
}

// Initialize with init and advance with step or complete. Read by value with
// snapshot; callers must not populate the backing row or restore it from disk.
Machine :: struct {
	_current: Row,
}
