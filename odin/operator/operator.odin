package operator

// Value-only registry of the user operations the built `noko` executable
// ships. Membership means shipped: entries convey no authority, and each
// parser and host keeps its own validation, grants and revision checks.
// No IO, environment, host imports or mutable state. Strings are static.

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
}

Group :: enum u8 {
	General,
	Workflow,
	Durable,
	Agent,
	Pdf,
}

Effect :: enum u8 {
	Reads_Local,
	Reads_Store,
	Writes_Store,
	Launches,
	Listens,
}
Effects :: bit_set[Effect;u8]

Grant :: enum u8 {
	None,
	Launch,
	Store_Write,
	Store_Launch,
	Loopback,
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
	id:        string, // qualified, stable, independent of label and order
	group:     Group,
	label:     string,
	syntax:    string,
	example:   string,
	example2:  string, // optional second example, empty when absent
	effect:    Effects,
	effect_in: string,
	grant:     Grant,
	condition: string,
	offline:   string,
	limit:     string,
	result:    Result,
}

ID_PREFIX :: "noko."

@(private, rodata)
GROUP_TITLES := [Group]string {
	.General  = "general",
	.Workflow = "local workflows",
	.Durable  = "durable runs and sessions",
	.Agent    = "agent turns",
	.Pdf      = "local PDF files",
}

group_title :: proc "contextless" (g: Group) -> string {
	return GROUP_TITLES[g]
}

@(private, rodata)
TABLE := [Operation]Entry {
	.Cli_Version = {
		op = .Cli_Version, id = "noko.cli.version", group = .General, label = "print the build version",
		syntax = "noko --version", example = "noko --version",
		effect = {}, effect_in = "prints one line", grant = .None, condition = "none",
		offline = "itself", limit = "no operands", result = .Line,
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
		effect = {.Reads_Local, .Launches}, effect_in = "reads FILE, launches agent steps", grant = .Launch, condition = "GRANT for agent steps",
		offline = `noko workflow validate --file "$FILE"; noko workflow run --help`, limit = "bounded steps and deadline", result = .Report,
	},
	.Workflow_Review_Run = {
		op = .Workflow_Review_Run, id = "noko.workflow.review-run", group = .Workflow, label = "run a review workflow through a driver",
		syntax = "noko workflow review-run --verify V --review R --repair P --accept A --authorize-launch --review-driver ABS --workdir ABS --home ABS [--max-steps N] [--deadline-ms MS] FILE",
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
		syntax = "noko workflow run --store ROOT --run-id N [GRANT] [--allow-model NAME] FILE",
		example = `noko workflow run --store "$ROOT" --run-id 7 GRANT "$FILE"`,
		effect = {.Reads_Local, .Writes_Store, .Launches}, effect_in = "creates store state, launches agent steps", grant = .Store_Launch, condition = "private ROOT; GRANT for agent steps; one distinct --allow-model needs an explicit base",
		offline = `noko workflow validate --file "$FILE"; noko workflow run --help`, limit = "run id N is a positive decimal", result = .Report,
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
		syntax = "noko workflow resume --store ROOT --run-id N [GRANT] [--allow-model NAME]",
		example = `noko workflow resume --store "$ROOT" --run-id 7 GRANT`,
		effect = {.Reads_Store, .Writes_Store, .Launches}, effect_in = "may write the store and launch agent steps", grant = .Store_Launch, condition = "private ROOT; repeat the matching GRANT to launch",
		offline = `noko workflow status --store "$ROOT" --run-id 7; noko workflow resume --help`, limit = "run id N is a positive decimal", result = .Report,
	},
	.Workflow_Model_Inspect = {
		op = .Workflow_Model_Inspect, id = "noko.workflow.model.inspect", group = .Durable, label = "read sealed model choices and history",
		syntax = "noko workflow model inspect --store ROOT --run-id N", example = `noko workflow model inspect --store "$ROOT" --run-id 7`,
		effect = {.Reads_Store}, effect_in = "reads the store", grant = .None, condition = "private ROOT",
		offline = "itself", limit = "run id N is a positive decimal", result = .Json,
	},
	.Workflow_Model_Set = {
		op = .Workflow_Model_Set, id = "noko.workflow.model.set", group = .Durable, label = "record a future per-step model choice",
		syntax = "noko workflow model set --store ROOT --run-id N --if-revision R --step STEP [--step STEP] --model NAME",
		example = `noko workflow model set --store "$ROOT" --run-id 7 --if-revision 0 --step review --model "$MODEL"`,
		effect = {.Reads_Store, .Writes_Store}, effect_in = "records a choice for future steps, never launches", grant = .Store_Write, condition = "private ROOT; current revision R; sealed base or alternate model",
		offline = `noko workflow model inspect --store "$ROOT" --run-id 7; noko workflow model set --help`, limit = "each --step distinct", result = .Json,
	},
	.Ai_Run = {
		op = .Ai_Run, id = "noko.ai.run", group = .Agent, label = "run one authorized agent turn",
		syntax = "noko ai run --authorize-launch --claude ABS --workdir ABS --home ABS [--model NAME] --prompt-stdin",
		example = `noko ai run --authorize-launch --claude "$CLAUDE" --workdir "$WORK" --home "$HOME_DIR" --prompt-stdin < "$PROMPT"`,
		example2 = `noko ai run --authorize-launch --codex "$CODEX" --workdir "$WORK" --home "$WORK/empty-home" --model "$MODEL" --trusted-profile --prompt-stdin < "$PROMPT"`,
		effect = {.Launches}, effect_in = "launches one agent turn, reads the prompt on stdin", grant = .Launch, condition = "GRANT with absolute paths; trust conditions in noko ai run --help",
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
}

// Number of shipped entries.
count :: proc "contextless" () -> int {
	return len(Operation)
}

// Entry by position, by value. ok is false for any index out of range.
at :: proc "contextless" (index: int) -> (e: Entry, ok: bool) {
	if index < 0 || index >= len(Operation) {
		return {}, false
	}
	return TABLE[Operation(index)], true
}

// Exact, byte-for-byte match of the qualified ID. Prefixes, case variants,
// labels and empty keys miss.
lookup :: proc "contextless" (qualified_id: string) -> (e: Entry, ok: bool) {
	for op in Operation {
		if TABLE[op].id == qualified_id {
			return TABLE[op], true
		}
	}
	return {}, false
}
