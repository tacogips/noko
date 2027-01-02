#+build darwin
package main

// `noko instance reload|run|executions|cancel`
// (docs/migration/noko-local-instance-execution.md). This file composes the
// private store of odin/instances, the pure decision of odin/instanceexecution
// and the durable run path of odin/runhost. It adds no scheduler or grant.

import ins "../../instances"
import x "../../instanceexecution"
import pdfcli "../../pdfcli"
import rh "../../runhost"
import "core:fmt"
import "core:mem"
import "core:strconv"
import "core:strings"
import host "../../instancehost"
import app "../../appmodel"
import il "../../instanceexecution/local"

INSTANCE_HELP_RELOAD :: `usage: noko instance reload --store ROOT --profile P --scope user|project --identity I --if-revision R --definition FILE
Select the definition run will execute. FILE is an absolute private file with the
instance workflow id. Literal and assistant agent steps are accepted; questions,
advisory steps, dependencies and reviewers are not. The stored node settings are
applied or the reload is refused by name. Applied: agentSandbox per agent node;
model, executionBackend and effort medium when one grant satisfies every agent
node; workingDirectory when it equals the grant workdir. Refused: environment
variables, file and resolution, default variables, nodePatches.sandbox and other
efforts. The first reload must match the definition given to create.
example: noko instance reload --store /private/store --profile local --scope user --identity nightly --if-revision 1 --definition /private/report.json
`

INSTANCE_HELP_RUN :: `usage: noko instance run --store ROOT --profile P --scope user|project --identity I --if-revision R [--wait] [[--max-steps N] [--deadline-ms N] GRANT]
Run the selected definition in the foreground and print its confirmed session.
The command admits one active execution per instance and waits with or without
--wait. It exits 0 for completed and 1 for
failed or cancelled. A definition with agent nodes needs a GRANT and one without
refuses it. An agent node has full access unless the workflow or a node setting
states a level.
GRANT: the grant of noko workflow run --store
  --authorize-launch --claude EXE --workdir WD --home H [--model M]
  --authorize-launch --workdir WD --default-profile ID (--profile ID EXE PRIVATE_ROOT --grant-model M){1,3}
example: noko instance run --store /private/store --profile local --scope user --identity nightly --if-revision 1 --wait
`

INSTANCE_HELP_EXECUTIONS :: `usage: noko instance executions --store ROOT --profile P --scope user|project --identity I [--limit N]
List recorded runs, newest first. N is 1 to 100 and defaults to 100.
example: noko instance executions --store /private/store --profile local --scope user --identity nightly --limit 2
`

INSTANCE_HELP_CANCEL :: `usage: noko instance cancel --store ROOT --profile P --scope user|project --identity I --if-revision R --session S [--reason LABEL]
Request cancellation of the outstanding run S admitted at row revision R.
example: noko instance cancel --store /private/store --profile local --scope user --identity nightly --if-revision 1 --session 4 --reason "operator stop"
`

INSTANCE_EXECUTION_LIMIT :: 100

Instance_Execution_Verb :: enum u8 {
	None,
	Reload,
	Run,
	Executions,
	Cancel,
}

// Strings borrow argv.
Instance_Execution_Request :: struct {
	verb:             Instance_Execution_Verb,
	identity:         string,
	definition:       string,
	reason:           string,
	expected:         u64,
	session:          u64,
	limit:            int,
	launch:           rh.Request, // Run only, strings borrow argv
	has_launch:       bool,
}

// Test boundary of the real run. It observes and never selects an outcome.
Instance_Hooks :: struct {
	ctx:       rawptr,
	journaled: proc(ctx: rawptr),
	before: proc(ctx: rawptr, stage: host.Stage),
}

instance_execution_verb :: proc(name: string) -> Instance_Execution_Verb {
	switch name {
	case "reload":     return .Reload
	case "run":        return .Run
	case "executions": return .Executions
	case "cancel":     return .Cancel
	}
	return .None
}

