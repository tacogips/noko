package operator

import catalog "../connectors/catalog"

// Value-only registry of the user operations the built `noko` executable
// ships. Membership means shipped: entries convey no authority, and each
// parser and host keeps its own validation, grants and revision checks.
// No IO, environment, host imports or mutable state. Strings are static.
// The catalog entries derive from the pure clispec table that also drives
// the catalog parser and dispatch; there is no second hand-kept list.

import clispec "../catalog/clispec"

Operation :: enum u8 {
	Cli_Version,
	Workflow_Inspect,
	Workflow_Validate,
	Workflow_Run,
	Workflow_Review_Run,
	Workflow_Serve,
	Workflow_Run_Durable,
	Workflow_Status,
	Session_Status,
	Tui_Status,
	Workflow_Cancel,
	Workflow_Resume,
	Workflow_Model_Inspect,
	Workflow_Model_Set,
	Ai_Run,
	Pdf_Info,
	Pdf_Pages,
	Pdf_Text,
	Pdf_Outline,
	Config_Path,
	Config_Init,
	Config_Show,
	Config_Validate,
	Config_Set,
	Environment_Status,
	Environment_Reload,
	Environment_Session,
	Doctor,
	Work_Register,
	Work_Create,
	Work_Retitle,
	Work_Move,
	Work_Locate,
	Work_Unlocate,
	Work_Status,
	Work_Link,
	Work_Comment,
	Work_Promote,
	Work_List,
	Work_Lanes,
	Work_Show,
	// Workflow catalog verbs in clispec.TABLE order, then its loopback host.
	Catalog_Init,
	Catalog_Import,
	Catalog_Update,
	Catalog_Restore,
	Catalog_Delete,
	Catalog_List,
	Catalog_Versions,
	Catalog_Show,
	Catalog_Export,
	Catalog_Compare,
	Catalog_Receipt,
	Catalog_Inspect,
	Catalog_Validate,
	Catalog_Run,
	Serve_Catalog,
	Knowledge_Create,
	Knowledge_Show,
	Knowledge_Export,
	Knowledge_List,
	Knowledge_Find,
	Knowledge_Edit,
	Knowledge_Attach,
	Knowledge_Read_Attachment,
	Knowledge_Link,
	Knowledge_Related,
	Knowledge_Delete,
	Search,
	// Projected from odin/connectors/catalog; never listed in TABLE.
	Document_Detect,
	Document_Convert,
	// Pinned ordinals: Document_Detect 68, Document_Convert 69, Serve_Runtime 70,
	// Serve_Work 71, Ai_Quota 72, Session_Result 73,
	// Session_Events 74, Session_Diff 75, Workflow_Reconcile 148,
	// Service_Discover 149, Service_Serve 150, Service_Key_List 151. New entries are only ever appended.
	Serve_Runtime,
	Serve_Work,
	// Appended last so the earlier IDs keep their positions (Ai_Quota 72).
	Ai_Quota,
	// Explicit read-only export of one stored root result, appended: ordinal 73.
	Session_Result,
	// Explicit read-only page of confirmed session events, appended: ordinal 74.
	Session_Events,
	// Read-only comparison of two confirmed saved runs, appended last: ordinal 75.
	Session_Diff,
	// Guarded local Git finalization, appended last: Git_Finalize 76, Git_Finalize_Status 77.
	Git_Finalize,
	Git_Finalize_Status,
	// Versioned durable memory in one private store, appended after Git: ordinal 78.
	Memory,
	// Local child reservations, appended last: Workflow_Run_Child 79,
	// Workflow_Resume_Child 80, Workflow_Cancel_Child 81, Session_Family 82.
	Workflow_Run_Child,
	Workflow_Resume_Child,
	Workflow_Cancel_Child,
	Session_Family,
	// Signed local task handover actions and the read of their signing inputs,
	// appended last: ordinals 83 to 90.
	Work_Assign,
	Work_Deliver,
	Work_Reject,
	Work_Retry,
	Work_Supersede,
	Work_Accept,
	Work_Reopen,
	Work_Handover_Show,
	// Offline local event ledger, appended after the handover reads: ordinals 91 to 95.
	Events_Init,
	Events_Receive,
	Events_Replay,
	Events_Deliver,
	Events_Ack,
	// Derived run from a settled one, appended after the event ledger leaves:
	// ordinal 96. The rerun feature first drafted 76; its entries now follow.
	Workflow_Rerun,
	// Read-only lineage report of a derived run, appended last: ordinal 97.
	Session_Lineage,
	// Local topic policy control and activity, appended after the lineage report: ordinal 98.
	Topic,
	// Generation-controlled local serving for a trusted parent, appended after the topic entry: ordinal 99.
	Serve_Generation,
	// One-shot occurrence inspection and acceptance, appended after generation serving: ordinal 100.
	Events_Occurrence,
	// Installed loopback hosts and local continuation, appended after occurrence: ordinals 101 to 107.
	Serve_Session_Diff,
	Serve_Runtime_Events,
	Serve_Runtime_Models,
	Serve_Control_Cancel,
	Serve_Control_Resume,
	Serve_Control_Continue,
	Workflow_Continue,
	// Managed loopback grants and their hosts: ordinals 108 to 112.
	Service_Key_Issue,
	Service_Key_Inspect,
	Service_Key_Revoke,
	Serve_Managed_Catalog,
	Serve_Managed_Runtime,
	// Local specialist delegation, appended last: Specialist 113, Drone 114.
	Specialist,
	Drone,
	// Bounded offline worker placement, appended last: Worker_Classify 115 through Worker_Inspect 118.
	Worker_Classify,
	Worker_Resume,
	Worker_Cancel,
	Worker_Inspect,
	// Local object storage verbs, appended last in the order of the storagecli
	// verb table: Storage_Put 119 through Storage_Delete 123.
	Storage_Put,
	Storage_Get,
	Storage_Head,
	Storage_List,
	Storage_Delete,
	// Operator reconciliation of one uncertain bound event, appended: ordinal 124.
	Events_Reconcile,
	// Verified local hook intake, appended: ordinal 125.
	Hook_Intake,
	// Explicit persistent search index, appended: ordinals 126 to 129.
	// Plain `noko search` stays disposable. Only rebuild and sync write.
	Search_Index_Rebuild,
	Search_Index_Sync,
	Search_Index_Status,
	Search_Index_Query,
	// Local routine registry, appended last: ordinals 130 to 138.
	Routine_Create,
	Routine_Inspect,
	Routine_List,
	Routine_Disable,
	Routine_Set_Status,
	Routine_Set_Overlap_Policy,
	Routine_Complete,
	Routine_Delete,
	Serve_Routine,
	// Typed local work deliverables, appended after routine serving: ordinals 139 to 141.
	Work_Deliverable_Record,
	Work_Deliverable_List,
	Work_Deliverable_Verify,
	// Work hierarchy and prerequisite actions, appended after deliverables: ordinals 142 to 147.
	Work_Tree,
	Work_Dependencies,
	Work_Unlink,
	Work_Depend,
	Work_Undepend,
	Work_Unblock,
	// Manual reconcile of one uncertain dispatch, appended: ordinal 148.
	Workflow_Reconcile,
	// Local service catalog commands at ordinals 149 and 150.
	Service_Discover,
	Service_Serve,
	Service_Key_List,
	Serve_Client_Enroll,
	Serve_Client_Save,
	Serve_Client_List,
	Serve_Client_Show,
	Serve_Client_Use,
	Serve_Client_Remove,
	Serve_Client_Status,
	Connector, // shared by every connector row; Entry.index identifies its position
}

Group :: enum u8 {
	General,
	Workflow,
	Durable,
	Agent,
	Pdf,
	Local,
	Work,
	Catalog,
	Knowledge,
	Search,
	Document,
	Runtime,
	Work_Service,
	Quota,
	Export,
	History,
	Compare,
	Git_Final,
	Memory,
	Family,
	Handover,
	Events,
	Derive,
	Lineage,
	Topic,
	Generation,
	Serve_Compare,
	Serve_Read,
	Serve_Control,
	Continue,
	Managed,
	Delegation,
	Worker,
	Storage,
	Hook,
	Search_Index,
	Routine,
	Service,
	Connector,
}

Effect :: enum u8 {
	Reads_Local,
	Reads_Store,
	Writes_Store,
	Launches,
	Listens,
	Reads_Profile,
	Writes_Profile,
	Network, // sends bounded HTTP exchanges to explicitly granted endpoints
}
Effects :: bit_set[Effect;u8]

Grant :: enum u8 {
	None,
	Launch,
	Store_Write,
	Store_Launch,
	Loopback,
	Profile_Write,
	Read_Directory,
	Loopback_Write,
	Loopback_Store_Launch,
	// A read of one private directory that still needs a grant frame on an inherited descriptor.
	Store_Read,
	Connector_Operation, // exact capability in Entry.grant_text
}

Result :: enum u8 {
	Line,
	Report,
	Json,
	Snapshot,
	Stream,
	Text,
}

Entry :: struct {
	op:        Operation,
	index:     int, // position in discovery, independent of the operation kind
	id:        string, // qualified, stable, independent of label and order
	group:     Group,
	label:     string,
	syntax:    string,
	example:   string,
	example2:  string, // optional second example, empty when absent
	effect:    Effects,
	effect_in: string,
	grant:     Grant,
	grant_text: string, // exact operation grant for a connector
	condition: string,
	offline:   string,
	limit:     string,
	result:    Result,
}

ID_PREFIX :: "noko."

// Root help render buffer capacity in bytes.
ROOT_BUF_CAP :: 131072

@(private, rodata)
GROUP_TITLES := [Group]string {
	.General  = "general",
	.Workflow = "local workflows",
	.Durable  = "durable runs and sessions",
	.Agent    = "agent turns",
	.Pdf      = "local PDF files",
	.Local    = "local profiles and readiness (this process only; no daemon contacted)",
	.Work     = "local work board",
	.Catalog  = "local workflow catalog (explicit private directories; offline, no provider)",
	.Knowledge = "local user notes (one private store directory; no chat, system, index or remote access)",
	.Search   = "local search (committed stores you name; no network, no writes)",
	.Document = "local documents (read-only, untrusted output; explicit read authorization)",
	.Runtime  = "local workflow runtime (one loopback GraphQL read of one saved run; no launch, no write)",
	.Work_Service ="local work list over loopback GraphQL",
	.Quota    = "offline quota inspection (one response on stdin; no provider, no model start)",
	.Export   ="explicit stored result export (one private store; writes only stdout)",
	.History = "confirmed session history (read-only event pages from a private store; no launch, no write)",
	.Compare  = "local session comparison (two saved runs, read-only, one shared store lock; no launch, no write)",
	.Git_Final = "local Git finalization (one explicit request, one private local repository, one fixed branch update)",
	.Memory   = "versioned durable memory (one private store directory; offline, no provider, only an explicit gc --apply deletes unreachable blobs)",
	.Family = "local child reservations (one parent call of one child under one private journal; no agent, no provider)",
	.Handover = "local task handover (signed by caller-held keys; the CLI never sees a private key)",
	.Events  = "local event ledger (one explicit private store; offline, explicit requests only, no schedule, network or run state)",
	.Derive  = "derived reruns (one settled run in a private store becomes a new linked run; the source is never changed)",
	.Lineage  = "derived run lineage (read-only report of a saved derived run; no launch, no write)",
	.Topic    = "local topic policy (one private store directory, one MainBot; offline, no provider, never launches)",
	.Generation ="generation-controlled local serving (one trusted parent over private pipes; read-only, no write route)",
	.Serve_Compare = "local session comparison host (one loopback GraphQL read of two saved runs; no launch, no write)",
	.Serve_Read = "local session read hosts (one loopback GraphQL event page or model read of one saved run; no launch, no write)",
	.Serve_Control = "local workflow control hosts (one loopback GraphQL mutation of one saved run; each verb needs its own consent)",
	.Continue = "local answer and resume (one parked question of one saved run; the answer is consumed once)",
	.Managed = "managed loopback grants (expiring, revocable; local only)",
	.Delegation = "local specialist delegation (one board and one topic policy directory, offline, no provider, never launches)",
	.Worker   = "offline worker placement (private local batches and enrolled loopback peers; native header classification with no provider)",
	.Storage  = "local object storage (one private directory and one grant descriptor per process; no server, no credentials, live S3 stays off)",
	.Hook     = "verified local hook intake (one request on literal loopback into one private event ledger; no outbound call, no delivery, no schedule)",
	.Search_Index = "local persistent search index (one explicit private index directory; derived, rebuildable, no network, no provider)",
	.Routine  = "local routine registry (records intent; active routines fire only under noko events serve --routine-store)",
	.Service  = "local service catalog (read-only declarations and availability; never launches or writes)",
	.Connector = "Connector operations (explicit account and exact operation grant)",
}

// Shared fields of the storage entries. The argv text equals the storagecli help lines.
@(private)
STORAGE_ARGV :: "--dir-fd N --grant-fd N --attempt N --owner N --generation N --bucket B"
@(private)
STORAGE_AUTH :: "private DIR on --dir-fd and one grant frame on --grant-fd, both inherited descriptors 3 to 255; the grant binds directory, owner, generation, bucket, prefix, verbs, byte ceiling and deadline; end of stream or expiry revokes"
@(private)
STORAGE_LOCAL :: "; one local operation per process, live S3 stays off"

// Shared catalog fields. CAT is defined once in the index key.
@(private)
CAT_OFFLINE :: "itself; noko workflow catalog --help"

// Shared fields of the work entries. Edits need the explicit EDIT options.
@(private)
WORK_EDIT_AUTH :: "private DIR; EDIT grant naming this exact operation and the current store VERSION"
@(private)
WORK_READ_AUTH :: "private DIR; read only, no grant"
@(private)
WORK_EDIT_EFFECT :: "one atomic edit of board.img in DIR; unchanged repeats keep the version"
@(private)
WORK_EDIT_OFFLINE :: "noko work list --store DIR --topic TOPIC; noko work ACTION --help"

// Shared text of the durable run and resume entries, extended by window.odin.
@(private)
RUN_DURABLE_SYNTAX :: "noko workflow run --store ROOT --run-id N [GRANT [--allow-model NAME] | PGRANT] (FILE | --catalog-snapshot AUTHORITY/ID/SEQ" + CATALOG_INPUT_SYNTAX + ")"
// Inputs resupplied to a catalog start or a catalog resume.
@(private)
CATALOG_INPUT_SYNTAX :: " [--param K=V ...] [--allow-dependency ID ...]"
@(private)
RUN_DURABLE_CONDITION :: "private ROOT; GRANT (one distinct --allow-model needs an explicit base) or PGRANT, never both; the grant seals what later steps may use"
@(private)
RESUME_SYNTAX :: "noko workflow resume --store ROOT --run-id N [GRANT [--allow-model NAME] | PGRANT]"
@(private)
RESUME_CONDITION :: "private ROOT; repeat the entire matching GRANT or PGRANT to launch"
@(private)
DURABLE_LIMIT :: "run id N is a positive decimal"

group_title :: proc "contextless" (g: Group) -> string {
	return GROUP_TITLES[g]
}

