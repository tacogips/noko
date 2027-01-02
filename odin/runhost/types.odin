package runhost

// Durable local workflow commands (design.md). runhost composes runstore
// (st), runstate (rs) and flowrun (fr); it owns no second scheduler, journal
// or grant model. The only executable head is the validated journal under
// one live store owner, and a physical start happens only by consuming a
// one-use Right minted from that owner's acknowledged Dispatch commit.

import rp "../runprogress"
import cli "../containercli"
import crun "../containerrun"
import statestephost "../statestep/host"
import fr "../flowrun"
import ms "../modelswitch"
import rs "../runstate"
import st "../runstore"
import tm "../telemetry"
import pxl "../pluginexec/local"
import px "../pluginexec"
import "core:mem"

Operation :: enum u8 {
	Run,
	Status,
	Cancel,
	Resume,
	Model_Inspect,
	Model_Set,
	Continue,
	Reconcile,
}

MAX_MODEL_STEPS :: 128

// Version two views list every unresolved dispatch. Two slots bound the
// scheduler, and the count is checked at the call so truncation fails closed.
MAX_PENDING :: 2

HELP_RECONCILE :: "usage: noko workflow reconcile --store ROOT --run-id ID --revision REV --digest HEAD --operation OP --dispatch-revision N --dispatch-digest HASH --confirm-failure [GRANT]\n" +
	"Fails a paused run opened with --pause-uncertain after the operator decides the one open\n" +
	"dispatch cannot be confirmed. It does not attest remote failure or success and never retries.\n" +
	"Read REV, HEAD, OP, N and HASH from noko workflow status. Digests and OP are 64 lowercase hex digits.\n"

HELP_MODEL_INSPECT :: "usage: noko workflow model inspect --store ROOT --run-id ID\n" +
	"Prints the sealed models, per-step desired and last dispatched model, and the\n" +
	"ordered request history with pending, dispatched, superseded, unchanged or\n" +
	"unused effects. Read-only; works while the run owner is live.\n" +
	"example: noko workflow model inspect --store \"$ROOT\" --run-id 7\n"
HELP_MODEL_SET :: "usage: noko workflow model set --store ROOT --run-id ID --if-revision N --step STEP [--step STEP ...] --model NAME\n" +
	"Requests that future agent dispatches of exactly the named steps use NAME, which must\n" +
	"be the sealed base or the one alternate sealed at run time with --allow-model.\n" +
	"A request grants no launch right and never changes work already dispatched.\n" +
	"seal:    noko workflow run --store \"$ROOT\" --run-id 7 --authorize-launch --claude \"$BIN\" --workdir \"$WD\" --home \"$HOME_DIR\" --model \"$MODEL\" --allow-model \"$OTHER_MODEL\" \"$FILE\"\n" +
	"example: noko workflow model set --store \"$ROOT\" --run-id 7 --if-revision 0 --step review --step revision --model \"$OTHER_MODEL\"\n" +
	"resume:  repeat the same grant with --allow-model on noko workflow resume\n" +
	"\n" +
	"Launch-profile mode (per-step provider and model): replace --model NAME with --profile ID.\n" +
	"usage: noko workflow model set --store ROOT --run-id ID --if-revision N --step STEP [--step STEP ...] --profile ID\n" +
	"IDs are exactly claude (Claude Code, medium), codex (Codex, medium) and agy (Antigravity).\n" +
	"The ID must be in the catalog sealed by the run.\n" +
	"seal:    noko workflow run --store \"$ROOT\" --run-id 7 --authorize-launch --workdir \"$WD\" --default-profile claude --profile claude \"$C\" \"$CH\" --profile codex \"$X\" \"$XH\" --profile agy \"$A\" \"$AS\" \"$FILE\"\n" +
	"         --profile ID EXECUTABLE PRIVATE_ROOT is repeated one to three times with distinct IDs; PRIVATE_ROOT is a\n" +
	"         stable private parent directory (mode 0700, owned by you); each dispatch uses a fresh child of it.\n" +
	"         Codex needs PRIVATE_ROOT inside WD; agy needs an executable named agy and PRIVATE_ROOT disjoint from WD.\n" +
	"         pi-rpc, cursor-acp, kiro-acp, opencode-acp and muse-acp each need --grant-model MODEL right after the triple,\n" +
	"         an empty private WD and a PRIVATE_ROOT disjoint from WD. The grant names the only model; there is no default.\n" +
	"example: noko workflow model set --store \"$ROOT\" --run-id 7 --if-revision 0 --step review --step revision --profile codex\n" +
	"resume:  repeat the entire grant (--authorize-launch --workdir --default-profile and every --profile) on noko workflow resume\n" +
	"         For claude, codex and agy --grant-model is optional on resume: the run keeps its sealed model.\n" +
	"limits:  at most 3 profiles, 64 successful requests and 128 step indices per run; a request applies only to dispatches\n" +
	"         committed after its anchor, never to work already dispatched.\n"