// The operands after the launch target, in the documented order.
instance_execution_parse :: proc(verb: Instance_Execution_Verb, operands: []string) -> (r: Instance_Execution_Request, ok: bool) {
	rest := operands
	take :: proc(rest: ^[]string, flag: string) -> (string, bool) {
		if len(rest^) < 2 || rest^[0] != flag { return "", false }
		value := rest^[1]
		rest^ = rest^[2:]
		return value, true
	}
	r.verb, r.limit = verb, INSTANCE_EXECUTION_LIMIT
	r.identity = take(&rest, "--identity") or_return
	if !ins.public_id(r.identity) { return }
	switch verb {
	case .Reload:
		revision := take(&rest, "--if-revision") or_return
		r.expected = ins.parse_revision(revision) or_return
		r.definition = take(&rest, "--definition") or_return
		if !ins.path_ok(r.definition) { return }
	case .Run:
		revision := take(&rest, "--if-revision") or_return
		r.expected = ins.parse_revision(revision) or_return
		// A foreground run always waits.
		if len(rest) >= 1 && rest[0] == "--wait" { rest = rest[1:] }
		if len(rest) > 0 {
			r.launch = instance_launch_parse(rest) or_return
			r.has_launch = true
			rest = rest[len(rest):]
		}
	case .Executions:
		if len(rest) > 0 {
			text := take(&rest, "--limit") or_return
			value := ins.parse_revision(text) or_return
			if value < 1 || value > INSTANCE_EXECUTION_LIMIT { return }
			r.limit = int(value)
		}
	case .Cancel:
		revision := take(&rest, "--if-revision") or_return
		r.expected = ins.parse_revision(revision) or_return
		session := take(&rest, "--session") or_return
		r.session = rh.canonical_run_id(session) or_return
		if r.session > x.MAX_SESSION { return }
		if len(rest) > 0 {
			r.reason = take(&rest, "--reason") or_return
			if !ins.public_label(r.reason) { return }
		}
	case .None:
		return
	}
	return r, len(rest) == 0
}

@(private = "file")
refusal_names := [x.Reason]string {
	.None        = "",
	.Denied      = "Denied",
	.Not_Found   = "NotFound",
	.Stale       = "Stale",
	.Busy        = "Busy",
	.Mismatch    = "SelectionMismatch",
	.Unselected  = "Unselected",
	.Exhausted   = "Limit",
	.Settled     = "Settled",
	.Unavailable = "Unavailable",
	.Invalid     = "InvalidInput",
}

// State carried through one visitor. Everything kept is copied out of the
// projection before the lock is released.
@(private = "file")
Call :: struct {
	target:    ins.Target,
	req:       Instance_Execution_Request,
	request:   x.Request,
	refusal:   string,
	revision:  u64,
	workflow:  ins.Text,
	source:    []u8, // borrowed candidate (Reload)
	applied:   []u8, // Reload: the patched source, freed by reload_instance
	desktop: ^Instance_Desktop_Run, // lifetime: borrowed by the foreground command
	desktop_hooks: Instance_Hooks,
	desktop_run_root: string, // lifetime: borrowed only while drive_agent is on stack
	desktop_session: u64,
	desktop_created: bool,
	launch_model: string, // Run: owned copy of the chosen model, freed by run_instance
	// A pending reservation without a journal is skipped.
	rows:      [INSTANCE_EXECUTION_LIMIT + x.MAX_CONCURRENT]ins.Execution,
	count:     int,
	requested: bool,
	status:    x.Phase,
}

// A private run store per session below the pinned instance store.
@(private = "file")
session_root :: proc(target: ins.Target, session: u64) -> string {
	return fmt.tprintf("%s/run-%d", target.root, session)
}

// Apply one decision of the pure package and keep its refusal.
@(private = "file")
decide :: proc(call: ^Call, c: x.Context) -> (x.Decision, bool) {
	decision := x.decide(c, call.request)
	call.refusal = refusal_names[decision.reason]
	return decision, decision.reason == .None
}