@(private, rodata)
TABLE := #partial [Operation]Entry {
	.Cli_Version = {
		op = .Cli_Version, id = "noko.cli.version", group = .General, label = "print the build version",
		syntax = "noko --version | noko version [--output text|json]", example = "noko version --output json",
		effect = {}, effect_in = "prints the build version", grant = .None, condition = "none",
		offline = "itself; noko version --help", limit = "no operands", result = .Line,
	},
	.Workflow_Inspect = {
		op = .Workflow_Inspect, id = "noko.workflow.inspect", group = .Workflow, label = "preview a workflow topology",
		syntax = "noko workflow inspect [--check-agent] [--file] FILE", example = `noko workflow inspect "$FILE"`,
		effect = {.Reads_Local}, effect_in = "reads FILE", grant = .None, condition = "none",
		offline = "itself", limit = "one local file", result = .Report,
	},
	.Workflow_Validate = {
		op = .Workflow_Validate, id = "noko.workflow.validate", group = .Workflow, label = "report admission digests",
		syntax = "noko workflow validate [--check-agent] --file FILE", example = `noko workflow validate --file "$FILE"`,
		effect = {.Reads_Local}, effect_in = "reads FILE, never launches", grant = .None, condition = "none",
		offline = "itself; noko workflow validate --help", limit = "one local file", result = .Line,
	},
	.Workflow_Run = {
		op = .Workflow_Run, id = "noko.workflow.run", group = .Workflow, label = "run a workflow once, bounded",
		syntax = "noko workflow run [GRANT] [--file] FILE", example = `noko workflow run GRANT "$FILE"`,
		effect = {.Reads_Local, .Launches}, effect_in = "reads FILE, launches agent steps", grant = .Launch, condition = "GRANT for agent steps; HTTP providers: noko workflow run --http --help",
		offline = `noko workflow validate --file "$FILE"; noko workflow run --help`, limit = "bounded steps and deadline", result = .Report,
	},
	.Workflow_Review_Run = {
		op = .Workflow_Review_Run, id = "noko.workflow.review-run", group = .Workflow, label = "run a review workflow through a driver",
		syntax = "noko workflow review-run --verify V --review R --repair P --accept A --authorize-launch --review-driver ABS --workdir ABS --home ABS [--max-steps N] [--deadline-ms MS] [--param K=V ...] [--allow-dependency ID ...] FILE",
		example = `noko workflow review-run --verify v --review r --repair p --accept a --authorize-launch --review-driver "$DRIVER" --workdir "$WORK" --home "$HOME_DIR" "$FILE"`,
		effect = {.Reads_Local, .Launches}, effect_in = "launches the review driver", grant = .Launch, condition = "--authorize-launch and absolute driver, workdir and home",
		offline = `noko workflow validate --file "$FILE"; noko workflow review-run --help`, limit = "bounded steps and deadline", result = .Report,
	},
	.Workflow_Serve = {
		op = .Workflow_Serve, id = "noko.workflow.serve", group = .Workflow, label = "serve a read-only loopback GraphQL view",
		syntax = "noko workflow serve [--once] [--check-agent] [--file] FILE", example = `noko workflow serve --once "$FILE"`,
		effect = {.Reads_Local, .Listens}, effect_in = "binds loopback and serves one immutable graph", grant = .Loopback, condition = "launcher secret on stdin, bearer on each request",
		offline = `noko workflow inspect "$FILE"; noko workflow serve --help`, limit = "one local graph, read-only", result = .Stream,
	},
	.Workflow_Run_Durable = {
		op = .Workflow_Run_Durable, id = "noko.workflow.run.durable", group = .Durable, label = "run with durable saved state",
		syntax = RUN_DURABLE_SYNTAX,
		example = `noko workflow run --store "$ROOT" --run-id 7 GRANT "$FILE"`,
		example2 = `noko workflow run --store "$ROOT" --run-id 7 --authorize-launch --workdir "$WORK" --default-profile claude --profile claude "$CLAUDE" "$PRIVATE" "$FILE"`,
		effect = {.Reads_Local, .Writes_Store, .Launches}, effect_in = "creates store state, launches agent steps", grant = .Store_Launch, condition = RUN_DURABLE_CONDITION,
		offline = `noko workflow validate --file "$FILE"; noko workflow run --help`, limit = DURABLE_LIMIT, result = .Report,
	},
	.Workflow_Status = {
		op = .Workflow_Status, id = "noko.workflow.status", group = .Durable, label = "read a saved run status",
		syntax = "noko workflow status --store ROOT --run-id N", example = `noko workflow status --store "$ROOT" --run-id 7`,
		effect = {.Reads_Store}, effect_in = "reads the store", grant = .None, condition = "private ROOT",
		offline = "itself", limit = "run id N is a positive decimal", result = .Json,
	},
	.Session_Status = {
		op = .Session_Status, id = "noko.session.status", group = .Durable, label = "read a confirmed session receipt",
		syntax = "noko session status N --store ROOT [--output json]", example = `noko session status 7 --store "$ROOT" --output json`,
		effect = {.Reads_Store}, effect_in = "reads the store", grant = .None, condition = "private ROOT",
		offline = "itself", limit = "run id N is a positive decimal", result = .Json,
	},
	.Tui_Status = {
		op = .Tui_Status, id = "noko.tui.status", group = .Durable, label = "view a saved run in the terminal",
		syntax = "noko tui --store ROOT --run-id N", example = `noko tui --store "$ROOT" --run-id 7 > "$SNAPSHOT"`,
		effect = {.Reads_Store}, effect_in = "reads the store; interactive view on a terminal", grant = .None, condition = "private ROOT",
		offline = "redirect stdout for a plain snapshot; noko tui --help", limit = "run id N is a positive decimal", result = .Snapshot,
	},
	.Workflow_Cancel = {
		op = .Workflow_Cancel, id = "noko.workflow.cancel", group = .Durable, label = "request cancellation of a saved run",
		syntax = "noko workflow cancel --store ROOT --run-id N", example = `noko workflow cancel --store "$ROOT" --run-id 7`,
		effect = {.Reads_Store, .Writes_Store}, effect_in = "records the request in the store", grant = .Store_Write, condition = "private ROOT",
		offline = `noko workflow status --store "$ROOT" --run-id 7; noko workflow cancel --help`, limit = "run id N is a positive decimal", result = .Json,
	},
	.Workflow_Resume = {
		op = .Workflow_Resume, id = "noko.workflow.resume", group = .Durable, label = "continue saved work",
		syntax = RESUME_SYNTAX,
		example = `noko workflow resume --store "$ROOT" --run-id 7 GRANT`,
		example2 = `noko workflow resume --store "$ROOT" --run-id 7 --authorize-launch --workdir "$WORK" --default-profile claude --profile claude "$CLAUDE" "$PRIVATE"`,
		effect = {.Reads_Store, .Writes_Store, .Launches}, effect_in = "may write the store and launch agent steps in a new process; same run, journal and prior outputs", grant = .Store_Launch, condition = RESUME_CONDITION,
		offline = `noko workflow status --store "$ROOT" --run-id 7; noko workflow resume --help`, limit = DURABLE_LIMIT, result = .Report,
	},
	.Workflow_Model_Inspect = {
		op = .Workflow_Model_Inspect, id = "noko.workflow.model.inspect", group = .Durable, label = "read sealed models or profiles, desired versus last dispatched, and history",
		syntax = "noko workflow model inspect --store ROOT --run-id N", example = `noko workflow model inspect --store "$ROOT" --run-id 7`,
		effect = {.Reads_Store}, effect_in = "reads the store; works while a run owner is live", grant = .None, condition = "private ROOT",
		offline = "itself", limit = "run id N is a positive decimal", result = .Json,
	},
	.Workflow_Model_Set = {
		op = .Workflow_Model_Set, id = "noko.workflow.model.set", group = .Durable, label = "record a future per-step model or launch-profile choice",
		syntax = "noko workflow model set --store ROOT --run-id N --if-revision R --step STEP [--step STEP] (--model NAME | --profile ID)",
		example = `noko workflow model set --store "$ROOT" --run-id 7 --if-revision 0 --step review --model "$MODEL"`,
		example2 = `noko workflow model set --store "$ROOT" --run-id 7 --if-revision 0 --step review --step revision --profile codex`,
		effect = {.Reads_Store, .Writes_Store}, effect_in = "records one atomic choice for future steps, never launches or changes dispatched work", grant = .Store_Write, condition = "private ROOT; current revision R; --model needs a sealed model, --profile ID needs a profile sealed by the run",
		offline = `noko workflow model inspect --store "$ROOT" --run-id 7; noko workflow model set --help`, limit = "each --step distinct", result = .Json,
	},
	.Ai_Run = {
		op = .Ai_Run, id = "noko.ai.run", group = .Agent, label = "run one authorized agent turn",
		syntax = "noko ai run --authorize-launch --claude ABS --workdir ABS --home ABS [--model NAME] --prompt-stdin | noko ai run --authorize-launch --protocol PROFILE --grant-launcher PROFILE --executable ABS --workdir ABS --scratch-root ABS --model ID --grant-model ID --prompt-stdin | noko ai run --authorize-launch --http PROVIDER --grant-provider PROVIDER --model ID --grant-model ID --endpoint BASE --grant-endpoint BASE --credential-fd FD [--revoke-fd FD] --prompt-stdin",
		example = `noko ai run --authorize-launch --claude "$CLAUDE" --workdir "$WORK" --home "$HOME_DIR" --prompt-stdin < "$PROMPT"`,
		example2 = `noko ai run --authorize-launch --codex "$CODEX" --workdir "$WORK" --home "$WORK/empty-home" --model "$MODEL" --trusted-profile --prompt-stdin < "$PROMPT"`,
		effect = {.Launches, .Network}, effect_in = "launches one agent turn or, for --http, sends one request to the one granted endpoint; reads the prompt on stdin", grant = .Launch, condition = "GRANT with absolute paths; PROFILE is pi-rpc, cursor-acp, kiro-acp, opencode-acp or muse-acp with its own launcher and model grant; PROVIDER is cursor-api, openai, anthropic, gemini or openrouter with its own exact provider, model and endpoint grant and a private credential pipe (a public base sends over the internet); trust conditions in noko ai run --help",
		offline = "noko ai run --help", limit = "one prompt on stdin", result = .Text,
	},
	.Pdf_Info = {
		op = .Pdf_Info, id = "noko.pdf.info", group = .Pdf, label = "read PDF metadata",
		syntax = "noko pdf info FILE", example = `noko pdf info "$FILE"`,
		effect = {.Reads_Local}, effect_in = "reads FILE", grant = .None, condition = "none",
		offline = "itself", limit = "64 MiB file", result = .Json,
	},
	.Pdf_Pages = {
		op = .Pdf_Pages, id = "noko.pdf.pages", group = .Pdf, label = "read PDF page geometry",
		syntax = "noko pdf pages [--pages SPEC] FILE", example = `noko pdf pages --pages 1,3-5 "$FILE"`,
		effect = {.Reads_Local}, effect_in = "reads FILE", grant = .None, condition = "none",
		offline = "itself", limit = "64 MiB file", result = .Json,
	},
	.Pdf_Text = {
		op = .Pdf_Text, id = "noko.pdf.text", group = .Pdf, label = "extract PDF text",
		syntax = "noko pdf text [--pages SPEC] [--max-text-bytes N] FILE", example = `noko pdf text --pages 1-2 "$FILE"`,
		effect = {.Reads_Local}, effect_in = "reads FILE", grant = .None, condition = "none",
		offline = "itself", limit = "64 MiB file", result = .Text,
	},
	.Pdf_Outline = {
		op = .Pdf_Outline, id = "noko.pdf.outline", group = .Pdf, label = "read PDF outline",
		syntax = "noko pdf outline FILE", example = `noko pdf outline "$FILE"`,
		effect = {.Reads_Local}, effect_in = "reads FILE", grant = .None, condition = "none",
		offline = "itself", limit = "64 MiB file", result = .Json,
	},
	.Config_Path = {
		op = .Config_Path, id = "noko.config.path", group = .Local, label = "report a profile settings path",
		syntax = "noko config path --profile-dir PROFILES --profile NAME [--output text|json]",
		example = `noko config path --profile-dir "$PROFILES" --profile dev`,
		effect = {}, effect_in = "prints the path, never opens it", grant = .None, condition = "none",
		offline = "itself; noko config --help", limit = "absolute PROFILES, NAME [a-z][a-z0-9_-]{0,31}", result = .Report,
	},
	.Config_Init = {
		op = .Config_Init, id = "noko.config.init", group = .Local, label = "create a private profile with revision 1 settings",
		syntax = "noko config init --profile-dir PROFILES --profile NAME [--output text|json]",
		example = `noko config init --profile-dir "$PROFILES" --profile dev`,
		effect = {.Writes_Profile}, effect_in = "creates PROFILES/NAME and its settings file, owner-only", grant = .Profile_Write, condition = "existing private (0700) PROFILES; fails if the profile exists",
		offline = `noko config validate --profile-dir "$PROFILES" --profile dev; noko config --help`, limit = "one profile, one writer", result = .Report,
	},
	.Config_Show = {
		op = .Config_Show, id = "noko.config.show", group = .Local, label = "show stored or effective settings",
		syntax = "noko config show [--effective] --profile-dir PROFILES --profile NAME [--output text|json]",
		example = `noko config show --effective --profile-dir "$PROFILES" --profile dev --output json`,
		effect = {.Reads_Profile}, effect_in = "reads the profile settings, never creates them", grant = .None, condition = "none",
		offline = "itself; noko config --help", limit = "small settings file; known keys only", result = .Report,
	},
	.Config_Validate = {
		op = .Config_Validate, id = "noko.config.validate", group = .Local, label = "report profile presence, validity and reason",
		syntax = "noko config validate --profile-dir PROFILES --profile NAME [--output text|json]",
		example = `noko config validate --profile-dir "$PROFILES" --profile dev`,
		effect = {.Reads_Profile}, effect_in = "reads the profile settings, never creates them", grant = .None, condition = "none",
		offline = "itself; noko config --help", limit = "exit 1 when missing or invalid", result = .Report,
	},
	.Config_Set = {
		op = .Config_Set, id = "noko.config.set", group = .Local, label = "change run_store or artifact_root at an expected revision",
		syntax = "noko config set KEY VALUE --expected-revision R --profile-dir PROFILES --profile NAME [--output text|json]",
		example = `noko config set run_store runs --expected-revision 1 --profile-dir "$PROFILES" --profile dev`,
		effect = {.Reads_Profile, .Writes_Profile}, effect_in = "atomically replaces the settings file at revision R+1", grant = .Profile_Write, condition = "R is the current revision, else exit 3; VALUE a lowercase leaf name inside the profile directory",
		offline = `noko config show --profile-dir "$PROFILES" --profile dev; noko config --help`, limit = "keys run_store and artifact_root only", result = .Report,
	},
	.Environment_Status = {
		op = .Environment_Status, id = "noko.environment.status", group = .Local, label = "report the admitted local settings revision",
		syntax = "noko environment status --profile-dir PROFILES --profile NAME [--output text|json]",
		example = `noko environment status --profile-dir "$PROFILES" --profile dev`,
		effect = {.Reads_Profile}, effect_in = "reads the profile settings in this process; no daemon contacted", grant = .None, condition = "none",
		offline = "itself; noko environment --help", limit = "local scope only, not live service state", result = .Report,
	},
	.Environment_Reload = {
		op = .Environment_Reload, id = "noko.environment.reload", group = .Local, label = "reread settings in this process only",
		syntax = "noko environment reload --profile-dir PROFILES --profile NAME [--output text|json]",
		example = `noko environment reload --profile-dir "$PROFILES" --profile dev`,
		effect = {.Reads_Profile}, effect_in = "rereads settings in this process; no daemon is reloaded", grant = .None, condition = "none",
		offline = `noko config validate --profile-dir "$PROFILES" --profile dev; noko environment --help`, limit = "revision is monotonic", result = .Report,
	},
	.Environment_Session = {
		op = .Environment_Session, id = "noko.environment.session", group = .Local, label = "read a session receipt from the profile run store",
		syntax = "noko environment session N --profile-dir PROFILES --profile NAME [--output text|json]",
		example = `noko environment session 7 --profile-dir "$PROFILES" --profile dev --output json`,
		effect = {.Reads_Profile, .Reads_Store}, effect_in = "reads settings, then the configured run store read-only", grant = .None, condition = "configured private run store",
		offline = `noko doctor --profile-dir "$PROFILES" --profile dev; noko environment --help`, limit = "run id N is a positive decimal", result = .Report,
	},
	.Doctor = {
		op = .Doctor, id = "noko.doctor", group = .Local, label = "report offline readiness of profile, stores and platform",
		syntax = "noko doctor --profile-dir PROFILES --profile NAME [--output text|json]",
		example = `noko doctor --profile-dir "$PROFILES" --profile dev`,
		effect = {.Reads_Profile}, effect_in = "file metadata only; runs no program, no network, no credentials", grant = .None, condition = "none",
		offline = "itself; noko doctor --help", limit = "exit 0 ready, 1 not ready", result = .Report,
	},
	.Work_Register = {
		op = .Work_Register, id = "noko.work.register", group = .Work, label = "register a topic without an anchor",
		syntax = "noko work register EDIT",
		example = `noko work register --store "$DIR" --topic topic:demo --profile local --target local --operation noko.work.register --write --expected 0`,
		effect = {.Reads_Store, .Writes_Store}, effect_in = WORK_EDIT_EFFECT, grant = .Store_Write, condition = WORK_EDIT_AUTH,
		offline = WORK_EDIT_OFFLINE, limit = "4096 topics", result = .Report,
	},
	.Work_Create = {
		op = .Work_Create, id = "noko.work.create", group = .Work, label = "create a folder, project or task",
		syntax = "noko work create EDIT KIND TITLE [PARENT]",
		example = `noko work create --store "$DIR" --topic topic:demo --profile local --target local --operation noko.work.create --write --expected 1 project "Ship the board"`,
		effect = {.Reads_Store, .Writes_Store}, effect_in = WORK_EDIT_EFFECT, grant = .Store_Write, condition = WORK_EDIT_AUTH,
		offline = WORK_EDIT_OFFLINE, limit = "KIND folder|project|task; TITLE 1-4096 bytes; 4096 rows", result = .Report,
	},
	.Work_Retitle = {
		op = .Work_Retitle, id = "noko.work.retitle", group = .Work, label = "replace an item title",
		syntax = "noko work retitle EDIT TASK TITLE",
		example = `noko work retitle --store "$DIR" --topic topic:demo --profile local --target local --operation noko.work.retitle --write --expected 2 2 "Ship the board v1"`,
		effect = {.Reads_Store, .Writes_Store}, effect_in = WORK_EDIT_EFFECT, grant = .Store_Write, condition = WORK_EDIT_AUTH,
		offline = WORK_EDIT_OFFLINE, limit = "TITLE 1-4096 bytes", result = .Report,
	},
	.Work_Move = {
		op = .Work_Move, id = "noko.work.move", group = .Work, label = "replace or remove the primary placement",
		syntax = "noko work move EDIT TASK PARENT|none",
		example = `noko work move --store "$DIR" --topic topic:demo --profile local --target local --operation noko.work.move --write --expected 3 3 2`,
		effect = {.Reads_Store, .Writes_Store}, effect_in = WORK_EDIT_EFFECT, grant = .Store_Write, condition = WORK_EDIT_AUTH,
		offline = WORK_EDIT_OFFLINE, limit = "20 placements per item; no cycles", result = .Report,
	},
	.Work_Locate = {
		op = .Work_Locate, id = "noko.work.locate", group = .Work, label = "add a placement",
		syntax = "noko work locate EDIT TASK PARENT",
		example = `noko work locate --store "$DIR" --topic topic:demo --profile local --target local --operation noko.work.locate --write --expected 4 3 1`,
		effect = {.Reads_Store, .Writes_Store}, effect_in = WORK_EDIT_EFFECT, grant = .Store_Write, condition = WORK_EDIT_AUTH,
		offline = WORK_EDIT_OFFLINE, limit = "20 placements per item; no cycles", result = .Report,
	},
	.Work_Unlocate = {
		op = .Work_Unlocate, id = "noko.work.unlocate", group = .Work, label = "remove a placement",
		syntax = "noko work unlocate EDIT TASK PARENT",
		example = `noko work unlocate --store "$DIR" --topic topic:demo --profile local --target local --operation noko.work.unlocate --write --expected 5 3 1`,
		effect = {.Reads_Store, .Writes_Store}, effect_in = WORK_EDIT_EFFECT, grant = .Store_Write, condition = WORK_EDIT_AUTH,
		offline = WORK_EDIT_OFFLINE, limit = "the placement must exist", result = .Report,
	},
	.Work_Status = {
		op = .Work_Status, id = "noko.work.status", group = .Work, label = "move an item through the status policy",
		syntax = "noko work status EDIT TASK STATUS REVISION",
		example = `noko work status --store "$DIR" --topic topic:demo --profile local --target local --operation noko.work.status --write --expected 6 3 todo 0`,
		effect = {.Reads_Store, .Writes_Store}, effect_in = WORK_EDIT_EFFECT, grant = .Store_Write, condition = WORK_EDIT_AUTH,
		offline = WORK_EDIT_OFFLINE, limit = "REVISION is the item revision from a read; review lanes stay fenced", result = .Report,
	},
	.Work_Link = {
		op = .Work_Link, id = "noko.work.link", group = .Work, label = "add a directed link",
		syntax = "noko work link EDIT FROM TO",
		example = `noko work link --store "$DIR" --topic topic:demo --profile local --target local --operation noko.work.link --write --expected 7 3 2`,
		effect = {.Reads_Store, .Writes_Store}, effect_in = WORK_EDIT_EFFECT, grant = .Store_Write, condition = WORK_EDIT_AUTH,
		offline = WORK_EDIT_OFFLINE, limit = "no self, duplicate, cyclic or cross-topic link", result = .Report,
	},
	.Work_Comment = {
		op = .Work_Comment, id = "noko.work.comment", group = .Work, label = "append a comment",
		syntax = "noko work comment EDIT TASK BODY [REPLY]",
		example = `noko work comment --store "$DIR" --topic topic:demo --profile local --target local --operation noko.work.comment --write --expected 8 3 "Split the docs work out"`,
		effect = {.Reads_Store, .Writes_Store}, effect_in = WORK_EDIT_EFFECT, grant = .Store_Write, condition = WORK_EDIT_AUTH,
		offline = WORK_EDIT_OFFLINE, limit = "BODY 1-4096 bytes; REPLY a comment of the same item", result = .Report,
	},
	.Work_Promote = {
		op = .Work_Promote, id = "noko.work.promote", group = .Work, label = "promote a comment to a backlog child",
		syntax = "noko work promote EDIT TASK COMMENT",
		example = `noko work promote --store "$DIR" --topic topic:demo --profile local --target local --operation noko.work.promote --write --expected 9 3 1`,
		effect = {.Reads_Store, .Writes_Store}, effect_in = WORK_EDIT_EFFECT, grant = .Store_Write, condition = WORK_EDIT_AUTH,
		offline = WORK_EDIT_OFFLINE, limit = "each comment promotes once", result = .Report,
	},
	.Work_List = {
		op = .Work_List, id = "noko.work.list", group = .Work, label = "list a topic in ID order with its anchor",
		syntax = "noko work list READ",
		example = `noko work list --store "$DIR" --topic topic:demo --json`,
		effect = {.Reads_Store}, effect_in = "reads board.img; never creates, locks or repairs", grant = .None, condition = WORK_READ_AUTH,
		offline = "itself; noko work list --help", limit = "4096 rows, bounded output", result = .Report,
	},
	.Work_Lanes = {
		op = .Work_Lanes, id = "noko.work.lanes", group = .Work, label = "show the eleven status lanes with hierarchy",
		syntax = "noko work lanes READ",
		example = `noko work lanes --store "$DIR" --topic topic:demo`,
		effect = {.Reads_Store}, effect_in = "reads board.img; never creates, locks or repairs", grant = .None, condition = WORK_READ_AUTH,
		offline = "itself; noko work lanes --help", limit = "4096 rows, bounded output", result = .Report,
	},
	.Work_Show = {
		op = .Work_Show, id = "noko.work.show", group = .Work, label = "show one item with placements, comments and links",
		syntax = "noko work show READ TASK",
		example = `noko work show --store "$DIR" --topic topic:demo 3`,
		effect = {.Reads_Store}, effect_in = "reads board.img; never creates, locks or repairs", grant = .None, condition = WORK_READ_AUTH,
		offline = "itself; noko work show --help", limit = "one item of the selected topic", result = .Report,
	},
	.Catalog_Init = {
		op = .Catalog_Init, id = "noko.workflow.catalog.init", group = .Catalog, label = clispec.LABEL_INIT,
		syntax = clispec.PREFIX + clispec.USAGE_INIT, example = clispec.PREFIX + clispec.EXAMPLE_INIT,
		effect = {.Reads_Store, .Writes_Store}, effect_in = clispec.EFFECT_INIT, grant = .Store_Write, condition = "CAT; " + clispec.RIGHT_INIT + " right",
		offline = CAT_OFFLINE, limit = clispec.LIMIT_INIT, result = .Line,
	},
	.Catalog_Import = {
		op = .Catalog_Import, id = "noko.workflow.catalog.import", group = .Catalog, label = clispec.LABEL_IMPORT,
		syntax = clispec.PREFIX + clispec.USAGE_IMPORT, example = clispec.PREFIX + clispec.EXAMPLE_IMPORT,
		effect = {.Reads_Local, .Reads_Store, .Writes_Store}, effect_in = clispec.EFFECT_IMPORT, grant = .Store_Write, condition = "CAT with PROJECT; " + clispec.RIGHT_IMPORT + " right",
		offline = `noko workflow validate --file "$FILE"; noko workflow catalog --help`, limit = clispec.LIMIT_IMPORT, result = .Json,
	},
	.Catalog_Update = {
		op = .Catalog_Update, id = "noko.workflow.catalog.update", group = .Catalog, label = clispec.LABEL_UPDATE,
		syntax = clispec.PREFIX + clispec.USAGE_UPDATE, example = clispec.PREFIX + clispec.EXAMPLE_UPDATE,
		effect = {.Reads_Local, .Reads_Store, .Writes_Store}, effect_in = clispec.EFFECT_UPDATE, grant = .Store_Write, condition = "CAT with PROJECT; " + clispec.RIGHT_UPDATE + " right",
		offline = `noko workflow validate --file "$FILE"; noko workflow catalog --help`, limit = clispec.LIMIT_CHANGE, result = .Json,
	},
	.Catalog_Restore = {
		op = .Catalog_Restore, id = "noko.workflow.catalog.restore", group = .Catalog, label = clispec.LABEL_RESTORE,
		syntax = clispec.PREFIX + clispec.USAGE_RESTORE, example = clispec.PREFIX + clispec.EXAMPLE_RESTORE,
		effect = {.Reads_Store, .Writes_Store}, effect_in = clispec.EFFECT_RESTORE, grant = .Store_Write, condition = "CAT; " + clispec.RIGHT_RESTORE + " right",
		offline = "noko workflow catalog show demo $OLD; noko workflow catalog --help", limit = clispec.LIMIT_CHANGE, result = .Json,
	},
	.Catalog_Delete = {
		op = .Catalog_Delete, id = "noko.workflow.catalog.delete", group = .Catalog, label = clispec.LABEL_DELETE,
		syntax = clispec.PREFIX + clispec.USAGE_DELETE, example = clispec.PREFIX + clispec.EXAMPLE_DELETE,
		effect = {.Reads_Store, .Writes_Store}, effect_in = clispec.EFFECT_DELETE, grant = .Store_Write, condition = "CAT; " + clispec.RIGHT_DELETE + " right",
		offline = "noko workflow catalog show demo $HEAD; noko workflow catalog --help", limit = clispec.LIMIT_CHANGE, result = .Json,
	},
	.Catalog_List = {
		op = .Catalog_List, id = "noko.workflow.catalog.list", group = .Catalog, label = clispec.LABEL_LIST,
		syntax = clispec.PREFIX + clispec.USAGE_LIST, example = clispec.PREFIX + clispec.EXAMPLE_LIST, example2 = clispec.PREFIX + clispec.EXAMPLE2_LIST,
		effect = {.Reads_Store}, effect_in = clispec.EFFECT_LIST, grant = .None, condition = "CAT; " + clispec.RIGHT_READ + " right",
		offline = CAT_OFFLINE, limit = clispec.LIMIT_PAGE, result = .Json,
	},
	.Catalog_Versions = {
		op = .Catalog_Versions, id = "noko.workflow.catalog.versions", group = .Catalog, label = clispec.LABEL_VERSIONS,
		syntax = clispec.PREFIX + clispec.USAGE_VERSIONS, example = clispec.PREFIX + clispec.EXAMPLE_VERSIONS, example2 = clispec.PREFIX + clispec.EXAMPLE2_VERSIONS,
		effect = {.Reads_Store}, effect_in = clispec.EFFECT_VERSIONS, grant = .None, condition = "CAT; " + clispec.RIGHT_READ + " right",
		offline = CAT_OFFLINE, limit = clispec.LIMIT_PAGE, result = .Json,
	},
	.Catalog_Show = {
		op = .Catalog_Show, id = "noko.workflow.catalog.show", group = .Catalog, label = clispec.LABEL_SHOW,
		syntax = clispec.PREFIX + clispec.USAGE_SHOW, example = clispec.PREFIX + clispec.EXAMPLE_SHOW,
		effect = {.Reads_Store}, effect_in = clispec.EFFECT_SHOW, grant = .None, condition = "CAT; " + clispec.RIGHT_READ + " right",
		offline = CAT_OFFLINE, limit = clispec.LIMIT_READ, result = .Json,
	},
	.Catalog_Export = {
		op = .Catalog_Export, id = "noko.workflow.catalog.export", group = .Catalog, label = clispec.LABEL_EXPORT,
		syntax = clispec.PREFIX + clispec.USAGE_EXPORT, example = clispec.PREFIX + clispec.EXAMPLE_EXPORT,
		effect = {.Reads_Store}, effect_in = clispec.EFFECT_EXPORT, grant = .None, condition = "CAT; " + clispec.RIGHT_SOURCE + " rights",
		offline = CAT_OFFLINE, limit = clispec.LIMIT_SOURCE, result = .Text,
	},
	.Catalog_Compare = {
		op = .Catalog_Compare, id = "noko.workflow.catalog.compare", group = .Catalog, label = clispec.LABEL_COMPARE,
		syntax = clispec.PREFIX + clispec.USAGE_COMPARE, example = clispec.PREFIX + clispec.EXAMPLE_COMPARE,
		effect = {.Reads_Store}, effect_in = clispec.EFFECT_COMPARE, grant = .None, condition = "CAT; " + clispec.RIGHT_SOURCE + " rights",
		offline = CAT_OFFLINE, limit = clispec.LIMIT_COMPARE, result = .Json,
	},
	.Catalog_Receipt = {
		op = .Catalog_Receipt, id = "noko.workflow.catalog.receipt", group = .Catalog, label = clispec.LABEL_RECEIPT,
		syntax = clispec.PREFIX + clispec.USAGE_RECEIPT, example = clispec.PREFIX + clispec.EXAMPLE_RECEIPT,
		effect = {.Reads_Store}, effect_in = clispec.EFFECT_RECEIPT, grant = .None, condition = "CAT; " + clispec.RIGHT_READ + " right",
		offline = CAT_OFFLINE, limit = clispec.LIMIT_READ, result = .Json,
	},
	.Catalog_Inspect = {
		op = .Catalog_Inspect, id = "noko.workflow.catalog.inspect", group = .Catalog, label = clispec.LABEL_INSPECT,
		syntax = clispec.PREFIX + clispec.USAGE_INSPECT, example = clispec.PREFIX + clispec.EXAMPLE_INSPECT,
		effect = {.Reads_Store}, effect_in = clispec.EFFECT_INSPECT, grant = .None, condition = "CAT; " + clispec.RIGHT_READ + " right",
		offline = CAT_OFFLINE, limit = clispec.LIMIT_READ, result = .Line,
	},
	.Catalog_Validate = {
		op = .Catalog_Validate, id = "noko.workflow.catalog.validate", group = .Catalog, label = clispec.LABEL_VALIDATE,
		syntax = clispec.PREFIX + clispec.USAGE_VALIDATE, example = clispec.PREFIX + clispec.EXAMPLE_VALIDATE,
		effect = {.Reads_Store}, effect_in = clispec.EFFECT_VALIDATE, grant = .None, condition = "CAT; " + clispec.RIGHT_READ + " right",
		offline = CAT_OFFLINE, limit = clispec.LIMIT_READ, result = .Line,
	},
	.Catalog_Run = {
		op = .Catalog_Run, id = "noko.workflow.catalog.run", group = .Catalog, label = clispec.LABEL_RUN,
		syntax = clispec.PREFIX + clispec.USAGE_RUN, example = clispec.PREFIX + clispec.EXAMPLE_RUN,
		effect = {.Reads_Store}, effect_in = clispec.EFFECT_RUN, grant = .None, condition = "CAT; " + clispec.RIGHT_RUN,
		offline = "noko workflow catalog inspect demo; noko workflow catalog --help", limit = clispec.LIMIT_RUN, result = .Report,
	},
	.Serve_Catalog = {
		op = .Serve_Catalog, id = "noko.workflow.serve.catalog", group = .Catalog, label = "serve the catalog over loopback GraphQL, 12 fields",
		syntax = "noko workflow serve --catalog [--once] [--read] [--source] [--author] [--delete] [--allow-dependency ID ...]",
		example = `noko workflow serve --catalog --once --read --source < "$TOKEN"`,
		effect = {.Reads_Store, .Writes_Store, .Listens}, effect_in = "binds 127.0.0.1 only; changes need --author or --delete, none by default", grant = .Loopback,
		condition = "CAT; 64-hex token on stdin, bearer on each request; at least one right flag, --source needs --read; no init or run field",
		offline = "noko workflow serve --catalog --help; the file server stays noko workflow serve FILE", limit = "one request at a time, 64 requests, 60 seconds", result = .Stream,
	},
	.Knowledge_Create = {
		op = .Knowledge_Create, id = "noko.knowledge.create", group = .Knowledge, label = "create a note from bounded Markdown",
		syntax = "noko knowledge create SCOPE ID --actor user --version V --revision 0 CONSENT (--file ABS | --stdin) [--tag CLASS:VALUE]... [--output text|json]",
		example = `noko knowledge create --store "$STORE" --library lib --notebook book --topicless 7 --actor user --version 0 --revision 0 --confirm create user 7 lib book topicless 0 0 --file "$NOTE"`,
		effect = {.Reads_Local, .Reads_Store, .Writes_Store}, effect_in = "after admission reads one Markdown file or stdin, then writes the store once", grant = .Store_Write,
		condition = "private STORE; CONSENT equal to the command; V the current store version; ID unused and chosen by you",
		offline = `noko knowledge list --store "$STORE" --library lib --notebook book --topicless; noko knowledge --help`, limit = "16 MiB NUL-free UTF-8, 64 tags", result = .Report,
	},
	.Knowledge_Show = {
		op = .Knowledge_Show, id = "noko.knowledge.show", group = .Knowledge, label = "show a note's metadata, tags and attachments",
		syntax = "noko knowledge show SCOPE ID [--output text|json]",
		example = `noko knowledge show --store "$STORE" --library lib --notebook book --topicless 7 --output json`,
		effect = {.Reads_Store}, effect_in = "reads the store, never the body", grant = .None, condition = "private STORE; absent, hidden and deleted notes look the same",
		offline = "itself; noko knowledge --help", limit = "one note in the exact scope", result = .Report,
	},
	.Knowledge_Export = {
		op = .Knowledge_Export, id = "noko.knowledge.export", group = .Knowledge, label = "write a note's Markdown unchanged to stdout",
		syntax = "noko knowledge export SCOPE ID --revision R --raw-stdout",
		example = `noko knowledge export --store "$STORE" --library lib --notebook book --topicless 7 --revision 1 --raw-stdout > "$OUT"`,
		effect = {.Reads_Store}, effect_in = "reads the store, writes only raw bytes to stdout", grant = .None, condition = "stdout is not a terminal; R is the current revision",
		offline = `noko knowledge show --store "$STORE" --library lib --notebook book --topicless 7; noko knowledge --help`, limit = "16 MiB; no output path option", result = .Stream,
	},
	.Knowledge_List = {
		op = .Knowledge_List, id = "noko.knowledge.list", group = .Knowledge, label = "list notes of one scope and report the store version",
		syntax = "noko knowledge list SCOPE [--after ID] [--limit N] [--output text|json]",
		example = `noko knowledge list --store "$STORE" --library lib --notebook book --topic "東京" --limit 20 --output json`,
		effect = {.Reads_Store}, effect_in = "reads titles and revisions, never bodies", grant = .None, condition = "private STORE; always prints the version V for a first write",
		offline = "itself; noko knowledge --help", limit = "N is 1..100, default 20; ascending IDs; continuation as next", result = .Report,
	},
	.Knowledge_Find = {
		op = .Knowledge_Find, id = "noko.knowledge.find", group = .Knowledge, label = "find the first note whose title slug matches",
		syntax = "noko knowledge find SCOPE --title TEXT [--output text|json]",
		example = `noko knowledge find --store "$STORE" --library lib --notebook book --topicless --title "Weekly plan"`,
		effect = {.Reads_Store}, effect_in = "reads titles in the scope", grant = .None, condition = "title only: no body, ranked or indexed search",
		offline = "itself; noko knowledge --help", limit = "TEXT up to 1024 bytes", result = .Report,
	},
	.Knowledge_Edit = {
		op = .Knowledge_Edit, id = "noko.knowledge.edit", group = .Knowledge, label = "replace a note's Markdown, tags kept unless replaced or cleared",
		syntax = "noko knowledge edit SCOPE ID --actor user --version V --revision R CONSENT (--file ABS | --stdin) [--tag CLASS:VALUE]... | --clear-tags [--output text|json]",
		example = `noko knowledge edit --store "$STORE" --library lib --notebook book --topicless 7 --actor user --version 1 --revision 1 --confirm edit user 7 lib book topicless 1 1 --stdin < "$NOTE"`,
		effect = {.Reads_Local, .Reads_Store, .Writes_Store}, effect_in = "after admission reads one Markdown file or stdin, then writes the store once", grant = .Store_Write,
		condition = "private STORE; CONSENT equal to the command; V and R current; the topic cannot move",
		offline = `noko knowledge show --store "$STORE" --library lib --notebook book --topicless 7; noko knowledge --help`, limit = "16 MiB NUL-free UTF-8, 64 tags", result = .Report,
	},
	.Knowledge_Attach = {
		op = .Knowledge_Attach, id = "noko.knowledge.attach", group = .Knowledge, label = "attach immutable bytes to a note",
		syntax = "noko knowledge attach SCOPE ID --actor user --version V --revision R CONSENT --media-type TYPE/SUBTYPE (--file ABS | --stdin) [--output text|json]",
		example = `noko knowledge attach --store "$STORE" --library lib --notebook book --topicless 7 --actor user --version 2 --revision 2 --confirm attach user 7 lib book topicless 2 2 --media-type image/png --file "$IMAGE"`,
		effect = {.Reads_Local, .Reads_Store, .Writes_Store}, effect_in = "after admission reads one file or stdin, stores the object, then writes the store once", grant = .Store_Write,
		condition = "private STORE; CONSENT equal to the command; V and R current; the same bytes again change nothing",
		offline = `noko knowledge show --store "$STORE" --library lib --notebook book --topicless 7; noko knowledge --help`, limit = "32 MiB, media type up to 128 bytes", result = .Report,
	},
	.Knowledge_Read_Attachment = {
		op = .Knowledge_Read_Attachment, id = "noko.knowledge.read-attachment", group = .Knowledge, label = "write verified attachment bytes unchanged to stdout",
		syntax = "noko knowledge read-attachment SCOPE ID --revision R --digest HEX --raw-stdout",
		example = `noko knowledge read-attachment --store "$STORE" --library lib --notebook book --topicless 7 --revision 3 --digest "$DIGEST" --raw-stdout > "$OUT"`,
		effect = {.Reads_Store}, effect_in = "reads the store, writes only raw bytes to stdout", grant = .None, condition = "stdout is not a terminal; HEX is 64 lowercase digits listed by show; R current",
		offline = `noko knowledge show --store "$STORE" --library lib --notebook book --topicless 7; noko knowledge --help`, limit = "32 MiB; no output path option", result = .Stream,
	},
	.Knowledge_Link = {
		op = .Knowledge_Link, id = "noko.knowledge.link", group = .Knowledge, label = "link a note to a peer note in the same scope",
		syntax = "noko knowledge link SCOPE ID PEER --actor user --version V --revision R --peer-revision P CONSENT [--output text|json]",
		example = `noko knowledge link --store "$STORE" --library lib --notebook book --topicless 7 8 --actor user --version 3 --revision 3 --peer-revision 1 --confirm link user 7 lib book topicless 3 3 PEER 8`,
		effect = {.Reads_Store, .Writes_Store}, effect_in = "writes one directed edge to the store", grant = .Store_Write,
		condition = "private STORE; CONSENT with PEER equal to the command; both revisions current",
		offline = `noko knowledge related --store "$STORE" --library lib --notebook book --topicless 7; noko knowledge --help`, limit = "distinct readable peer; repeating a link changes nothing", result = .Report,
	},
	.Knowledge_Related = {
		op = .Knowledge_Related, id = "noko.knowledge.related", group = .Knowledge, label = "list outgoing links to notes you can read",
		syntax = "noko knowledge related SCOPE ID [--output text|json]",
		example = `noko knowledge related --store "$STORE" --library lib --notebook book --topicless 7`,
		effect = {.Reads_Store}, effect_in = "reads the store", grant = .None, condition = "unreadable peers are left out",
		offline = "itself; noko knowledge --help", limit = "outgoing edges only", result = .Report,
	},
	.Knowledge_Delete = {
		op = .Knowledge_Delete, id = "noko.knowledge.delete", group = .Knowledge, label = "permanently retire a note and its links",
		syntax = "noko knowledge delete SCOPE ID --actor user --version V --revision R CONSENT [--output text|json]",
		example = `noko knowledge delete --store "$STORE" --library lib --notebook book --topicless 7 --actor user --version 4 --revision 4 --confirm delete user 7 lib book topicless 4 4`,
		effect = {.Reads_Store, .Writes_Store}, effect_in = "removes the note, its edges and bindings; the ID is never reused", grant = .Store_Write,
		condition = "private STORE; CONSENT equal to the command; V and R current",
		offline = `noko knowledge show --store "$STORE" --library lib --notebook book --topicless 7; noko knowledge --help`, limit = "permanent", result = .Report,
	},
	.Search = {
		op = .Search, id = "noko.search", group = .Search, label = "search committed tasks, comments and notes in stores you name",
		syntax = "noko search [--board DIR --board-topic SLUG] [--knowledge DIR (--note-scope LIB BOOK TOPIC | --note-scope-none LIB BOOK)] [--scope all|tasks|comments|notes] [--topic NAME | --topicless] [--mode literal|word] [--limit N] [--output text|json] [--] QUERY...",
		example = `noko search --board "$BOARD" --board-topic ops --scope tasks quartzneedle`,
		example2 = `noko search --board "$BOARD" --board-topic ops --knowledge "$KNOWLEDGE" --note-scope lib book ops --output json -- -quartzneedle`,
		effect = {.Reads_Store}, effect_in = "reads the named private store directories under shared locks; writes nothing, no network", grant = .None,
		condition = "private BOARD and KNOWLEDGE directories, exactly one binding per source the scope needs",
		offline = "itself; noko search --help", limit = "query 1..4096 bytes, limit 1..50, local lexical coverage only", result = .Report,
	},
	.Serve_Runtime = {
		op = .Serve_Runtime, id = "noko.workflow.serve.runtime", group = .Runtime, label = "serve one confirmed session receipt over loopback GraphQL",
		syntax = "noko workflow serve --runtime N --store ROOT --once", example = `noko workflow serve --runtime 7 --store "$ROOT" --once < "$TOKEN"`,
		effect = {.Reads_Store, .Listens}, effect_in = "binds 127.0.0.1 only; reads one saved run's confirmed receipt once; never launches or writes", grant = .Loopback,
		condition = "private ROOT; 64-hex token on stdin, bearer on the one request; sessionStatus only",
		offline = `noko session status 7 --store "$ROOT" --output json; noko workflow serve --runtime --help`, limit = "one request, 60 seconds, 64 KiB response", result = .Stream,
	},
	.Serve_Work = {
		op = .Serve_Work, id = "noko.work.serve", group = .Work_Service, label = "serve the committed task list of one topic over loopback GraphQL",
		syntax = "noko work serve --store ROOT --topic TOPIC --once", example = `noko work serve --store "$DIR" --topic topic:ops --once < "$TOKEN"`,
		effect = {.Reads_Store, .Listens}, effect_in = "binds 127.0.0.1 only; reads one committed snapshot of the one named topic once; never writes, creates or launches", grant = .Loopback,
		condition = "private DIR (0700) and one TOPIC fixed at launch; 64-hex token on stdin, bearer on the one request; workList only",
		offline = `noko work list --store "$DIR" --topic topic:ops --json; noko work serve --help`, limit = "one request, 60 seconds, first 6 rows, 64 KiB response", result = .Stream,
	},
	.Ai_Quota = {
		op = .Ai_Quota, id = "noko.ai.quota", group = .Quota, label = "inspect one provider quota response from stdin, offline and read-only",
		syntax = "noko ai quota --route ROUTE --source SOURCE < RESPONSE",
		example = `noko ai quota --route kiro --source text < "$RESPONSE"`,
		example2 = `printf '%s\n' '{"five_hour":{"utilization":0}}' | noko ai quota --route claude --source oauth`,
		effect = {.Reads_Local}, effect_in = "reads one bounded response from stdin and writes one JSON line; no file, environment, process or network", grant = .None,
		condition = "none; the caller asserts the route and source of the response, which grants no model access",
		offline = "itself; noko ai quota --help", limit = "65536 bytes, 10000 ms to read, results older than 300000 ms are stale", result = .Json,
	},
	.Session_Result = {
		op = .Session_Result, id = "noko.session.result", group = .Export, label = "export the confirmed root result bytes of a successful session",
		syntax = "noko session result N --store ROOT", example = `noko session result 7 --store "$ROOT" > "$OUT"`,
		effect = {.Reads_Store}, effect_in = "reads the store; writes only the exact verified result bytes to stdout, nothing else",
		grant = .None, condition = "private ROOT; confirmed successful session whose root result matches its receipt",
		offline = `noko session status 7 --store "$ROOT" --output json`, limit = "run id N is a positive decimal; at most 196633 bytes", result = .Text,
	},
	.Session_Events = {
		op = .Session_Events, id = "noko.session.events", group = .History, label = "read one page of confirmed session events",
		syntax = "noko session events N --store ROOT [--after N] [--limit N]", example = `noko session events 7 --store "$ROOT" --after 1 --limit 8`,
		effect = {.Reads_Store}, effect_in = "reads the store; redacted structural rows only", grant = .None, condition = "private ROOT",
		offline = "noko session status 7 --store \"$ROOT\"", limit = "run id N is a positive decimal; after 0 to 4096; limit 1 to 64, default 32", result = .Json,
	},
	.Session_Diff = {
		op = .Session_Diff, id = "noko.session.diff", group = .Compare, label = "compare two confirmed saved runs",
		syntax = "noko session diff LEFT RIGHT --store ROOT [--output json]", example = `noko session diff 7 8 --store "$ROOT" --output json`,
		effect = {.Reads_Store}, effect_in = "reads two saved runs under one shared store lock; redacted result, never launches or writes", grant = .None,
		condition = "private ROOT; LEFT and RIGHT are run ids; both runs confirmed under one lock, no live writer",
		offline = `noko session status 7 --store "$ROOT" --output json`, limit = "run ids are positive decimals; every difference listed, no truncation", result = .Json,
		},
	.Git_Finalize = {
		op = .Git_Finalize, id = "noko.workflow.git-finalize", group = .Git_Final, label = "advance one local branch once for one confirmed successful run",
		syntax = "noko workflow git-finalize --store ROOT --run-id ID --revision N --digest D --authorize-local-repo PATH --ref REF --predecessor P --commit C",
		example = `noko workflow git-finalize --store "$ROOT" --run-id 7 --revision "$N" --digest "$D" --authorize-local-repo "$REPO" --ref refs/heads/noko-finalize/main --predecessor "$P" --commit "$C"`,
		effect = {.Reads_Local, .Reads_Store, .Writes_Store}, effect_in = "records one durable intent in the run directory and compare-and-swaps one existing local branch from P to C through fixed local Git; never creates commits, never pushes, never touches a checkout",
		grant = .Store_Write, condition = "private ROOT; REVISION and DIGEST of the confirmed successful session; PATH is a private disposable nonbare local repository; REF under refs/heads/noko-finalize/; P and C full lowercase commit IDs, C with the single parent P",
		offline = `noko session status 7 --store "$ROOT" --output json; noko workflow git-finalize status --store "$ROOT" --run-id 7 --revision "$N" --digest "$D"`, limit = "10 seconds per Git command, 64 KiB per stream, one update per invocation", result = .Json,
	},
	.Git_Finalize_Status = {
		op = .Git_Finalize_Status, id = "noko.workflow.git-finalize.status", group = .Git_Final, label = "read the durable finalization record of one run",
		syntax = "noko workflow git-finalize status --store ROOT --run-id ID --revision N --digest D",
		example = `noko workflow git-finalize status --store "$ROOT" --run-id 7 --revision "$N" --digest "$D"`,
		effect = {.Reads_Store}, effect_in = "reads the store, never runs Git and never adopts or repairs", grant = .None,
		condition = "private ROOT; REVISION and DIGEST of the confirmed successful session",
		offline = "itself", limit = "run id ID is a positive decimal", result = .Json,
	},
	.Memory = {
		op = .Memory, id = "noko.memory", group = .Memory, label = "read and write scoped versioned values with history, diff, snapshots and explicit retention",
		syntax = "noko memory (get | put | update | delete | history | diff | restore | snapshot (capture | list | inspect) | snapshot | snapshot-get | pin | unpin | stage | release | rebuild | query | gc) --store DIR [options]",
		example = `printf alpha | noko memory put --store "$DIR" --scope a --key k --expected 0 --delivery d1`,
		effect = {.Reads_Local, .Reads_Store, .Writes_Store}, effect_in = "put, update and stage read one value from stdin then write once to DIR; get, history, diff, snapshot-get, query and gc --dry-run only read; snapshot list and inspect write only pin lifetime observations; gc --apply deletes only unreachable blobs", grant = .Store_Write,
		condition = "private DIR with mode 0700; only put may initialize it; EXPECTED must equal the current version; a repeated DELIVERY replays; snapshot capture and restore need the exact scope epoch from snapshot list and append only; gc --apply needs the token of an exact dry run",
		offline = `noko memory history --store "$DIR" --scope a --key k; noko memory snapshot list --store "$DIR" --scope a; noko memory --help`, limit = "values up to 65536 bytes, history and query limit 1..100, snapshots 1024 keys and 64 active per scope, gc scans at most limit blobs, revisions and snapshots are never deleted", result = .Report,
	},
	.Workflow_Run_Child = {
		op = .Workflow_Run_Child, id = "noko.workflow.run-child", group = .Family, label = "run a parent workflow whose second step calls one child workflow",
		syntax = "noko workflow run-child --store ROOT --run-id N [--max-steps K] [--deadline-ms D] PARENT CHILD",
		example = `noko workflow run-child --store "$ROOT" --run-id 7 "$PARENT" "$CHILD"`,
		effect = {.Reads_Local, .Reads_Store, .Writes_Store}, effect_in = "reads PARENT and CHILD once, creates one journal that holds both, starts no agent", grant = .Store_Write,
		condition = "private ROOT; two different noko-local-v1 workflows of pass steps; one call, depth one",
		offline = `noko workflow validate --file "$PARENT"; noko workflow run-child --help`, limit = "run id N is a positive decimal; at most 256 steps in all", result = .Report,
	},
	.Workflow_Resume_Child = {
		op = .Workflow_Resume_Child, id = "noko.workflow.resume-child", group = .Family, label = "continue a saved child reservation run",
		syntax = "noko workflow resume-child --store ROOT --run-id N", example = `noko workflow resume-child --store "$ROOT" --run-id 7`,
		effect = {.Reads_Store, .Writes_Store}, effect_in = "continues the saved journal from its checked prefix; takes no new input, budget or deadline", grant = .Store_Write,
		condition = "private ROOT",
		offline = `noko session family 7 --store "$ROOT"; noko workflow resume-child --help`, limit = "run id N is a positive decimal", result = .Report,
	},
	.Workflow_Cancel_Child = {
		op = .Workflow_Cancel_Child, id = "noko.workflow.cancel-child", group = .Family, label = "stop a saved child reservation run",
		syntax = "noko workflow cancel-child --store ROOT --run-id N", example = `noko workflow cancel-child --store "$ROOT" --run-id 7`,
		effect = {.Reads_Store, .Writes_Store}, effect_in = "commits one root stop that freezes both members", grant = .Store_Write,
		condition = "private ROOT",
		offline = `noko session family 7 --store "$ROOT"; noko workflow cancel-child --help`, limit = "run id N is a positive decimal", result = .Report,
	},
	.Session_Family = {
		op = .Session_Family, id = "noko.session.family", group = .Family, label = "read the confirmed root and child rows of a saved run",
		syntax = "noko session family N --store ROOT [--output json]", example = `noko session family 7 --store "$ROOT" --output json`,
		effect = {.Reads_Store}, effect_in = "reads the store; at most one root row and one child row", grant = .None, condition = "private ROOT",
		offline = "itself; noko session family --help", limit = "run id N is a positive decimal; at most 4096 bytes", result = .Json,
	},
	.Work_Assign = ENTRY_WORK_ASSIGN,
	.Work_Deliver = ENTRY_WORK_DELIVER,
	.Work_Reject = ENTRY_WORK_REJECT,
	.Work_Retry = ENTRY_WORK_RETRY,
	.Work_Supersede = ENTRY_WORK_SUPERSEDE,
	.Work_Accept = ENTRY_WORK_ACCEPT,
	.Work_Reopen = ENTRY_WORK_REOPEN,
	.Work_Handover_Show = ENTRY_WORK_HANDOVER_SHOW,
	.Events_Init = {
		op = .Events_Init, id = "noko.events.init", group = .Events, label = "create a local event ledger and bind its instance",
		syntax = "noko events init --store ROOT --instance ID", example = `noko events init --store "$ROOT" --instance local`,
		effect = {.Writes_Store}, effect_in = "creates the ledger, inbox and sink inside the empty private ROOT; never recreates or repairs",
		grant = .Store_Write, condition = "absolute private ROOT (0700) that is empty; the instance ID is bound for good",
		offline = "itself; noko events init --help", limit = "ID is 1 to 64 ASCII letters, digits, dot, underscore or hyphen; repeat --bind SOURCE=SINK,POLICY up to 16 times to create a bound ledger (SINK local-sink-1 or local-sink-2, POLICY skip or queue)", result = .Json,
	},
	.Events_Receive = {
		op = .Events_Receive, id = "noko.events.receive", group = .Events, label = "receive one event envelope from the private inbox",
		syntax = "noko events receive --store ROOT --instance ID --source ID --event ID --cursor N --file NAME",
		example = `noko events receive --store "$ROOT" --instance local --source feed --event e1 --cursor 1 --file e1.env`,
		effect = {.Reads_Local, .Writes_Store}, effect_in = "reads one file of ROOT/inbox, stores the pending event and its token; exact duplicates return the stored result",
		grant = .Store_Write, condition = "private ROOT; request and envelope agree on instance, source, event and next cursor",
		offline = "noko events replay --store \"$ROOT\" --instance local --source feed --event e1", limit = "file at most 65536 bytes, payload at most 32768, cursor is the next positive decimal of its source", result = .Json,
	},
	.Events_Replay = {
		op = .Events_Replay, id = "noko.events.replay", group = .Events, label = "read one stored event with its phase, token and receipt",
		syntax = "noko events replay --store ROOT --instance ID --source ID --event ID",
		example = `noko events replay --store "$ROOT" --instance local --source feed --event e1`,
		effect = {.Reads_Store}, effect_in = "reads the ledger only; never rereads the inbox, delivers, repairs or writes",
		grant = .None, condition = "private ROOT; the event was received",
		offline = "itself; noko events replay --help", limit = "one event per request", result = .Json,
	},
	.Events_Deliver = {
		op = .Events_Deliver, id = "noko.events.deliver", group = .Events, label = "publish one pending event to the private sink once",
		syntax = "noko events deliver --store ROOT --instance ID --source ID --event ID --cursor N --token TOKEN",
		example = `noko events deliver --store "$ROOT" --instance local --source feed --event e1 --cursor 1 --token "$TOKEN"`,
		effect = {.Reads_Store, .Writes_Store}, effect_in = "issues the event, then publishes one framed file to ROOT/sink; an unconfirmed attempt is never repeated",
		grant = .Store_Write, condition = "private ROOT; the exact cursor and the token returned by receive; run completion is not an input",
		offline = "noko events replay --store \"$ROOT\" --instance local --source feed --event e1", limit = "one event per request; an issued or uncertain event is never published again; a bound ledger needs --sink SINK --revision R after --token", result = .Json,
	},
	.Events_Ack = {
		op = .Events_Ack, id = "noko.events.ack", group = .Events, label = "acknowledge one published event from verified sink evidence",
		syntax = "noko events ack --store ROOT --instance ID --source ID --event ID --cursor N --token TOKEN",
		example = `noko events ack --store "$ROOT" --instance local --source feed --event e1 --cursor 1 --token "$TOKEN"`,
		effect = {.Reads_Store, .Writes_Store}, effect_in = "reopens the sink file, compares the whole frame, then records one receipt and advances the cursor",
		grant = .Store_Write, condition = "private ROOT; the exact cursor and token; missing or altered sink evidence blocks the cursor",
		offline = "noko events replay --store \"$ROOT\" --instance local --source feed --event e1", limit = "exact retries return the same receipt; a bound ledger needs --sink SINK --revision R after --token", result = .Json,
	},
	.Workflow_Rerun = {
		op = .Workflow_Rerun, id = "noko.workflow.rerun", group = .Derive, label = "derive a new run from a settled run at one step",
		syntax = "noko workflow rerun --store ROOT --run-id NEW --from-run SOURCE --from-step STEP [GRANT]",
		example = `noko workflow rerun --store "$ROOT" --run-id 8 --from-run 7 --from-step review GRANT`,
		effect = {.Reads_Store, .Writes_Store, .Launches}, effect_in = "creates one linked child run NEW in the store and runs it, launching agent steps; SOURCE is never changed",
		grant = .Store_Launch, condition = "private ROOT; SOURCE confirmed and settled; GRANT repeats what SOURCE sealed; NEW distinct and unused",
		offline = `noko session status 7 --store "$ROOT" --output json; noko workflow rerun --help`, limit = "run ids are positive decimals; no file, input or evidence is accepted", result = .Report,
	},
	.Session_Lineage = {
		op = .Session_Lineage, id = "noko.session.lineage", group = .Lineage, label = "read how a derived run was made",
		syntax = "noko session lineage N --store ROOT [--output json]", example = `noko session lineage 8 --store "$ROOT" --output json`,
		effect = {.Reads_Store}, effect_in = "reads the store; ids, digests, keys and counts only, never inputs, grants or paths", grant = .None,
		condition = "private ROOT; N is a confirmed derived run",
		offline = `noko session status 8 --store "$ROOT" --output json; noko session lineage --help`, limit = "run id N is a positive decimal", result = .Json,
	},
	.Topic = {
		op = .Topic, id = "noko.topic", group = .Topic, label = "control topic policy and read scoped activity of the one MainBot",
		syntax = "noko topic (list | show | create | rename | reorder | pin | unpin | pause | snooze | resume | settle | archive | set-policy | activity) --store DIR --bot B [options]",
		example = `noko topic pause --store "$DIR" --bot 42 --topic topic:alpha --profile local --target local --operation noko.topic.pause --write --expected 1`,
		effect = {.Reads_Store, .Writes_Store}, effect_in = "each write edits topics.img in DIR once under the store lock; list, show and activity only read; never launches", grant = .Store_Write,
		condition = "private DIR with mode 0700; explicit BOT and TOPIC; a write needs --profile local --target local --operation noko.topic.ACTION --write --expected R",
		offline = `noko topic list --store "$DIR" --bot 42; noko topic --help`, limit = "titles up to 256 bytes, 32 topics, activity limit 1..32, one MainBot per DIR", result = .Json,
	},
	.Serve_Generation = {
		op = .Serve_Generation, id = "noko.workflow.serve.generation", group = .Generation, label = "serve one saved run's receipt to a trusted parent under a controlled generation",
		syntax = "noko workflow serve --generation G --runtime N --store ROOT", example = `noko workflow serve --generation 1 --runtime 7 --store "$ROOT" < "$CONTROL" > "$ACKS"`,
		effect = {.Reads_Store, .Listens}, effect_in = "binds 127.0.0.1 only; reads one saved run's confirmed receipt for each admitted request; never launches or writes", grant = .Loopback,
		condition = "private ROOT; G a positive decimal the parent never reuses; private stdin and stdout pipes; 64-hex bearer as the first stdin line, then control lines; sessionStatus only",
		offline = `noko session status 7 --store "$ROOT" --output json; noko workflow serve --generation --help`, limit = "16 requests, 64 controls, 60 seconds, 64 KiB response", result = .Stream,
	},
	.Events_Occurrence = {
		op = .Events_Occurrence, id = "noko.events.occurrence", group = .Events, label = "inspect or accept the latest due occurrence of one routine",
		syntax = "noko events occurrence --store ROOT --instance ID --routine ID --cursor N --at INSTANT --zone ZONE (--cron EXPR | --every N) --active N --queued N [--binding-policy P] [--binding-max-queued N] [--binding-max-concurrent N] [--workflow-policy P] [--workflow-max-queued N] [--workflow-max-concurrent N] [--accept]",
		example = `noko events occurrence --store "$ROOT" --instance demo --routine report --cursor 1 --at 2024-02-29T12:00:01Z --zone UTC --every 5m --active 0 --queued 0`,
		example2 = `noko events occurrence --store "$ROOT" --instance demo --routine report --cursor 1 --at 2024-02-29T12:00:01Z --zone UTC --every 5m --active 0 --queued 0 --accept`,
		effect = {.Reads_Store, .Writes_Store}, effect_in = "reads the ledger; with --accept stores one pending event for the latest due second and binds the source routine.ID; never delivers, starts a workflow or reads a clock",
		grant = .Store_Write, condition = "private ROOT; the caller supplies the instant, instance, routine, next cursor and overlap counts; accept only after inspecting the same arguments",
		offline = "itself without --accept; noko events replay --store \"$ROOT\" --instance demo --source routine.report --event at.20240229T120000Z", limit = "expression 1024 bytes, zone 255 bytes, latest match within nine years and at most 3600 seconds old", result = .Json,
	},
	.Serve_Session_Diff = {
		op = .Serve_Session_Diff, id = "noko.workflow.serve.session-diff", group = .Serve_Compare, label = "serve one comparison of two saved runs over loopback GraphQL",
		syntax = "noko workflow serve --session-diff LEFT RIGHT --store ROOT --once", example = `noko workflow serve --session-diff 7 8 --store "$ROOT" --once < "$TOKEN"`,
		effect = {.Reads_Store, .Listens}, effect_in = "binds 127.0.0.1 only; reads two saved runs once, equal ids allowed; never launches, writes or repairs",
		grant = .Loopback, condition = "private ROOT; LEFT and RIGHT fixed at launch; 64-hex token on stdin, bearer on the one request; sessionDiff only, no arguments or aliases; bounds 60 seconds, 8 KiB document, 512 entries, 16384 nodes, 512 KiB response",
		offline = `noko session diff 7 8 --store "$ROOT" --output json; noko workflow serve --session-diff --help`, limit = "one request, 60 seconds, 8 KiB document, 512 entries, 16384 nodes, 512 KiB response", result = .Stream,
	},
	.Serve_Runtime_Events = {
		op = .Serve_Runtime_Events, id = "noko.workflow.serve.runtime.events", group = .Serve_Read, label = "serve one page of confirmed session events over loopback GraphQL",
		syntax = "noko workflow serve --runtime N --store ROOT --once --events", example = `noko workflow serve --runtime 7 --store "$ROOT" --once --events < "$TOKEN"`,
		effect = {.Reads_Store, .Listens}, effect_in = "binds 127.0.0.1 only; reads one committed page of the journal once; never launches or writes",
		grant = .Loopback, condition = "private ROOT; 64-hex token on stdin, bearer on the one request; sessionEvents only, replaces sessionStatus; after 0 to 4096 default 0, limit 1 to 64 default 32, 8 KiB document, 64 KiB response",
		offline = `noko session events 7 --store "$ROOT"; noko workflow serve --runtime --help`, limit = "one request, 60 seconds, 8 KiB document, after 0 to 4096 default 0, limit 1 to 64 default 32, 64 KiB response", result = .Stream,
	},
	.Serve_Runtime_Models = {
		op = .Serve_Runtime_Models, id = "noko.workflow.serve.runtime.models", group = .Serve_Read, label = "serve the sealed model choices of one saved run over loopback GraphQL",
		syntax = "noko workflow serve --runtime N --store ROOT --once --models", example = `noko workflow serve --runtime 7 --store "$ROOT" --once --models < "$TOKEN"`,
		effect = {.Reads_Store, .Listens}, effect_in = "binds 127.0.0.1 only; reads sealed choices once, no paths or digests; never probes a provider, launches or writes",
		grant = .Loopback, condition = "private ROOT; 64-hex token on stdin, bearer on the one request; sessionModels only, no arguments, replaces sessionStatus; 8 KiB document, 64 KiB response",
		offline = `noko workflow model inspect --store "$ROOT" --run-id 7; noko workflow serve --runtime --help`, limit = "one request, 60 seconds, 8 KiB document, 64 KiB response", result = .Stream,
	},
	.Serve_Control_Cancel = {
		op = .Serve_Control_Cancel, id = "noko.workflow.serve.control.cancel", group = .Serve_Control, label = "serve one confirmed cancellation request over loopback GraphQL",
		syntax = "noko workflow serve --control ID --store ROOT --once --allow cancel --if-revision R", example = `noko workflow serve --control 7 --store "$ROOT" --once --allow cancel --if-revision 3 < "$TOKEN"`,
		effect = {.Reads_Store, .Writes_Store, .Listens}, effect_in = "binds 127.0.0.1 only; records one cancellation request in the store if the revision matches; never launches",
		grant = .Loopback_Write, condition = "private ROOT; revision R matches the owned head and the mutation ifRevision; no launch grant; 64-hex token on stdin, bearer on the one request; workflowCancel only; R 1 to 4096, 8 KiB document, 64 KiB response",
		offline = `noko workflow status --store "$ROOT" --run-id 7; noko workflow serve --control --help`, limit = "one request, 60 seconds, 8 KiB document, R 1 to 4096, 64 KiB response", result = .Stream,
	},
	.Serve_Control_Resume = {
		op = .Serve_Control_Resume, id = "noko.workflow.serve.control.resume", group = .Serve_Control, label = "serve one confirmed resume request over loopback GraphQL",
		syntax = "noko workflow serve --control ID --store ROOT --once --allow resume --if-revision R [GRANT]", example = `noko workflow serve --control 7 --store "$ROOT" --once --allow resume --if-revision 3 GRANT < "$TOKEN"`,
		effect = {.Reads_Store, .Writes_Store, .Launches, .Listens}, effect_in = "binds 127.0.0.1 only; may write the store and launch agent steps in a new process if the revision matches; the bearer alone never grants launch",
		grant = .Loopback_Store_Launch, condition = "private ROOT; revision R matches the owned head and the mutation ifRevision; repeat the entire matching GRANT or PGRANT to launch, none only redisplays; 64-hex token on stdin, bearer on the one request; workflowResume only; R 1 to 4096, 8 KiB document, 64 KiB response",
		offline = `noko workflow status --store "$ROOT" --run-id 7; noko workflow serve --control --help`, limit = "one request, 60 seconds, 8 KiB document, R 1 to 4096, 64 KiB response", result = .Stream,
	},
	.Serve_Control_Continue = {
		op = .Serve_Control_Continue, id = "noko.workflow.serve.control.continue", group = .Serve_Control, label = "serve one confirmed answer to a parked question over loopback GraphQL",
		syntax = "noko workflow serve --control ID --store ROOT --once --allow continue --if-revision R --question-id Q GRANT", example = `noko workflow serve --control 7 --store "$ROOT" --once --allow continue --if-revision 3 --question-id "$QUESTION" GRANT < "$TOKEN"`,
		effect = {.Reads_Store, .Writes_Store, .Launches, .Listens}, effect_in = "binds 127.0.0.1 only; consumes one answer once and resumes the run if revision and question match; the bearer alone never grants launch",
		grant = .Loopback_Store_Launch, condition = "private ROOT; revision R and 224-hex question Q match the parked run and the mutation; the complete matching GRANT or PGRANT is required; the answer true or false is in the mutation only, both continue; 64-hex token on stdin, bearer on the one request; workflowContinue only; R 1 to 4096, 8 KiB document, 64 KiB response",
		offline = `noko workflow status --store "$ROOT" --run-id 7; noko workflow serve --control --help`, limit = "one request, 60 seconds, 8 KiB document, R 1 to 4096, 64 KiB response", result = .Stream,
	},
	.Workflow_Continue = {
		op = .Workflow_Continue, id = "noko.workflow.continue", group = .Continue, label = "answer one parked question and resume a saved run",
		syntax = "noko workflow continue --store ROOT --run-id ID --question-id Q --if-revision R --answer true|false GRANT", example = `noko workflow continue --store "$ROOT" --run-id 7 --question-id "$QUESTION" --if-revision 3 --answer true GRANT`,
		effect = {.Reads_Store, .Writes_Store, .Launches}, effect_in = "consumes the answer once and resumes the run, launching agent steps; never listens",
		grant = .Store_Launch, condition = "private ROOT; the pending question and revision from status; each of the three options once in any order; the complete matching GRANT or PGRANT, never both; execution denies a missing grant; at most 72 tokens after the store and run id",
		offline = `noko workflow status --store "$ROOT" --run-id 7; noko workflow continue --help`, limit = "run id ID is a positive decimal; at most 72 tokens after the store and run id", result = .Report,
	},
	.Service_Key_Issue = {
		op = .Service_Key_Issue, id = "noko.service.key.issue", group = .Managed, label = "issue an expiring loopback grant",
		syntax = "noko service key issue --keys DIR --instance I --generation G --scope S ... --ttl T --out FILE",
		example = `noko service key issue --keys "$KEYS" --instance "$I" --generation 1 --scope catalog.read --ttl 600 --out "$OUT"`,
		effect = {.Reads_Store, .Writes_Store}, effect_in = "writes DIR and the token once to FILE", grant = .Store_Write,
		condition = "0700 DIR; FILE missing in another 0700 directory",
		offline = "noko service key issue --help", limit = "T 1 to 86400 seconds, 4096 grants", result = .Line,
	},
	.Service_Key_Inspect = {
		op = .Service_Key_Inspect, id = "noko.service.key.inspect", group = .Managed, label = "read one grant without its token",
		syntax = "noko service key inspect --keys DIR --id ID", example = `noko service key inspect --keys "$KEYS" --id "$ID"`,
		effect = {.Reads_Store, .Writes_Store}, effect_in = "reads one grant and records the observed time", grant = .Store_Write,
		condition = "private DIR",
		offline = "noko service key inspect --help", limit = "one grant", result = .Json,
	},
	.Service_Key_Revoke = {
		op = .Service_Key_Revoke, id = "noko.service.key.revoke", group = .Managed, label = "revoke one grant for good",
		syntax = "noko service key revoke --keys DIR --id ID", example = `noko service key revoke --keys "$KEYS" --id "$ID"`,
		effect = {.Reads_Store, .Writes_Store}, effect_in = "commits a terminal flag in DIR", grant = .Store_Write,
		condition = "private DIR",
		offline = "noko service key revoke --help", limit = "one grant", result = .Line,
	},
	.Serve_Managed_Catalog = {
		op = .Serve_Managed_Catalog, id = "noko.workflow.serve.managed.catalog", group = .Managed, label = "serve the local catalog to managed grants",
		syntax = "noko workflow serve --managed catalog --keys DIR --instance I --generation G --scope S ...",
		example = `noko workflow serve --managed catalog --keys "$KEYS" --instance "$I" --generation 1 --scope catalog.read`,
		effect = {.Reads_Store, .Writes_Store, .Listens}, effect_in = "binds 127.0.0.1 only; each request needs a current grant", grant = .Loopback,
		condition = "private DIR; new generation G; CAT",
		offline = "noko workflow serve --managed catalog --help", limit = "64 requests, 60 seconds", result = .Stream,
	},
	.Serve_Managed_Runtime = {
		op = .Serve_Managed_Runtime, id = "noko.workflow.serve.managed.runtime", group = .Managed, label = "serve one saved run to managed grants",
		syntax = "noko workflow serve --managed runtime N --store ROOT --keys DIR --instance I --generation G --scope session.status",
		example = `noko workflow serve --managed runtime 7 --store "$ROOT" --keys "$KEYS" --instance "$I" --generation 2 --scope session.status`,
		effect = {.Reads_Store, .Writes_Store, .Listens}, effect_in = "binds 127.0.0.1 only; reads run N per granted request", grant = .Loopback,
		condition = "private DIR and ROOT; new generation G",
		offline = "noko workflow serve --managed runtime --help", limit = "64 requests, 60 seconds", result = .Stream,
	},
	.Specialist = {
		op = .Specialist, id = "noko.specialist", group = .Delegation, label = "delegate one topic task to a local specialist under a scoped lease",
		syntax = "noko specialist (preview | delegate | renew | run | handover | release | resume | retry) --store DIR --topics DIR --bot B --topic TOPIC --task T --name NAME [options]",
		example = `noko specialist preview --store "$DIR" --topics "$TOPICS" --bot 42 --topic topic:alpha --task 2 --name builder --worker "$WORKER" --reviewer "$REVIEWER" --ttl 60 --input ready`,
		effect = {.Reads_Store, .Writes_Store}, effect_in = "preview only reads; each signed edit publishes board.img once under the topic and board locks; run executes one local literal step; never launches", grant = .Store_Write,
		condition = "private DIRs with mode 0700; an edit needs --profile local --target local --operation noko.specialist.ACTION --write --expected VERSION --request HEX --signature HEX; review with noko work accept or reject --topics DIR --bot B --name NAME",
		offline = "noko specialist --help", limit = "names 1 to 32 characters, ttl 1 to 600 seconds, input up to 4096 bytes; remote workers, providers and serving tickets are unsupported", result = .Json,
	},
	.Drone = {
		op = .Drone, id = "noko.drone", group = .Delegation, label = "inspect and control leased task attempts",
		syntax = "noko drone (list | status | monitor | answer | cancel) --store DIR --topics DIR --bot B --topic TOPIC [options]",
		example = `noko drone list --store "$DIR" --topics "$TOPICS" --bot 42 --topic topic:alpha`,
		effect = {.Reads_Store, .Writes_Store}, effect_in = "list, status and monitor only read; answer and cancel each publish board.img once; never launches", grant = .Store_Write,
		condition = "private DIRs with mode 0700; an edit needs --profile local --target local --operation noko.drone.ACTION --write --expected VERSION --request HEX --signature HEX",
		offline = "noko drone --help", limit = "one poll per monitor, at most 32 rows per list", result = .Json,
	},
	.Worker_Classify = {
		op = .Worker_Classify, id = "noko.worker.classify", group = .Worker, label = "classify document headers in two isolated local worker processes",
		syntax = "noko worker classify --root DIR --allow-native", example = `noko worker classify --root "$ROOT" --allow-native < "$HEADERS"`,
		effect = {.Reads_Local, .Writes_Store, .Launches}, effect_in = "reads one JSON array on stdin, writes the private batch store in a fresh empty ROOT and starts two copies of this executable with an empty environment and fixed limits; --remote-only ID submits one header to that enrolled peer over loopback",
		grant = .Store_Launch, condition = "absolute private empty ROOT; --allow-native; 1 to 16 items with a safe name and a canonical base64 head of at most 4096 bytes, at most 96 KiB of input; detection makes no parse guarantee; --remote-only ID --isolation native needs a scoped operate grant on fd 3 and bilateral native consent",
		offline = `noko worker inspect --root "$ROOT"; noko worker --help`, limit = "two workers, two attempts per item, 5 seconds per attempt, 60 seconds per run", result = .Json,
	},
	.Worker_Resume = {
		op = .Worker_Resume, id = "noko.worker.resume", group = .Worker, label = "recover an interrupted worker batch and finish it",
		syntax = "noko worker resume --root DIR --allow-native", example = `noko worker resume --root "$ROOT" --allow-native`,
		effect = {.Reads_Store, .Writes_Store, .Launches}, effect_in = "fences the earlier controller, verifies each old worker is gone, then continues from the committed inputs; charges already acknowledged are kept; lease forms start a controller or peer, or retry stored work after verified stop",
		grant = .Store_Launch, condition = "absolute private ROOT of an earlier batch; --allow-native; the same executable image that created it; --controller takes its bootstrap on fd 3 and loopback listener on fd 4; --peer ID takes its enrollment on fd 3; --remote-only ID --isolation native takes a scoped operate grant on fd 3",
		offline = `noko worker inspect --root "$ROOT"; noko worker --help`, limit = "two workers, two attempts per item, 60 seconds per run", result = .Json,
	},
	.Worker_Cancel = {
		op = .Worker_Cancel, id = "noko.worker.cancel", group = .Worker, label = "record a durable cancellation request for a worker batch",
		syntax = "noko worker cancel --root DIR", example = `noko worker cancel --root "$ROOT"`,
		effect = {.Reads_Store, .Writes_Store}, effect_in = "records the request in the batch store and cancels queued items, never starts a worker; --remote-only ID records a veto and --stop-peer ID withdraws a peer for verified shutdown",
		grant = .Store_Write, condition = "absolute private ROOT of an earlier batch; lease forms need a scoped operate grant on fd 3",
		offline = `noko worker inspect --root "$ROOT"; noko worker --help`, limit = "one request per call; repeats keep the first", result = .Json,
	},
	.Worker_Inspect = {
		op = .Worker_Inspect, id = "noko.worker.inspect", group = .Worker, label = "read a consistent snapshot of a worker batch",
		syntax = "noko worker inspect --root DIR", example = `noko worker inspect --root "$ROOT"`,
		effect = {.Reads_Store}, effect_in = "opens the batch store read-only; never creates, repairs, recovers, acknowledges or starts anything; --peer ID reads one enrolled peer and its lease from the controller store",
		grant = .None, condition = "absolute private ROOT of an earlier batch; --peer ID needs a separate scoped read grant on fd 3",
		offline = "itself; noko worker --help", limit = "at most 16 items; raw inputs and private paths are never shown", result = .Json,
	},
	.Storage_Put = {
		op = .Storage_Put, id = "noko.storage.put", group = .Storage, label = "store one bounded object from stdin",
		syntax = "noko storage put " + STORAGE_ARGV + " --key K < BODY",
		example = `noko storage put --dir-fd 3 --grant-fd 4 --attempt 1 --owner 7 --generation 1 --bucket demo --key a/x < "$BODY"`,
		effect = {.Reads_Local, .Reads_Store, .Writes_Store}, effect_in = "reads one body from stdin, writes one object in DIR through the sibling worker, prints its size and etag" + STORAGE_LOCAL,
		grant = .Store_Write, condition = STORAGE_AUTH + "; the write effect on KEY inside the grant prefix",
		offline = "itself; noko storage put --help", limit = "body up to 1 MiB and the grant ceiling; key up to 1024 bytes and 64 components", result = .Line,
	},
	.Storage_Get = {
		op = .Storage_Get, id = "noko.storage.get", group = .Storage, label = "write one object's exact bytes to stdout",
		syntax = "noko storage get " + STORAGE_ARGV + " --key K",
		example = `noko storage get --dir-fd 3 --grant-fd 4 --attempt 2 --owner 7 --generation 1 --bucket demo --key a/x > "$OUT"`,
		effect = {.Reads_Store}, effect_in = "reads one object in DIR through the sibling worker and writes only its bytes to stdout, nothing on failure" + STORAGE_LOCAL,
		grant = .Store_Read, condition = STORAGE_AUTH + "; the read effect on KEY inside the grant prefix",
		offline = "itself; noko storage get --help", limit = "object up to 1 MiB and the grant ceiling; key up to 1024 bytes and 64 components", result = .Stream,
	},
	.Storage_Head = {
		op = .Storage_Head, id = "noko.storage.head", group = .Storage, label = "read one object's size and etag",
		syntax = "noko storage head " + STORAGE_ARGV + " --key K",
		example = `noko storage head --dir-fd 3 --grant-fd 4 --attempt 3 --owner 7 --generation 1 --bucket demo --key a/x`,
		effect = {.Reads_Store}, effect_in = "reads the metadata of one object in DIR through the sibling worker, prints its size and etag" + STORAGE_LOCAL,
		grant = .Store_Read, condition = STORAGE_AUTH + "; the metadata effect on KEY inside the grant prefix",
		offline = "itself; noko storage head --help", limit = "key up to 1024 bytes and 64 components", result = .Line,
	},
	.Storage_List = {
		op = .Storage_List, id = "noko.storage.list", group = .Storage, label = "list one ordered page of objects under a prefix",
		syntax = "noko storage list " + STORAGE_ARGV + " --prefix P [--limit N] [--cursor C]",
		example = `noko storage list --dir-fd 3 --grant-fd 4 --attempt 4 --owner 7 --generation 1 --bucket demo --prefix a/ --limit 10`,
		example2 = `noko storage list --dir-fd 3 --grant-fd 4 --attempt 5 --owner 7 --generation 1 --bucket demo --prefix a/ --limit 10 --cursor "$CURSOR"`,
		effect = {.Reads_Store}, effect_in = "reads one page of object rows in DIR through the sibling worker, prints key, size and etag and at most one next cursor" + STORAGE_LOCAL,
		grant = .Store_Read, condition = STORAGE_AUTH + "; the enumerate effect on a P of one slash-terminated prefix inside the grant prefix; the cursor binds grant, prefix and limit",
		offline = "itself; noko storage list --help", limit = "limit 1 to 100, default 100; tree up to 4096 entries and 64 MiB", result = .Report,
	},
	.Storage_Delete = {
		op = .Storage_Delete, id = "noko.storage.delete", group = .Storage, label = "remove one object, absent is success",
		syntax = "noko storage delete " + STORAGE_ARGV + " --key K",
		example = `noko storage delete --dir-fd 3 --grant-fd 4 --attempt 6 --owner 7 --generation 1 --bucket demo --key a/x`,
		effect = {.Reads_Store, .Writes_Store}, effect_in = "removes one object in DIR through the sibling worker, prints ok" + STORAGE_LOCAL,
		grant = .Store_Write, condition = STORAGE_AUTH + "; the remove effect on KEY inside the grant prefix",
		offline = "itself; noko storage delete --help", limit = "key up to 1024 bytes and 64 components; an unknown outcome is never retried", result = .Line,
	},
	.Events_Reconcile = {
		op = .Events_Reconcile, id = "noko.events.reconcile", group = .Events, label = "retry or quarantine one uncertain event of a bound ledger",
		syntax = "noko events reconcile --store ROOT --instance ID --source ID --event ID --cursor N --token TOKEN --sink SINK --revision R --action retry|quarantine",
		example = `noko events reconcile --store "$ROOT" --instance local --source feed --event e1 --cursor 1 --token "$TOKEN" --sink local-sink-1 --revision 3 --action retry`,
		effect = {.Reads_Store, .Writes_Store}, effect_in = "inspects the pinned sink without repair, then records one decision; sends, confirms and advances nothing",
		grant = .Store_Write, condition = "bound ledger in a private ROOT owned by the caller; the exact cursor, token, sink and current revision of the uncertain head",
		offline = "noko events replay --store \"$ROOT\" --instance local --source feed --event e1", limit = "one event per request; retry needs verified absence and no possible effect, quarantine seals a dead letter; an exact repeat returns the stored decision", result = .Json,
	},
	.Hook_Intake = {
		op = .Hook_Intake, id = "noko.hook.intake", group = .Hook, label = "admit one signed local hook request into the event ledger",
		syntax = "noko hook intake --once --store ROOT --instance ID --source ID --scope ID --address 127.0.0.1 --port N --body-limit N --skew S --deadline-ms MS --key-quota N --outcome-quota N",
		example = `noko hook intake --once --store "$ROOT" --instance local --source feed --scope hooks --address 127.0.0.1 --port 0 --body-limit 32768 --skew 300 --deadline-ms 10000 --key-quota 1024 --outcome-quota 1024 < "$REGISTRATION"`,
		effect = {.Reads_Store, .Writes_Store, .Listens}, effect_in = "binds 127.0.0.1 only and serves exactly one request; a verified record becomes one pending event or dead letter in ROOT; never delivers, acknowledges or moves the cursor",
		grant = .Loopback, condition = "initialized private ROOT; one synthetic registration on stdin that agrees with INSTANCE, SOURCE and SCOPE; the key is never an argument",
		offline = `noko events replay --store "$ROOT" --instance local --source feed --event E; noko hook intake --help`,
		limit = "header at most 8192 bytes, body at most 32768; skew 0 to 300 seconds; whole exchange at most 10 seconds; one reply with an empty body", result = .Json,
	},
	.Search_Index_Rebuild = {
		op = .Search_Index_Rebuild, id = "noko.search-index.rebuild", group = .Search_Index, label = "build a new persistent search index generation from the committed stores",
		syntax = "noko search-index rebuild --index DIR [--board DIR --board-topic SLUG] [--knowledge DIR (--note-scope LIB BOOK TOPIC | --note-scope-none LIB BOOK)] [--output text|json]",
		example = `noko search-index rebuild --index "$INDEX" --board "$BOARD" --board-topic ops`,
		effect = {.Reads_Store, .Writes_Store}, effect_in = "reads the named stores under shared locks, writes a new generation and the head inside INDEX only; the stores are never written", grant = .Store_Write,
		condition = "private INDEX directory distinct from every store directory; one binding per source",
		offline = "itself; noko search-index --help", limit = "derived and rebuildable; no network", result = .Report,
	},
	.Search_Index_Sync = {
		op = .Search_Index_Sync, id = "noko.search-index.sync", group = .Search_Index, label = "advance the published index by the exact difference since its watermark",
		syntax = "noko search-index sync --index DIR [--board DIR --board-topic SLUG] [--knowledge DIR (--note-scope LIB BOOK TOPIC | --note-scope-none LIB BOOK)] [--output text|json]",
		example = `noko search-index sync --index "$INDEX" --board "$BOARD" --board-topic ops`,
		effect = {.Reads_Store, .Writes_Store}, effect_in = "reads the named stores under shared locks, copies and updates the published generation into a new one inside INDEX; an identical sync writes nothing", grant = .Store_Write,
		condition = "private INDEX with a valid matching generation; refuses regression, a changed image or another binding",
		offline = "itself; noko search-index --help", limit = "derived and rebuildable; no network", result = .Report,
	},
	.Search_Index_Status = {
		op = .Search_Index_Status, id = "noko.search-index.status", group = .Search_Index, label = "report the index watermark and its freshness against the stores",
		syntax = "noko search-index status --index DIR [--board DIR --board-topic SLUG] [--knowledge DIR (--note-scope LIB BOOK TOPIC | --note-scope-none LIB BOOK)] [--output text|json]",
		example = `noko search-index status --index "$INDEX" --board "$BOARD" --board-topic ops --output json`,
		effect = {.Reads_Store}, effect_in = "reads the index and the named stores under shared locks; numbers only, no document data, nothing is written", grant = .None,
		condition = "private INDEX with a valid generation and current authority",
		offline = "itself; noko search-index --help", limit = "derived and rebuildable; no network", result = .Report,
	},
	.Search_Index_Query = {
		op = .Search_Index_Query, id = "noko.search-index.query", group = .Search_Index, label = "search through the persistent index when it matches the stores",
		syntax = "noko search-index query --index DIR [--board DIR --board-topic SLUG] [--knowledge DIR (--note-scope LIB BOOK TOPIC | --note-scope-none LIB BOOK)] [--scope all|tasks|comments|notes] [--topic NAME | --topicless] [--mode literal|word] [--limit N] [--output text|json] [--] QUERY...",
		example = `noko search-index query --index "$INDEX" --board "$BOARD" --board-topic ops --scope tasks quartzneedle`,
		effect = {.Reads_Store}, effect_in = "reads the index and the named stores under shared locks; writes nothing and never syncs or falls back to disposable search", grant = .None,
		condition = "private INDEX whose generation matches the requested sources and the current grant",
		offline = "itself; noko search-index --help", limit = "query 1..4096 bytes, limit 1..50, local lexical coverage only", result = .Report,
	},
	.Routine_Create = {
		op = .Routine_Create, id = "noko.routine.create", group = .Routine, label = "record a routine for an approved workflow",
		syntax = "noko routine create --routine-store ROOT --name N --task T --workflow ID --catalog-token SNAP --request-id R --every Nm",
		example = `noko routine create --routine-store "$ROOT" --name parity --task "synthetic task" --workflow example --catalog-token "$HEAD" --request-id "$KEY" --every 30m`,
		effect = {.Reads_Store, .Writes_Store}, effect_in = "reads the catalog, records one routine", grant = .Store_Write, condition = "private ROOT; CAT; SNAP the live head of ID",
		offline = "noko routine --help", limit = "N divides 60", result = .Json,
	},
	.Routine_Inspect = {
		op = .Routine_Inspect, id = "noko.routine.inspect", group = .Routine, label = "read one routine and optionally simulate eligibility",
		syntax = "noko routine inspect ID --routine-store ROOT [--active A --queued Q]",
		example = `noko routine inspect "$ID" --routine-store "$ROOT"`,
		effect = {.Reads_Store}, effect_in = "reads the registry, never writes", grant = .None, condition = "private ROOT",
		offline = "noko routine --help", limit = "one record", result = .Json,
	},
	.Routine_List = {
		op = .Routine_List, id = "noko.routine.list", group = .Routine, label = "list live routines in ID order",
		syntax = "noko routine list --routine-store ROOT [--status S] [--workflow ID] [--limit N]",
		example = `noko routine list --routine-store "$ROOT" --status active`,
		effect = {.Reads_Store}, effect_in = "reads one snapshot", grant = .None, condition = "private ROOT",
		offline = "noko routine --help", limit = "N is 1 to 1000", result = .Json,
	},
	.Routine_Disable = {
		op = .Routine_Disable, id = "noko.routine.disable", group = .Routine, label = "disable an active routine",
		syntax = "noko routine disable ID --routine-store ROOT --request-id R --expected-revision V",
		example = `noko routine disable "$ID" --routine-store "$ROOT" --request-id "$KEY" --expected-revision 1`,
		effect = {.Reads_Store, .Writes_Store}, effect_in = "one atomic edit and receipt", grant = .Store_Write, condition = "private ROOT; current revision V",
		offline = "noko routine --help", limit = "active only", result = .Json,
	},
	.Routine_Set_Status = {
		op = .Routine_Set_Status, id = "noko.routine.set-status", group = .Routine, label = "switch between active and disabled",
		syntax = "noko routine set-status ID active|disabled --routine-store ROOT --request-id R --expected-revision V",
		example = `noko routine set-status "$ID" active --routine-store "$ROOT" --request-id "$KEY" --expected-revision 2`,
		effect = {.Reads_Store, .Writes_Store}, effect_in = "one atomic edit and receipt", grant = .Store_Write, condition = "private ROOT; CAT to reactivate",
		offline = "noko routine --help", limit = "completed is terminal", result = .Json,
	},
	.Routine_Set_Overlap_Policy = {
		op = .Routine_Set_Overlap_Policy, id = "noko.routine.set-overlap-policy", group = .Routine, label = "replace or clear the overlap override",
		syntax = "noko routine set-overlap-policy ID --routine-store ROOT --request-id R --expected-revision V (--policy P | --clear)",
		example = `noko routine set-overlap-policy "$ID" --routine-store "$ROOT" --request-id "$KEY" --expected-revision 3 --policy queue`,
		effect = {.Reads_Store, .Writes_Store}, effect_in = "one atomic edit and receipt", grant = .Store_Write, condition = "private ROOT; current revision V",
		offline = "noko routine --help", limit = "caps only with queue or concurrent", result = .Json,
	},
	.Routine_Complete = {
		op = .Routine_Complete, id = "noko.routine.complete", group = .Routine, label = "complete a routine for good",
		syntax = "noko routine complete ID --routine-store ROOT --request-id R --expected-revision V [--note T]",
		example = `noko routine complete "$ID" --routine-store "$ROOT" --request-id "$KEY" --expected-revision 4`,
		effect = {.Reads_Store, .Writes_Store}, effect_in = "freezes note and completion time", grant = .Store_Write, condition = "private ROOT; current revision V",
		offline = "noko routine --help", limit = "terminal until delete", result = .Json,
	},
	.Routine_Delete = {
		op = .Routine_Delete, id = "noko.routine.delete", group = .Routine, label = "tombstone a routine",
		syntax = "noko routine delete ID --routine-store ROOT --request-id R --expected-revision V",
		example = `noko routine delete "$ID" --routine-store "$ROOT" --request-id "$KEY" --expected-revision 5`,
		effect = {.Reads_Store, .Writes_Store}, effect_in = "hides the record; its ID is never reused", grant = .Store_Write, condition = "private ROOT; current revision V",
		offline = "noko routine --help", limit = "permanent", result = .Json,
	},
	.Serve_Routine = {
		op = .Serve_Routine, id = "noko.routine.serve", group = .Routine, label = "serve one registry request over loopback GraphQL",
		syntax = "noko routine serve --routine-store ROOT --once (--read | --mutate ACTION GRANTS)",
		example = `noko routine serve --routine-store "$ROOT" --once --read < "$TOKEN"`,
		effect = {.Reads_Store, .Writes_Store, .Listens}, effect_in = "binds 127.0.0.1 only; --read never writes", grant = .Loopback,
		condition = "private ROOT; 64-hex token on stdin, bearer on the request; one granted action",
		offline = "noko routine serve --help", limit = "one request, 60 seconds, 64 KiB response", result = .Stream,
	},
	.Work_Deliverable_Record = ENTRY_WORK_DELIVERABLE_RECORD,
	.Work_Deliverable_List = ENTRY_WORK_DELIVERABLE_LIST,
	.Work_Deliverable_Verify = ENTRY_WORK_DELIVERABLE_VERIFY,
	.Work_Tree = ENTRY_WORK_TREE,
	.Work_Dependencies = ENTRY_WORK_DEPENDENCIES,
	.Work_Unlink = ENTRY_WORK_UNLINK,
	.Work_Depend = ENTRY_WORK_DEPEND,
	.Work_Undepend = ENTRY_WORK_UNDEPEND,
	.Work_Unblock = ENTRY_WORK_UNBLOCK,
	.Workflow_Reconcile = {
		op = .Workflow_Reconcile, id = "noko.workflow.reconcile", group = .Durable, label = "fail a paused run whose one open dispatch cannot be confirmed",
		syntax = "noko workflow reconcile --store ROOT --run-id N --revision REV --digest HEAD --operation OP --dispatch-revision D --dispatch-digest HASH --confirm-failure [GRANT | PGRANT]",
		example = `noko workflow reconcile --store "$ROOT" --run-id 7 --revision "$REV" --digest "$HEAD" --operation "$OP" --dispatch-revision "$D" --dispatch-digest "$HASH" --confirm-failure GRANT`,
		effect = {.Reads_Store, .Writes_Store}, effect_in = "appends one failure decision to a run opened with --pause-uncertain; never retries, launches or attests the remote effect", grant = .Store_Write,
		condition = "private ROOT; exactly one open dispatch; REV, HEAD, OP, D and HASH copied from status; the entire matching GRANT or PGRANT of the run",
		offline = `noko workflow status --store "$ROOT" --run-id 7; noko workflow reconcile --help`, limit = "run id N, REV and D are positive decimals; HEAD, OP and HASH are 64 lowercase hex digits", result = .Json,
	},
	.Service_Discover = {
		op = .Service_Discover, id = "noko.service.discover", group = .Service, label = "list shipped or private-root service declarations and availability",
		syntax = "noko service discover [--root DIR] --profile inspect|reader [--scope discover|read ...] [--id ID] [--executable-only]",
		example = `noko service discover --profile inspect`,
		example2 = `noko service discover --root "$DIR" --profile reader --scope discover --scope read --executable-only`,
		effect = {.Reads_Local}, effect_in = "compiles built-in connectors or reads private DIR once and prints JSON; executes nothing, writes nothing", grant = .None,
		condition = "--profile inspect or reader; optional private DIR (0700, no links); requested --scope values must lie within the profile ceiling",
		offline = "itself", limit = "root path up to 1024 bytes, up to 16 --scope operands, 128 operations, 32 sources, 4 MiB total", result = .Json,
	},
	.Service_Serve = {
		op = .Service_Serve, id = "noko.service.serve", group = .Service, label = "serve one compiled service catalog read over loopback GraphQL",
		syntax = "noko service serve --once --root DIR --profile inspect|reader",
		example = `noko service serve --once --root "$DIR" --profile inspect < "$TOKEN"`,
		effect = {.Reads_Local, .Listens}, effect_in = "binds 127.0.0.1 only; serves one read-only serviceManifest GraphQL query from compiled DIR; never writes or launches", grant = .Loopback,
		condition = "private DIR (0700, no links); --profile inspect or reader; 64-hex token on stdin, bearer with bound Host and matching or absent Origin; serviceManifest only",
		offline = `noko service discover --root "$DIR" --profile inspect`, limit = "one request, 5 seconds (hard alarm 6), 16 KiB body, 8 KiB document, depth 7, 64 selections, 256 KiB response", result = .Stream,
	},
	.Service_Key_List = {
		op = .Service_Key_List, id = "noko.service.key.list", group = .Managed, label = "list managed grants without tokens",
		syntax = "noko service key list --keys DIR", example = `noko service key list --keys "$KEYS"`,
		effect = {.Reads_Store, .Writes_Store}, effect_in = "reads all grants and records the observed time", grant = .Store_Write,
		condition = "private initialized DIR",
		offline = "noko service key list --help", limit = "4096 grants", result = .Json,
	},
	.Serve_Client_Enroll = {
		op = .Serve_Client_Enroll, id = "noko.serve.client.enroll", group = .Managed, label = "enroll one managed loopback service binding",
		syntax = "noko serve client enroll --profile-dir P --endpoint U --instance I --generation G --ref R --run-id N --pid PID --auth-origin A --auth-pid APID --user USER",
		example = `noko serve client enroll --profile-dir "$P" --endpoint "$U" --instance "$I" --generation "$G" --ref "$R" --run-id "$N" --pid "$PID_RUNTIME" --auth-origin "$A" --auth-pid "$PID_AUTH" --user "$USER_NAME" < "$PAIR"`,
		effect = {.Reads_Profile, .Writes_Profile, .Network}, effect_in = "collects one approved device pair, checks both pinned loopback processes and saves the binding",
		grant = .Profile_Write, condition = "private P, explicit listener PIDs, fresh delivered session.status key R and approved device pair on stdin",
		offline = "noko serve client enroll --help", limit = "32 bindings, 88-byte frame, 5 seconds per exchange, 64 KiB response", result = .Json,
	},
	.Serve_Client_Save = {
		op = .Serve_Client_Save, id = "noko.serve.client.save", group = .Managed, label = "name an enrolled managed service",
		syntax = "noko serve client save --profile-dir P NAME --endpoint U --instance I --generation G --ref R --run-id N",
		example = `noko serve client save --profile-dir "$P" demo --endpoint "$U" --instance "$I" --generation "$G" --ref "$R" --run-id "$N"`,
		effect = {.Reads_Profile, .Writes_Profile}, effect_in = "names an existing enrolled binding in P",
		grant = .Profile_Write, condition = "private P, exact unnamed binding and a fresh name",
		offline = "noko serve client save --help", limit = "32 bindings, 63-byte name", result = .Json,
	},
	.Serve_Client_List = {
		op = .Serve_Client_List, id = "noko.serve.client.list", group = .Managed, label = "list saved managed services",
		syntax = "noko serve client list --profile-dir P",
		example = `noko serve client list --profile-dir "$P"`,
		effect = {.Reads_Profile}, effect_in = "reads public saved binding metadata from P in name order",
		grant = .None, condition = "private P",
		offline = "noko serve client list --help", limit = "32 bindings", result = .Json,
	},
	.Serve_Client_Show = {
		op = .Serve_Client_Show, id = "noko.serve.client.show", group = .Managed, label = "inspect one saved managed service",
		syntax = "noko serve client show --profile-dir P NAME",
		example = `noko serve client show --profile-dir "$P" demo`,
		effect = {.Reads_Profile}, effect_in = "reads public metadata for one name from P",
		grant = .None, condition = "private P and an existing name",
		offline = "noko serve client show --help", limit = "one binding", result = .Json,
	},
	.Serve_Client_Use = {
		op = .Serve_Client_Use, id = "noko.serve.client.use", group = .Managed, label = "select a saved managed service",
		syntax = "noko serve client use --profile-dir P NAME",
		example = `noko serve client use --profile-dir "$P" demo`,
		effect = {.Reads_Profile, .Writes_Profile}, effect_in = "sets the selected name in P",
		grant = .Profile_Write, condition = "private P and an existing name",
		offline = "noko serve client use --help", limit = "one selected name", result = .Json,
	},
	.Serve_Client_Remove = {
		op = .Serve_Client_Remove, id = "noko.serve.client.remove", group = .Managed, label = "remove a saved managed service binding",
		syntax = "noko serve client remove --profile-dir P NAME",
		example = `noko serve client remove --profile-dir "$P" demo`,
		effect = {.Reads_Profile, .Writes_Profile}, effect_in = "invalidates one saved binding and retires its private session",
		grant = .Profile_Write, condition = "private P and an existing name",
		offline = "noko serve client remove --help", limit = "one binding", result = .Json,
	},
	.Serve_Client_Status = {
		op = .Serve_Client_Status, id = "noko.serve.client.status", group = .Managed, label = "read one authorized managed session status",
		syntax = "noko serve client status --profile-dir P (--endpoint U --instance I --generation G --ref R --run-id N | --remote NAME | --selected)",
		example = `noko serve client status --profile-dir "$P" --selected`,
		effect = {.Reads_Profile, .Network}, effect_in = "reads P and confirms fixed sessionStatus data and authorization on both pinned loopback processes",
		grant = .Loopback, condition = "private P, current enrolled binding, unchanged credentials and valid human and session.status grants",
		offline = "noko serve client status --help", limit = "four exchanges, 5 seconds per exchange, 64 KiB response", result = .Json,
	},
}