@(private)
HELP_GMAIL_READ_LINE :: "GMAIL_GRANT: --authorize-launch --connector-grant gmail.collect@ACCOUNT or gmail.resume@ACCOUNT\n"
@(private)
HELP_GMAIL_DRAFT_LINE :: "Draft: --authorize-launch --connector-grant gmail.draft_create@ACCOUNT --connector-apply ID --connector-confirm DIGEST\n"
HELP_GMAIL_GRANT :: HELP_GMAIL_READ_LINE +
	"Reads require the exact gmail:reader sign-in and authorize a private checkpoint.\n" +
	"To continue mail collection, start the saved gmail.resume step in a fresh run.\n" +
	HELP_GMAIL_DRAFT_LINE
HELP_SERVICE_GRANT :: "Saved connector steps: --authorize-launch --connector-grant F.OP@ACCOUNT\n" +
	"  For remote changes, preview the saved step with\n" +
	"  noko connector F OP --account ACCOUNT --grant OP --plan --snapshot TOKEN --step STEP [RIGHTS]\n" +
	"  Pass --connector-apply ID --connector-confirm DIGEST on run and resume for reviewed effects.\n" +
	"  Wrike: --connector-create-grant PATH for downloads, or --connector-reader-account NAME --connector-reader-grant OP for correlation.\n" +
	"  Resend: --connector-read-grant PATH for writers or OP for downloads, --connector-create-grant PATH for downloads,\n" +
	"  --connector-paid-send for send and batch, --connector-state-account NAME --connector-state-grant emails.get for update,\n" +
	"  --connector-idempotency-key KEY for reviewed writers, or --connector-headers-grant PATH --connector-body-grant PATH for webhook verification.\n" +
	"  Google Document OCR: --connector-version v1beta3 for beta, --allow-paid for processing,\n" +
	"  --ocr-reader NAME --reader-grant projects.locations.operations.get for an operation reader,\n" +
	"  --storage-account NAME --storage-grant buckets.get --storage-grant objects.get --storage-grant objects.list for batch.\n" +
	"  Docs, Sheets and Drive: --connector-read-grant PATH for file input.\n" +
	"  Drive and Gmail: --connector-create-grant PATH for a file output. Drive replacement also takes --connector-overwrite-grant PATH.\n" +
	"  Gmail: --connector-store-read for digest, --connector-reader-grant message_get or draft_get for the original, and --allow-send for sends.\n" +
	"  Gmail mailbox changes: --connector-target TARGET and exactly one of --allow-modify, --allow-delete or --allow-labels.\n" +
	"  Gmail ingest: --allow-import for import_message or --allow-insert for insert_message.\n" + HELP_SOCIAL_GRANT
HELP_SOCIAL_GRANT :: "  For installed social, video, advertising and analytics effects, preview the saved step with the same --plan --snapshot TOKEN --step STEP syntax.\n" +
	"  Use --connector-related-grant OP@ACCOUNT for each additional operation, --connector-reader-account NAME with --connector-reader-grant OP,\n" +
	"  and repeat --connector-read-grant, --connector-create-grant, --connector-headers-grant or --connector-body-grant for the exact paths.\n" +
	"  Instagram media.list requires a literal login and one of target-account, account-id or accountId. Instagram changes require --connector-yes.\n" +
	"  Use canonical Meta Marketing operation names in saved steps and grants. Run plan.reconcile through the standalone connector.\n" +
	"  Pass --allow-paid and the connector-prefixed confirmations required by the operation. Resume requires the original rights and store.\n"