@(private = "file")
visit_row :: proc(ctx: rawptr, p: ^ins.Key_View) -> ins.Change {
	call := (^Call)(ctx)
	if !p.live {
		call.refusal = refusal_names[.Not_Found]
		return {}
	}
	call.workflow = p.row.binding.workflow
	if p.row.revision != call.req.expected { call.refusal = refusal_names[.Stale] }
	return {}
}

@(private = "file")
visit_reload :: proc(ctx: rawptr, p: ^ins.Key_View) -> ins.Change {
	call := (^Call)(ctx)
	if p.live && p.row.binding.workflow != call.workflow {
		call.refusal = refusal_names[.Stale]
		return {}
	}
	// NotFound and Stale come from the decision before any settings are read.
	if p.live && p.row.revision == call.req.expected {
		applied, refusal := instance_apply_settings(call.source, p.configuration, p.row.env.count > 0, context.allocator)
		if refusal != "" {
			call.refusal = refusal
			return {}
		}
		call.applied = applied.source
		call.request.candidate, call.request.applied = applied.authored, applied.applied
	}
	locked, _ := host.decision_context(p, 0)
	decision, ok := decide(call, locked)
	if !ok { return {} }
	call.revision = decision.selection.revision
	return {effect = decision.effect, selection = decision.selection, source = call.applied}
}

@(private = "file")
fit_run :: proc(ctx: rawptr, p: ^ins.Key_View, decision: x.Decision) -> string {
	call := (^Call)(ctx)
	if call.desktop != nil {return fit_desktop_run(call, p, decision)}
	applied, refusal := instance_apply_settings(p.source, p.configuration, p.row.env.count > 0, context.allocator)
	defer delete(applied.source)
	switch {
	case refusal != "":
		return refusal
	case applied.authored != decision.record.selected:
		return "Corrupt"
	case string(applied.source) != string(p.source):
		return refusal_names[.Unselected]
	case applied.agents == 0 && call.req.has_launch:
		return "LaunchNotNeeded"
	case applied.agents > 0:
		return instance_run_fit(call, p)
	}
	return ""
}

// Fit the grant of this command to the saved plan. A chosen model is copied out
// of the settings arena before it is wiped.
@(private = "file")
instance_run_fit :: proc(call: ^Call, p: ^ins.Key_View) -> string {
	workspace, err := make([]u8, INSTANCE_SETTINGS_ARENA)
	if err != nil { return "Resource" }
	defer {
		mem.zero_explicit(raw_data(workspace), len(workspace))
		delete(workspace)
	}
	arena: mem.Arena
	mem.arena_init(&arena, workspace)
	refusal := instance_launch_fit(p.source, p.configuration, &call.req.launch, call.req.has_launch, mem.arena_allocator(&arena))
	if refusal != "" || call.req.launch.profile_mode { return refusal }
	model, clone_err := strings.clone(call.req.launch.grant.model)
	if clone_err != nil { return "Resource" }
	call.launch_model = model
	call.req.launch.grant.model = model
	return ""
}

// Intent and settlement are serialized by the writer lock held here.
@(private = "file")
visit_cancel :: proc(ctx: rawptr, p: ^ins.Key_View) -> ins.Change {
	call := (^Call)(ctx)
	c, _ := host.decision_context(p, call.req.session)
	root := session_root(call.target, call.req.session)
	call.request.journaled = c.target.session != 0 && rh.pinned_journaled(root, call.req.session)
	decision, ok := decide(call, c)
	if !ok { return {} }
	change := ins.Change{effect = decision.effect, record = decision.record, set_reason = decision.first}
	change.reason, _ = ins.text_make(call.req.reason)
	switch rh.pinned_cancel_checked(root, call.req.session, c.target.selected.revision, c.target.selected.instance, context.allocator) {
	case .Requested:
		call.requested, call.status = true, decision.record.phase
		return change
	case .Settled:
		phase, confirmed := host.end_phase(rh.pinned_observe(root, call.req.session, c.target.selected.revision, c.target.selected.instance))
		if !confirmed {
			call.refusal = "Indeterminate"
			return {}
		}
		// A completion that won stays. Only a confirmed cancellation reports one.
		call.requested, call.status = phase == .Cancelled, phase
		change.effect, change.record.phase = .Update, phase
		change.set_reason = decision.first && phase == .Cancelled
		return change
	case .Unavailable, .Failed:
		call.refusal = refusal_names[.Unavailable]
	}
	return {}
}