// Number of shipped entries.
count :: proc "contextless" () -> int {
	return int(Operation.Connector) + connector_count()
}

// Entry by position, by value. ok is false for out-of-range indices or
// invalid connector metadata. The connector suffix shares a single kind.
at :: proc "contextless" (index: int) -> (e: Entry, ok: bool) {
	if index < 0 || index >= count() {
		return {}, false
	}
	if index >= int(Operation.Connector) {
		e, ok = connector_at(index - int(Operation.Connector))
	} else {
		op := Operation(index)
		if op >= .Document_Detect && op <= .Document_Convert {
			e, ok = project(op, index - int(Operation.Document_Detect))
		} else {
			e, ok = with_catalog(with_window(TABLE[op])), true
		}
	}
	if !ok {return {}, false}
	e.index = index
	return e, true
}

// The catalog resume form follows the ordinary and window forms, so catalog
// inputs never read as window options.
@(private)
with_catalog :: proc "contextless" (e: Entry) -> Entry {
	r := e
	if e.op == .Workflow_Resume {
		r.syntax = RESUME_SYNTAX + WINDOW_RESUME_SYNTAX + " | " + RESUME_SYNTAX + CATALOG_INPUT_SYNTAX
	}
	return r
}

@(private)
project :: proc "contextless" (op: Operation, position: int) -> (e: Entry, ok: bool) {
	d, found := catalog.at(position)
	if !found {
		return {}, false
	}
	return project_descriptor(op, d)
}