HELP_RUN    :: "usage: noko workflow run --store ROOT --run-id ID [--pause-uncertain] [--max-steps N] [--deadline-ms N] [GRANT] FILE\n" +
	"       noko workflow run --store ROOT --run-id ID --catalog-snapshot TOKEN [--max-steps N] [--deadline-ms N] GMAIL_GRANT\n" +
	HELP_GMAIL_READ_LINE + HELP_GMAIL_DRAFT_LINE
HELP_STATUS :: "usage: noko workflow status --store ROOT --run-id ID\n"
HELP_CANCEL :: "usage: noko workflow cancel --store ROOT --run-id ID\n"
HELP_RESUME :: "usage: noko workflow resume --store ROOT --run-id ID [GRANT]\n" +
	"For stored Gmail workflows, use the original GMAIL_GRANT. Resume uses the saved snapshot.\n" + HELP_GMAIL_GRANT +
	"For stored service workflows, repeat the original grant and rights using the saved snapshot.\n" + HELP_SERVICE_GRANT
HELP_CONTINUE :: "usage: noko workflow continue --store ROOT --run-id ID --question-id Q --if-revision N --answer true|false GRANT\n" +
	"Answers the pending boolean question of a durable run exactly once, then resumes the run.\n" +
	"Q and N come from the pending_question object of the run, status or resume view.\n" +
	"GRANT is the complete grant that sealed the run, as for noko workflow resume.\n"

BINDING_MAGIC :: "NOKOHST1"
BINDING_MAGIC_V2 :: "NOKOHST2"
BINDING_MAGIC_V3 :: "NOKOHST3"
// NOKOHST4 / BINDING_MAGIC_V4 belong to monitored execution, never to a derived
// child. An unpublished derived child uses exactly this eight-byte magic.
BINDING_MAGIC_DERIVED :: "NOKODRV1"
// Durable review runs use their own versioned marker. Ordinary decoding never
// accepts it, so ordinary resume cannot read a review journal.
BINDING_MAGIC_REVIEW :: "NOKOHSR1"
REVIEW_BINDING_REJECTED :: "review_binding"
BINDING_BYTES :: 232
POLICY_PREFIX :: "noko-local-v1/runhost-1/claude-code/deny-all/no-tools"
// The current generation: agents run at their stated or default level. The
// same length keeps the 129-byte preimage.
POLICY_PREFIX_V2 :: "noko-local-v1/runhost-2/node-access/stated-or-default"
#assert(len(POLICY_PREFIX_V2) == len(POLICY_PREFIX))