@(private = "file")
visit_list :: proc(ctx: rawptr, p: ^ins.Key_View) -> ins.Change {
	call := (^Call)(ctx)
	if !p.live {
		call.refusal = refusal_names[.Not_Found]
		return {}
	}
	#reverse for &item in p.history {
		if call.count == call.req.limit + x.MAX_CONCURRENT { break }
		if item.retired { continue }
		call.rows[call.count] = item
		call.count += 1
	}
	return {}
}

@(private = "file")
transact :: proc(call: ^Call, pin: ^ins.Root_Pin, write: bool, visit: ins.Visitor) -> bool {
	call.refusal = ""
	why := ins.execution_transact(call.target, call.req.identity, write, pin, call, visit)
	if why != .None { call.refusal = ins.error_names[why] }
	return call.refusal == ""
}

@(private = "file")
write_uint :: proc(b: ^strings.Builder, value: u64) {
	digits: [24]u8
	strings.write_string(b, strconv.write_uint(digits[:], value, 10))
}

@(private = "file")
reload_instance :: proc(call: ^Call, b: ^strings.Builder) -> int {
	pin: ins.Root_Pin
	if !transact(call, &pin, false, visit_row) { return 1 }
	source, _, why := ins.read_selection(call.req.definition, ins.text_string(&call.workflow))
	if why != .None {
		call.refusal = ins.error_names[why]
		return 1
	}
	defer delete(source)
	call.source = source
	call.request = {op = .Reload, expected = call.req.expected}
	ok := transact(call, &pin, true, visit_reload)
	call.source = nil
	defer delete(call.applied)
	if !ok { return 1 }
	strings.write_string(b, `{"identity":"`)
	strings.write_string(b, call.req.identity)
	strings.write_string(b, `","reloaded":true,"revision":"`)
	write_uint(b, call.revision)
	strings.write_string(b, `","planInstance":"`)
	instance_hex(b, call.request.applied.instance)
	strings.write_string(b, "\"}\n")
	return 0
}

@(private = "file")
drive_agent :: proc(ctx: rawptr, store, root: string, record: x.Record, source: []u8) -> (rh.Pinned_End, string) {
	call := (^Call)(ctx)
	live: rh.Launch_Live_Proc
	if call.desktop != nil {
		live = desktop_create_live
		call.desktop_run_root, call.desktop_session = root, record.session
	}
	defer call.desktop_run_root = ""
	return instance_launch_execute(store, root, record.session, source, record.selected, call.req.launch, live, call)
}

@(private = "file")
run_instance :: proc(call: ^Call, hooks: Instance_Hooks, b: ^strings.Builder) -> int {
	defer delete(call.launch_model)
	agent: host.Drive_Agent = drive_agent if call.req.has_launch else nil
	result := host.run_fresh(call.target, call.req.identity, call.req.expected, call, fit_run, agent,
		{ctx = hooks.ctx, journaled = hooks.journaled})
	call.refusal = result.failure
	if result.failure != "" {return 1}
	session, phase := result.record.session, result.record.phase
	strings.write_string(b, `{"sessionId":"`)
	write_uint(b, session)
	strings.write_string(b, `","revision":"`)
	write_uint(b, result.record.revision)
	strings.write_string(b, `","planInstance":"`)
	instance_hex(b, result.record.selected.instance)
	strings.write_string(b, `","status":"`)
	strings.write_string(b, x.phase_names[phase])
	strings.write_string(b, "\"}\n")
	return 0 if phase == .Completed else 1
}