@(private)
project_descriptor :: proc "contextless" (op: Operation, d: catalog.Descriptor) -> (e: Entry, ok: bool) {
	// A catalog effect or scope this registry cannot name is never listed.
	effects: Effects
	for f in d.effect {
		#partial switch f {
		case .Reads_Local:
			effects += {.Reads_Local}
		case:
			return {}, false
		}
	}
	if effects != {.Reads_Local} || d.scopes != {.Read_Private_Directory} {
		return {}, false
	}
	return Entry {
			op = op,
			id = d.id,
			group = .Document,
			label = d.label,
			syntax = d.syntax,
			example = d.example,
			effect = effects,
			effect_in = d.effect_in,
			grant = .Read_Directory,
			condition = d.authorization,
			offline = d.offline,
			limit = d.limit,
			result = .Json,
		}, true
}

// Shipped entries projected from the catalog.
document_count :: proc "contextless" () -> int {
	return catalog.count()
}

// Exact, byte-for-byte match of the qualified ID. Prefixes, case variants,
// labels and empty keys miss.
lookup :: proc "contextless" (qualified_id: string) -> (e: Entry, ok: bool) {
	for i in 0 ..< count() {
		if entry, found := at(i); found && entry.id == qualified_id {
			return entry, true
		}
	}
	return {}, false
}