// Pure argv result. Strings borrow argv; nothing is opened by parsing.
Request :: struct {
	op:          Operation,
	verb:        string, // "run" | "status" | "cancel" | "resume"
	root:        string,
	run_id:      u64,
	file:        string, // Run only
	max_steps:   u32, // Run only
	deadline_ms: u64, // Run only
	has_grant:   bool,
	grant:       fr.Grant,
	allow_model: string, // Run/Resume: the one authorized alternate model token
	// Continue only. question_id borrows argv; if_revision is shared with
	// Model_Set below.
	question_id: string,
	answer:      bool,
	// Model_Set and Continue. Strings borrow argv.
	if_revision: u32,
	model:       string,
	step_count:  int,
	steps:       [MAX_MODEL_STEPS]string,
	// Launch-profile mode (run/resume grant; model set selection).
	profile_mode:  bool,
	workdir:       string,
	profile_count: int,
	profiles:      [ms.MAX_PROFILES]Profile_Arg,
	catalog:       ms.Catalog,
	profile:       ms.Profile_ID, // Model_Set: --profile ID
	// Run only. Zero value means no stall policy was requested.
	progress:      Progress_Request,
	watch:         rp.Watch_Request,
	watch_grant, watch_trusted: bool,
	// Run and Resume only. Selects the durable window mode (window_admit.odin).
	// Never combined with a progress policy, the version two contract or
	// catalog selection.
	durable_window: bool,
	// Run and Resume only. Zero value means no prompt repair opt-in.
	prompt:        Prompt_Options,
	// Run and resume only. The route selector of command steps.
	commands:      bool,
	command_dir:   string, // borrows argv
	// Run and resume only. The consent of container steps.
	containers:    bool,
	// Run and resume only. The grant of records steps and the catalog route
	// that a routine step uses.
	state:         bool,
	state_grant:   State_Grant,
	links:         statestephost.Route_Link,
	// Run and resume only. The permission of git steps.
	git:           Git_Request,
	// Cancel only, set by pinned_cancel_checked: the plan the caller selected.
	// Nothing is written unless the saved binding is exactly that plan.
	selected:      Maybe(Plan_Pin),
	// Run and resume only. The route selector of plugin steps: the project directory.
	plugins:       bool,
	plugin_dir:    string, // borrows argv
	// Run only: select the version two contract at creation. Never read on reopen.
	pause_uncertain: bool,
	// Reconcile only. Every field is parsed from canonical argv text.
	reconcile:     Reconcile_Args,
	// Run only. The directory of callee definitions (call_tree_darwin.odin).
	workflows:     bool,
	workflow_dir:  string, // borrows argv
	// Catalog selection. Run starts from has_snapshot instead of file. Resume
	// may resupply inputs for a catalog binding. The ID and the values borrow
	// argv or the typed caller for the whole call.
	native: Native_Selectors,
	media_grant: string, // selector borrowed from argv for this request
	has_snapshot:  bool,
	snapshot:      Catalog_Coord,
	inputs:        Input_Set,
	summary:       bool, // Status only: allow the reduced view of a catalog run.
}

// The operator's inspected coordinates. None of them is trusted on its own.
// The store rechecks each against the selected image.
Reconcile_Args :: struct {
	head_revision:     u64,
	head_digest:       st.Digest,
	operation:         rs.Operation_Id,
	dispatch_revision: u64,
	dispatch_digest:   st.Digest,
}

Parse_Kind :: enum u8 {
	Ok,
	Help,
	Usage,
}

parse :: proc(verb: string, tail: []string) -> (Request, Parse_Kind) {
	return parse_request(verb, tail)
}

operation_name :: proc "contextless" (op: Operation) -> string {
	switch op {
	case .Run: return "run"
	case .Status: return "status"
	case .Cancel: return "cancel"
	case .Resume: return "resume"
	case .Model_Inspect: return "model inspect"
	case .Model_Set: return "model set"
	case .Continue: return "continue"
	case .Reconcile: return "reconcile"
	}
	return "run"
}

help_text :: proc "contextless" (op: Operation) -> string {
	switch op {
	case .Run: return HELP_RUN
	case .Status: return HELP_STATUS
	case .Cancel: return HELP_CANCEL
	case .Resume: return HELP_RESUME
	case .Model_Inspect: return HELP_MODEL_INSPECT
	case .Model_Set: return HELP_MODEL_SET
	case .Continue: return HELP_CONTINUE
	case .Reconcile: return HELP_RECONCILE
	}
	return HELP_RUN
}

// One-use launch permission. Minted privately only from an acknowledged
// Dispatch commit by this acquisition; spent before the physical start.
Right :: struct {
	key:               rs.Key,
	owner_token:       u64,
	slot_generation:   u64,
	dispatch_revision: u64,
	spent:             bool,
	present:           bool,
}

// Trusted observation for consume_start, sampled immediately before start.
Start_Observation :: struct {
	live_key:          rs.Key,
	has_live:          bool,
	dispatch_revision: u64,
	owner_ok:          bool,
	has_authority:     bool,
	cancelled:         bool,
	clock_ok:          bool,
	remaining_ok:      bool,
	terminal:          bool,
}

// Captured at issue; never reconstructed authority from a reply's slot.
Envelope :: struct {
	slot_generation:   u64,
	owner_token:       u64,
	key:               rs.Key,
	dispatch_revision: u64,
}

// Live slot view used by matches_reply (value comparison only).
Slot :: struct {
	generation:       u64,
	owner_token:      u64,
	right:            Right,
	reply_outstanding: bool,
	in_use:           bool,
}