when ODIN_TEST {
	// The journal reads of this thread's listings, by path: confirmed reads of
	// an active row and observations. No product build has these.
	@(private, thread_local)
	listing_reads, listing_observes: int
}

@(private = "file")
observe_row :: proc(root: string, record: x.Record) -> rh.Pinned_End {
	when ODIN_TEST { listing_observes += 1 }
	return rh.pinned_observe(root, record.session, record.selected.revision, record.selected.instance)
}

// What the saved run of a listed row says, read without the image lock. A
// settled row must be confirmed by its run. An active row is confirmed by one
// read of its journal against Plan_1, the revision and the instance. When that
// read fails, a starting or running reservation whose journal certainly does
// not exist yet is not listed. A cancellation needs that journal, so a
// cancelling row without one is missing evidence. Anything else is ok = false.
@(private = "file")
run_evidence :: proc(root: string, record: x.Record) -> (shown, ok: bool) {
	if !x.active(record.phase) {
		phase, confirmed := host.end_phase(observe_row(root, record))
		return true, confirmed && phase == record.phase
	}
	when ODIN_TEST { listing_reads += 1 }
	receipt, reason := rh.session_read(root, record.session)
	if reason != .None {
		// Only a definite absence hides it. An uncertain journal is not absent.
		unstarted := observe_row(root, record) == .Unstarted
		return false, unstarted && (record.phase == .Starting || record.phase == .Running)
	}
	info, decoded := rh.decode_binding_info(receipt.binding[:])
	return true, decoded && info.version == .Plan_1 && info.header.identity.definition == record.selected.revision &&
		rh.binding_policy_ok(info, record.selected.instance)
}

@(private = "file")
list_instance :: proc(call: ^Call, b: ^strings.Builder) -> int {
	pin: ins.Root_Pin
	if !transact(call, &pin, false, visit_list) { return 1 }
	strings.write_byte(b, '[')
	listed := 0
	for &item in call.rows[:call.count] {
		if listed == call.req.limit { break }
		record := item.record
		shown, ok := run_evidence(session_root(call.target, record.session), record)
		if !ok {
			call.refusal = ins.error_names[.Corrupt]
			return 1
		}
		if !shown { continue }
		if listed > 0 { strings.write_byte(b, ',') }
		listed += 1
		strings.write_string(b, `{"sessionId":"`)
		write_uint(b, record.session)
		strings.write_string(b, `","status":"`)
		strings.write_string(b, x.phase_names[record.phase])
		strings.write_string(b, `","exitCode":`)
		strings.write_string(b, "null" if x.active(record.phase) else ("0" if record.phase == .Completed else "1"))
		strings.write_string(b, `,"reason":`)
		reason := ins.text_string(&item.reason)
		if reason != "" && (record.phase == .Cancelling || record.phase == .Cancelled) {
			// Labels use a restricted alphabet and need no escaping.
			strings.write_byte(b, '"')
			strings.write_string(b, reason)
			strings.write_byte(b, '"')
		} else {
			strings.write_string(b, "null")
		}
		strings.write_byte(b, '}')
	}
	strings.write_string(b, "]\n")
	return 0
}

@(private = "file")
cancel_instance :: proc(call: ^Call, b: ^strings.Builder) -> int {
	pin: ins.Root_Pin
	call.request = {op = .Cancel, expected = call.req.expected, session = call.req.session}
	if !transact(call, &pin, true, visit_cancel) { return 1 }
	strings.write_string(b, `{"sessionId":"`)
	write_uint(b, call.req.session)
	strings.write_string(b, `","cancellationRequested":`)
	strings.write_string(b, "true" if call.requested else "false")
	strings.write_string(b, `,"status":"`)
	strings.write_string(b, x.phase_names[call.status])
	strings.write_string(b, "\"}\n")
	return 0
}

// Run one command. failure is a fixed public name and is empty when b holds the
// answer, which a failed or cancelled run also has with exit 1.
instance_execution :: proc(target: ins.Target, req: Instance_Execution_Request, hooks: Instance_Hooks, b: ^strings.Builder) -> (code: int, failure: string) {
	call, err := new(Call)
	if err != nil { return 1, ins.error_names[.Resource] }
	defer free(call)
	call.target, call.req = target, req
	switch req.verb {
	case .Reload:     code = reload_instance(call, b)
	case .Run:        code = run_instance(call, hooks, b)
	case .Executions: code = list_instance(call, b)
	case .Cancel:     code = cancel_instance(call, b)
	case .None:       return 1, ins.error_names[.Invalid_Input]
	}
	return code, call.refusal
}

instance_execution_main :: proc(target: ins.Target, req: Instance_Execution_Request) -> int {
	b := strings.builder_make()
	defer strings.builder_destroy(&b)
	code, failure := instance_execution(target, req, {}, &b)
	if failure != "" {
		_ = pdfcli.write_all(.Err, "noko: instance: ")
		_ = pdfcli.write_all(.Err, failure)
		_ = pdfcli.write_all(.Err, "\n")
		return 1
	}
	if !pdfcli.write_all(.Out, strings.to_string(b)) {
		_ = pdfcli.write_all(.Err, "noko: instance: IO\n")
		return 1
	}
	return code
}

// The private command adapter supplies the already authenticated owner and
// original deadline to these synchronous callbacks. No desktop flag is public.
Instance_Desktop_Run :: struct {
	choice: app.Desktop_Choice,
	home: string, // the invocation HOME, pinned by the authenticated owner
	user: rawptr,
	alive: proc(user: rawptr) -> bool,
	cooperative: proc(user: rawptr) -> bool,
	prepare, reserved: proc(user: rawptr, record: x.Record) -> bool,
	// Revalidates the configured routes and models against the admitted choice.
	models_current: proc(user: rawptr, launch: ^rh.Request) -> bool,
}

@(private = "file")
desktop_create_live :: proc(ctx: rawptr) -> bool {
	call := (^Call)(ctx)
	d := call.desktop
	if d == nil {return false}
	if call.desktop_created && d.cooperative != nil {return d.cooperative(d.user)}
	if !d.alive(d.user) {return false}
	// The runhost calls this hook from its cooperative polling loop as
	// well as the create guard. After creation, its dispatch guard owns
	// executable and route pin checks.
	if call.desktop_created {return true}
	if rh.pinned_journaled(call.desktop_run_root, call.desktop_session) {
		call.desktop_created = true
		return true
	}
	if d.models_current != nil && !d.models_current(d.user, &call.req.launch) {return false}
	review: il.Review
	digest, ok := il.grant_commitment(d.home, &d.choice.instance, &call.req.launch, &review)
	return ok && digest == d.choice.grant && d.alive(d.user)
}

@(private = "file")
fit_desktop_run :: proc(call: ^Call, p: ^ins.Key_View, decision: x.Decision) -> string {
	d := call.desktop
	workspace, err := make([]u8, INSTANCE_SETTINGS_ARENA)
	if err != nil {return "Resource"}
	defer {
		mem.zero_explicit(raw_data(workspace), len(workspace))
		delete(workspace)
	}
	arena: mem.Arena
	mem.arena_init(&arena, workspace)
	review: il.Review
	target := il.Target{root = call.target.root, binding = d.choice.instance, home = d.home}
	if why := il.fit_review(&target, p, decision.record, &call.req.launch, call.req.has_launch, &review, mem.arena_allocator(&arena)); why != "" {
		return why
	}
	if review.choice.preview != d.choice.preview || review.choice.grant != d.choice.grant ||
	   (call.req.has_launch && d.models_current != nil && !d.models_current(d.user, &call.req.launch)) {return "Stale"}
	if call.req.launch.has_grant {
		model, clone_err := strings.clone(call.req.launch.grant.model)
		if clone_err != nil {return "Resource"}
		call.launch_model = model
		call.req.launch.grant.model = model
	}
	return ""
}