View :: struct {
	watch_on: bool,
	watch_nudges, watch_restarts: u32,
	watch_usage: Monitor_Usage,
	identity:        rs.Identity,
	revision:        u64,
	digest:          st.Digest,
	used:            u32,
	highest_attempt: u64,
	has_plan:        bool,
	plan_revision:   [32]u8,
	plan_instance:   [32]u8,
	// Catalog runs only. The verified snapshot token bytes.
	has_snapshot:    bool,
	snapshot:        [CATALOG_SNAPSHOT_MAX]u8,
	snapshot_n:      int,
	active:         [fr.MAX_CONCURRENCY]rs.Active,
	active_count:    int,
	receipts:        [fr.MAX_BUDGET]rs.Receipt,
	receipt_count:   int,
	terminal:        rs.Terminal,
	has_terminal:    bool,
	// Pending durable question (wait.odin). The prompt is copied from the
	// pinned plan so the view outlives the session.
	has_pending:     bool,
	pending_key:     rs.Key,
	pending_revision: u64,
	pending_prompt:  [fr.MAX_QUESTION_PROMPT_BYTES]u8,
	pending_prompt_len: int,
	// The "calls" member of a run with workflow calls (call_view_darwin.odin).
	calls:           [CALLS_JSON_MAX]u8,
	calls_n:         int,
	// Version two only. Version one views never carry these fields.
	// "agentAccess" of the applied plan, empty for a plan without agents.
	agent_access:    [ACCESS_JSON_MAX]u8,
	agent_access_n:  int,
	// The report of a failed command or data step, without its output.
	failures:        [fr.MAX_CONCURRENCY]Command_Failure,
	failure_count:   int,
	v2:              bool,
	paused:          bool,
	pending:         [MAX_PENDING]Pending_View,
	pending_count:   int,
}

COMMAND_METADATA_BYTES :: 192

Command_Failure :: struct {
	key:  rs.Key,
	kind: fr.Node_Kind,
	text: [COMMAND_METADATA_BYTES + 1]u8, // room for the closing brace
	n:    int,
	fanout: bool, // a fan-out refusal; listed under stepFailures for every kind
}

// The workflow named by a call refusal. A validated identifier.
Call_Detail :: struct {
	set:    bool,
	id:     [128]u8,
	id_len: int,
}

// The node and variable NAME behind a secret refusal. Never a value.
Command_Detail :: struct {
	set:      bool,
	node:     [128]u8,
	node_len: int,
	name:     [128]u8,
	name_len: int,
}

// Why the engine side of a container step refused: the node and a static word.
Container_Detail :: struct {
	set:      bool,
	node:     [128]u8,
	node_len: int,
	reason:   string, // static word
}

// One unresolved dispatch with the chain digest of its Dispatch frame, which
// the operator copies into a reconcile command.
Pending_View :: struct {
	item:   rs.Pending,
	digest: st.Digest,
}

Report_Kind :: enum u8 {
	None,
	Error,
	Pending_Cancel,
	View_Report,
	Structural_Report,
	Model_Report,
}

Report :: struct {
	// In-process evidence only. A reopened or ambiguous result never sets it.
	fresh_terminal: bool,
	kind:       Report_Kind,
	code:       [80]u8,
	code_len:   int,
	verb:       string,
	op:         Operation,
	view:       View,
	summary:    st.Summary, // Structural_Report only
	model_json: []u8, // Model_Report only; allocated by the model operation
	model_len:  int,
	has_unknown: bool,
	unknown_id: u64,
	unknown_prev_rev: u64,
	unknown_prev_digest: st.Digest,
	unknown_has_prev: bool,
	unknown_prop_rev: u64,
	unknown_prop_digest: st.Digest,
	unknown_resolution: st.Resolution,
	has_resolution: bool,
	// Reconcile only. True when this command committed the operator failure.
	reconciled: bool,
	// Set with code access_unsupported: the refused node, route and level.
	access:     Access_Detail,
	// Set with codes secret_missing and secret_invalid.
	command:    Command_Detail,
	// Set with code container_unavailable.
	container:  Container_Detail,
	// Set with the call_* codes and a callee refusal.
	call:       Call_Detail,
	// An owner or a descriptor of this run did not close. What was committed
	// and the view stand; a successful exit becomes a failure.
	cleanup_failed: bool,
}