// Parses the original public tail. The caller owns peer checks, private
// frame verification and the two durable acknowledgement phases.
instance_desktop_execute :: proc(target: ins.Target, args: []string, desktop: ^Instance_Desktop_Run, hooks: Instance_Hooks = {}) -> host.Result {
	if desktop == nil || desktop.alive == nil || !desktop.alive(desktop.user) {return {failure = "Denied"}}
	choice := &desktop.choice
	b := &choice.instance
	scope := "user" if target.scope == .User else "project"
	if len(args) < 13 || args[0] != "instance" || args[2] != "--store" || args[3] != target.root ||
	   args[4] != "--profile" || args[5] != target.profile || args[6] != "--scope" || args[7] != scope {
		return {failure = "InvalidInput"}
	}
	req, parsed := instance_execution_parse(instance_execution_verb(args[1]), args[8:])
	if !parsed {return {failure = "InvalidInput"}}
	if il.argv_digest(args) != choice.operation || target.profile != app.desktop_string(&b.profile) ||
	   target.scope != ins.Scope(b.scope) || req.identity != app.desktop_string(&b.identity) ||
	   req.expected != b.revision || b.root.inode == 0 || (b.scope != .User && b.scope != .Project) ||
	   b.birth.revision == {} || b.birth.instance == {} || choice.preview == {} {
		return {failure = "Stale"}
	}
	if req.verb == .Reload && choice.mode == .Instance_Reload {
		to := il.Target{root = target.root, binding = b^, home = desktop.home}
		return {failure = il.reload_desktop(to, args, req.definition, choice, desktop.user, desktop.alive)}
	}
	if req.verb != .Run || args[12] != "--wait" || (choice.mode != .Instance_Run && choice.mode != .Instance_Concurrent) ||
	   choice.active_count > x.MAX_CONCURRENT || choice.grant == {} {return {failure = "Denied"}}
	call, err := new(Call)
	if err != nil {return {failure = "Resource"}}
	defer free(call)
	call.target, call.req, call.desktop, call.desktop_hooks = target, req, desktop, hooks
	call.req.launch.root = target.root
	defer delete(call.launch_model)
	guard := host.Desktop_Run{
		binding = il.locked_binding(b^), next = choice.next_session,
		sessions = choice.active_sessions, count = int(choice.active_count),
		concurrent = choice.mode == .Instance_Concurrent,
		user = desktop.user, alive = desktop.alive, prepare = desktop.prepare, reserved = desktop.reserved,
	}
	agent: host.Drive_Agent = drive_agent if req.has_launch else drive_desktop_compute
	return host.run_desktop(target, req.identity, &guard, call, fit_run, agent, {ctx = hooks.ctx, journaled = hooks.journaled, before = hooks.before})
}

@(private = "file")
drive_desktop_compute :: proc(ctx: rawptr, store, root: string, record: x.Record, source: []u8) -> (rh.Pinned_End, string) {
	call := (^Call)(ctx)
	call.desktop_run_root, call.desktop_session = root, record.session
	defer call.desktop_run_root = ""
	end := rh.pinned_execute({
		root = root, run_id = record.session, source = source,
		revision = record.selected.revision, instance = record.selected.instance,
		live = desktop_create_live, ctx = call, journaled = desktop_compute_journaled,
	}, context.allocator)
	return end, "IO"
}

@(private = "file")
desktop_compute_journaled :: proc(user: rawptr) {
	call := (^Call)(user)
	h := call.desktop_hooks
	if h.journaled != nil {h.journaled(h.ctx)}
}