// Named coordinator boundaries a test-only barrier may observe (or, in
// a crash driver, stop at). Production binds no barrier; barriers
// observe committed state and never select an outcome.
Barrier_Point :: enum u8 {
	After_Create,
	After_Reserve,
	After_Dispatch,
	After_Result_Sync,
	After_Receipt_Commit,
	Before_Initial_Receipt,
	After_Park,
	After_Answer,
	// The answer is validated and not yet appended.
	Before_Answer,
}

// Test seam of the container preflight: what the machine answers. A nil member
// asks the machine itself. The strings are allocated from a, as the machine's
// own answers are, and the Session releases them.
Container_Machine :: struct {
	endpoint: proc(ctx: rawptr, a: mem.Allocator) -> (string, cli.Step_Reason),
	target:   proc(ctx: rawptr, want: cli.Step_Select, a: mem.Allocator) -> (cli.Step_Target, cli.Step_Reason),
	// The engine commands of the admission probes and of the removal of leftover
	// containers. Both are handed the platform's ctx, borrowed until the command
	// returns. A probe may also be told to watch the stop; a removal never is.
	command:  crun.Command,
}

// Borrowed effect context. Production binds the native Darwin operations;
// tests inject deterministic clocks, writes and snapshots without selecting
// outcomes at any barrier.
Platform :: struct {
	ctx:        rawptr,
	snapshot:   proc(ctx: rawptr, path: string, a: mem.Allocator) -> fr.Snapshot,
	write:      proc(ctx: rawptr, stream: fr.Stream, data: string) -> bool,
	arm:        proc(ctx: rawptr) -> bool,
	disarm:     proc(ctx: rawptr),
	signalled:  proc(ctx: rawptr) -> bool,
	wait_ms:    proc(ctx: rawptr, ms: u64),
	now_ms:     proc(ctx: rawptr) -> (ms: u64, ok: bool),
	// The raw monotonic reading behind a nil now_ms and behind the CLI sample,
	// zero when it failed. Nil reads the native clock; a test scripts it.
	raw_now:    proc(ctx: rawptr) -> u64,
	boot_uuid:  proc(ctx: rawptr) -> (uuid: [16]u8, ok: bool),
	barrier:    proc(ctx: rawptr, point: Barrier_Point),
	// Launch-only final decision (nil for every CLI path). Called once under the
	// live store owner after both store entries were found absent and the root
	// device and inode are known, immediately before the durable create. False
	// refuses the create with no entry written.
	before_create: proc(ctx: rawptr, device, inode: u64) -> bool,
	// Launch-only: called once right after the host directory was created.
	after_create:  proc(ctx: rawptr),
	// Test seam of plugin_resolve, on the coordinator thread of a session. Nil
	// resolves from the plugin stores.
	resolve_plugin: proc(ctx: rawptr, env: pxl.Env, want: px.Step_Want, target: ^pxl.Step_Target, a: mem.Allocator) -> px.Step_Refusal,
	// Test seam of plugin_prepare, on the coordinator thread. Nil takes the path
	// of the running program; "" is the failure to find it.
	plugin_guard: proc(ctx: rawptr, buf: ^[1100]u8) -> string,
	containers:   Container_Machine,
	public_native: Native_Adapter,
	media: Media_Adapter,
	// Coordinator thread only; the clock callback's copy of this struct never
	// touches it. lifetime: owned by the CLI entry's Trace, which outlives execute; nil when off.
	trace: ^tm.Recorder,
	// Observes every checked release of a session, its store owner and its
	// prompt or family host in a test build; empty otherwise.
	release_probe: st.Release_Probe,
}

report_error :: proc "contextless" (out: ^Report, code: string) {
	out.kind = .Error
	out.code_len = 0
	for i in 0 ..< min(len(code), len(out.code)) {
		out.code[i] = code[i]
		out.code_len += 1
	}
}

report_code :: proc(out: ^Report) -> string {
	if out == nil || out.code_len <= 0 {
		return "internal"
	}
	return string(out.code[:out.code_len])
}
