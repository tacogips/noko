#+build darwin
package main

// `noko routine`: the local routine registry CLI. It records intent and reports
// simulated eligibility. It launches nothing: active routines fire only while
// noko events serve runs with their store. Parsing rejects a bad tail before any
// store or catalog access.

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:time"
import catalog "../../catalog"
import evs "../../eventsserve"
import fp "../../flowplan"
import pdfcli "../../pdfcli"
import ph "../../planhost"
import routine "../../routine"
import routinestore "../../routine/store"

ROUTINE_PRINCIPAL :: routine.LOCAL_OWNER

ROUTINE_HELP :: `usage: noko routine create --routine-store ROOT --name NAME --task TEXT --workflow ID --catalog-token SNAPSHOT --request-id R (--every Nm | --schedule "*/N * * * *") [--criteria TEXT] [--policy P] [--queue-cap N] [--concurrency-cap N]
       noko routine inspect ID --routine-store ROOT [--active A --queued Q]
       noko routine list --routine-store ROOT [--status active|disabled|completed] [--workflow ID] [--limit N]
       noko routine disable ID --routine-store ROOT --request-id R --expected-revision N
       noko routine set-status ID active|disabled --routine-store ROOT --request-id R --expected-revision N
       noko routine set-overlap-policy ID --routine-store ROOT --request-id R --expected-revision N (--policy P [--queue-cap N | --concurrency-cap N] | --clear)
       noko routine complete ID --routine-store ROOT --request-id R --expected-revision N [--note TEXT]
       noko routine delete ID --routine-store ROOT --request-id R --expected-revision N
       noko routine serve --routine-store ROOT --once --read
       noko routine serve --routine-store ROOT --once --mutate ACTION GRANTS
A local registry. Active routines fire while noko events serve runs with
--routine-store ROOT. No other command starts them. ROOT is an absolute private
(0700) directory. R is 32 lowercase hex and repeats an exact retry. N is a
divisor of 60. P is skip, cancelRunning, queue or concurrent. SNAPSHOT is the
AUTHORITY/ID/N token of the live catalog definition of ID. Completion is
terminal. See noko routine serve --help for the loopback form.
`

Routine_Verb :: enum u8 {
	Create,
	Inspect,
	List,
	Disable,
	Set_Status,
	Set_Overlap_Policy,
	Complete,
	Delete,
}

Routine_Args :: struct {
	verb:     Routine_Verb,
	root:     string,
	id:       string,
	request:  string,
	command:  routine.Command,
	intent:   bool,
	filter:   routinestore.Filter,
	simulate: bool,
	counts:   routine.Counts,
}

routine_verb :: proc(name: string) -> (Routine_Verb, bool) {
	switch name {
	case "create": return .Create, true
	case "inspect": return .Inspect, true
	case "list": return .List, true
	case "disable": return .Disable, true
	case "set-status": return .Set_Status, true
	case "set-overlap-policy": return .Set_Overlap_Policy, true
	case "complete": return .Complete, true
	case "delete": return .Delete, true
	}
	return {}, false
}

routine_status :: proc(name: string) -> (routine.Status, bool) {
	switch name {
	case "active": return .Active, true
	case "disabled": return .Disabled, true
	case "completed": return .Completed, true
	}
	return {}, false
}

routine_status_name :: proc(s: routine.Status) -> string {
	switch s {
	case .Active: return "active"
	case .Disabled: return "disabled"
	case .Completed: return "completed"
	}
	return ""
}

routine_policy :: proc(name: string) -> (routine.Policy, bool) {
	switch name {
	case "skip": return .Skip, true
	case "cancelRunning": return .Cancel_Running, true
	case "queue": return .Queue, true
	case "concurrent": return .Concurrent, true
	}
	return .None, false
}

routine_policy_name :: proc(p: routine.Policy) -> string {
	switch p {
	case .None: return ""
	case .Skip: return "skip"
	case .Cancel_Running: return "cancelRunning"
	case .Queue: return "queue"
	case .Concurrent: return "concurrent"
	}
	return ""
}

routine_verdict_name :: proc(v: routine.Verdict) -> string {
	switch v {
	case .Ineligible: return "ineligible"
	case .Start: return "start"
	case .Skip: return "skip"
	case .Replace: return "replace"
	case .Enqueue: return "enqueue"
	case .Full: return "full"
	}
	return ""
}

routine_error_name :: proc(e: routine.Error) -> string {
	switch e {
	case .None: return ""
	case .Invalid: return "invalid"
	case .Missing: return "missing"
	case .Stale: return "stale"
	case .Transition: return "transition"
	case .Unapproved: return "unapproved"
	case .Exhausted: return "exhausted"
	case .Time: return "time"
	case .Request_Conflict: return "request-conflict"
	case .Busy: return "busy"
	case .Unsafe: return "unsafe"
	case .Corrupt: return "corrupt"
	case .Missing_Store: return "missing-store"
	case .Storage: return "storage"
	case .Unknown: return "unknown"
	case .Out_Of_Memory: return "memory"
	}
	return ""
}

// Canonical positive decimal up to max(i64).
routine_decimal :: proc(s: string, allow_zero := false) -> (i64, bool) {
	if len(s) == 0 || len(s) > 19 || (s[0] == '0' && len(s) > 1) { return 0, false }
	n: i64
	for i in 0 ..< len(s) {
		c := s[i]
		if c < '0' || c > '9' || n > (max(i64) - i64(c - '0')) / 10 { return 0, false }
		n = n * 10 + i64(c - '0')
	}
	if n == 0 && !allow_zero { return 0, false }
	return n, true
}

routine_u32 :: proc(s: string, allow_zero := false) -> (u32, bool) {
	n, ok := routine_decimal(s, allow_zero)
	if !ok || n > i64(max(u32)) { return 0, false }
	return u32(n), true
}

@(private = "file")
routine_allowed :: proc(verb: Routine_Verb, flag: string) -> bool {
	if flag == "--routine-store" { return true }
	write := verb != .Inspect && verb != .List
	switch flag {
	case "--request-id": return write
	case "--expected-revision": return write && verb != .Create
	}
	#partial switch verb {
	case .Create:
		switch flag {
		case "--name", "--task", "--workflow", "--catalog-token", "--every", "--schedule", "--criteria", "--policy", "--queue-cap", "--concurrency-cap", "--deactivate-workflow-on-completion": return true
		}
	case .Inspect:
		return flag == "--active" || flag == "--queued"
	case .List:
		return flag == "--status" || flag == "--workflow" || flag == "--limit"
	case .Set_Overlap_Policy:
		return flag == "--policy" || flag == "--queue-cap" || flag == "--concurrency-cap" || flag == "--clear"
	case .Complete:
		return flag == "--note" || flag == "--bound-deactivation" || flag == "--grant-id" || flag == "--catalog-token"
	}
	return false
}

// The cap flag must match the policy it belongs to.
routine_overlap :: proc(policy_text, queue_cap, concurrency_cap: string, has_policy, has_queue, has_concurrency: bool) -> (routine.Policy, u32, bool) {
	policy := routine.Policy.None
	if has_policy {
		p, ok := routine_policy(policy_text)
		if !ok { return .None, 0, false }
		policy = p
	}
	if has_queue && (policy != .Queue || has_concurrency) { return .None, 0, false }
	if has_concurrency && policy != .Concurrent { return .None, 0, false }
	cap: u32
	if has_queue || has_concurrency {
		n, ok := routine_u32(queue_cap if has_queue else concurrency_cap)
		if !ok { return .None, 0, false }
		cap = n
	}
	return policy, cap, true
}

// Parse argv after `routine`. Strings borrow argv.
routine_parse :: proc(tail: []string) -> (out: Routine_Args, ok: bool) {
	if len(tail) == 0 { return }
	out.verb = routine_verb(tail[0]) or_return
	FLAGS :: [?]string{"--routine-store", "--request-id", "--expected-revision", "--name", "--task", "--workflow", "--catalog-token", "--every", "--schedule", "--criteria", "--policy", "--queue-cap", "--concurrency-cap", "--active", "--queued", "--status", "--limit", "--note", "--clear", "--deactivate-workflow-on-completion", "--bound-deactivation", "--grant-id"}
	flags := FLAGS
	values: [len(FLAGS)]string
	seen: [len(FLAGS)]bool
	positional: [2]string
	count := 0
	i := 1
	for i < len(tail) {
		token := tail[i]
		if strings.has_prefix(token, "--") {
			slot := -1
			for f, k in flags {
				if f == token { slot = k }
			}
			if slot < 0 || seen[slot] || !routine_allowed(out.verb, token) { return }
			seen[slot] = true
			if token == "--clear" || token == "--deactivate-workflow-on-completion" || token == "--bound-deactivation" {
				i += 1
				continue
			}
			if i + 1 >= len(tail) { return }
			values[slot] = tail[i + 1]
			i += 2
			continue
		}
		if count == len(positional) { return }
		positional[count] = token
		count += 1
		i += 1
	}
	get :: proc(names: []string, texts: []string, present: []bool, name: string) -> (string, bool) {
		for f, k in names {
			if f == name { return texts[k], present[k] }
		}
		return "", false
	}
	want := 0
	#partial switch out.verb {
	case .Inspect, .Disable, .Set_Overlap_Policy, .Complete, .Delete: want = 1
	case .Set_Status: want = 2
	}
	if count != want { return }
	root, has_root := get(flags[:], values[:], seen[:], "--routine-store")
	if !has_root || len(root) == 0 || root[0] != '/' { return }
	out.root = root
	if want > 0 {
		if !routine.hex_id_valid(positional[0]) { return }
		out.id = positional[0]
	}

	#partial switch out.verb {
	case .Inspect:
		active, has_active := get(flags[:], values[:], seen[:], "--active")
		queued, has_queued := get(flags[:], values[:], seen[:], "--queued")
		if has_active != has_queued { return }
		if has_active {
			out.counts.active = routine_u32(active, true) or_return
			out.counts.queued = routine_u32(queued, true) or_return
			out.simulate = true
		}
		return out, true
	case .List:
		out.filter.limit = routine.LIST_MAX
		if status, has := get(flags[:], values[:], seen[:], "--status"); has {
			out.filter.status = routine_status(status) or_return
			out.filter.has_status = true
		}
		if workflow, has := get(flags[:], values[:], seen[:], "--workflow"); has {
			if !routine.workflow_valid(workflow) { return }
			out.filter.workflow = workflow
		}
		if limit, has := get(flags[:], values[:], seen[:], "--limit"); has {
			n := routine_u32(limit) or_return
			if n > routine.LIST_MAX { return }
			out.filter.limit = int(n)
		}
		return out, true
	}

	request, has_request := get(flags[:], values[:], seen[:], "--request-id")
	if !has_request || !routine.hex_id_valid(request) { return }
	out.request = request
	c := &out.command
	c.target = out.id
	if out.verb != .Create {
		revision, has := get(flags[:], values[:], seen[:], "--expected-revision")
		if !has { return }
		c.expected = routine_decimal(revision) or_return
	}
	policy_text, has_policy := get(flags[:], values[:], seen[:], "--policy")
	queue_cap, has_queue := get(flags[:], values[:], seen[:], "--queue-cap")
	concurrency_cap, has_concurrency := get(flags[:], values[:], seen[:], "--concurrency-cap")

	switch out.verb {
	case .Inspect, .List:
		return
	case .Create:
		c.action = .Create
		name, has_name := get(flags[:], values[:], seen[:], "--name")
		task, has_task := get(flags[:], values[:], seen[:], "--task")
		workflow, has_workflow := get(flags[:], values[:], seen[:], "--workflow")
		token, has_token := get(flags[:], values[:], seen[:], "--catalog-token")
		every, has_every := get(flags[:], values[:], seen[:], "--every")
		schedule, has_schedule := get(flags[:], values[:], seen[:], "--schedule")
		if !has_name || !has_task || !has_workflow || !has_token || has_every == has_schedule { return }
		c.name, c.task, c.workflow = name, task, workflow
		snapshot := catalog.cli_snapshot(token) or_return
		if snapshot.id != workflow { return }
		_, out.intent = get(flags[:], values[:], seen[:], "--deactivate-workflow-on-completion")
		if out.intent {
			if _, valid := routine_bound_token(token); !valid { return }
		}
		c.authority, c.sequence = snapshot.authority, snapshot.sequence
		if has_every {
			c.step_minutes = routine.parse_every(every) or_return
		} else {
			c.step_minutes = routine.parse_schedule(schedule) or_return
		}
		c.criteria, c.has_criteria = get(flags[:], values[:], seen[:], "--criteria")
		c.policy, c.cap = routine_overlap(policy_text, queue_cap, concurrency_cap, has_policy, has_queue, has_concurrency) or_return
	case .Disable:
		c.action, c.status = .Set_Status, .Disabled
	case .Set_Status:
		c.action = .Set_Status
		c.status = routine_status(positional[1]) or_return
	case .Set_Overlap_Policy:
		c.action = .Set_Overlap
		_, clear := get(flags[:], values[:], seen[:], "--clear")
		if clear == has_policy || (clear && (has_queue || has_concurrency)) { return }
		c.policy, c.cap = routine_overlap(policy_text, queue_cap, concurrency_cap, has_policy, has_queue, has_concurrency) or_return
	case .Complete:
		c.action = .Complete
		c.note, c.has_note = get(flags[:], values[:], seen[:], "--note")
		_, bound := get(flags[:], values[:], seen[:], "--bound-deactivation")
		grant, has_grant := get(flags[:], values[:], seen[:], "--grant-id")
		token, has_token := get(flags[:], values[:], seen[:], "--catalog-token")
		if bound != has_grant || bound != has_token { return }
		if bound {
			key := routine_bound_token(token) or_return
			c.mode, c.grant_id = .Bound, grant
			c.authority, c.workflow, c.sequence = key.authority, key.id, key.sequence
		}
	case .Delete:
		c.action = .Delete
	}
	if !routine.command_valid(c^) { return }
	return out, true
}

// ---------------------------------------------------------------------------
// Catalog admission
// ---------------------------------------------------------------------------

// The catalog owner and selection stay held until routine_admission_close, so
// the dependent decision commits under them. Catalog is always taken first.
Routine_Admission :: struct {
	root:      catalog.Verified_Root,
	owner:     catalog.Owner,
	selection: catalog.Selection,
	link:          routine.Link,
	has_root:      bool,
	has_owner:     bool,
	has_selection: bool, // only the first way of admission takes one
	admitted:      bool,
}

// The optional members of a routine payload that are present and not blank.
Routine_Offer :: struct {
	criteria, instruction: bool,
}

routine_offer :: proc(criteria, instruction: string) -> Routine_Offer {
	return {
		criteria = routine.text_valid(criteria, routine.TEXT_MAX, true),
		instruction = routine.text_valid(instruction, routine.TEXT_MAX, true),
	}
}

// The value every offered name has during admission, so that the link is the
// same for create and for a later set-status active.
@(private = "file")
ROUTINE_FIXED_VALUE :: "routine"

// The names a routine offers, in the order of its payload, each with one fixed
// value. The caller deletes the array. A failed allocation gives an empty one.
routine_offered_names :: proc(offer: Routine_Offer, allocator: mem.Allocator) -> [dynamic]evs.Pair {
	out, err := make([dynamic]evs.Pair, 0, ph.MAX_INPUT_BINDINGS, allocator)
	if err != nil {
		return out
	}
	names := [?]string{
		"routineId", "routineName", "task", "completionCriteria", "instruction", "scheduledAt",
		"scheduledLocalTime", "previousScheduledAt", "previousScheduledLocalTime", "firedAt", "timezone",
	}
	for name in names {
		if (name == "completionCriteria" && !offer.criteria) || (name == "instruction" && !offer.instruction) {
			continue
		}
		append(&out, evs.Pair{name, ROUTINE_FIXED_VALUE}) // within the reserved capacity
	}
	return out
}

// A workflow with parameters cannot be selected with empty inputs. It is
// admitted when the routine offers every value that it requires.
@(private)
routine_admit_offered :: proc(a: ^Routine_Admission, actor: string, authority: [16]u8, workflow: string, sequence: i64, offer: Routine_Offer) {
	caller := catalog.Caller{principal = actor, read = true, source = true}
	detail, failure := catalog.registry_detail(&a.owner, caller, workflow, true, context.allocator, require_complete_file = true)
	if failure != .None { return }
	defer {
		mem.zero_explicit(raw_data(detail.bytes), len(detail.bytes))
		delete(detail.bytes)
		delete(detail.head.id)
	}
	if authority != a.owner.root.authority || !detail.head.active || detail.head.sequence != sequence { return }
	offered := routine_offered_names(offer, context.allocator)
	defer delete(offered)
	plan, diagnostic := ees_open_offered(detail.bytes, &offered, ph.definition_caps())
	if diagnostic.code != .None { return }
	defer fp.release(&plan)
	summary, known := fp.summary(&plan)
	if !known { return }
	a.link = routine.Link{authority = authority, sequence = sequence, revision = summary.revision, instance = summary.instance}
	a.admitted = true
}

// Select the live head at exactly the given snapshot. Any failure leaves the
// admission unadmitted. No run right is granted.
routine_admit :: proc(a: ^Routine_Admission, actor: string, authority: [16]u8, workflow: string, sequence: i64, offer: Routine_Offer) {
	a^ = {}
	access, found := catalog_cli_root(.Read, "noko: routine: ")
	if found != .Ready { return }
	a.root, a.has_root = access.root, true
	owner, err := catalog_cli_open(access, .Read, "noko: routine: ")
	if err != .None { return }
	a.owner, a.has_owner = owner, true
	routine_admit_open(a, actor, authority, workflow, sequence, offer)
}

@(private)
routine_admit_open :: proc(a: ^Routine_Admission, actor: string, authority: [16]u8, workflow: string, sequence: i64, offer: Routine_Offer) {
	snapshot := catalog.Snapshot{authority = authority, id = workflow, sequence = sequence}
	selection, serr := catalog.select_head_plan_inputs(&a.owner, catalog.Caller{principal = actor, read = true}, snapshot, {}, context.allocator)
	#partial switch serr {
	case .None:
		a.selection, a.has_selection = selection, true
		a.link = routine.Link{authority = authority, sequence = sequence, revision = selection.revision, instance = selection.instance}
		a.admitted = true
	case .Invalid_Input, .Conflict:
		routine_admit_offered(a, actor, authority, workflow, sequence, offer)
	}
}

// Tries to close an owner before the admission gives up on it.
ROUTINE_CLOSE_ATTEMPTS :: 3

// The release boundary that a ROUTINE_FAULTS build is asked to fail. A faulted
// release also prints every release it makes.
@(private = "file")
routine_release_fault :: proc() -> string {
	if routinestore.FAULTS {
		switch string(posix.getenv("NOKO_ROUTINE_FAULT")) {
		case "fail-finish": return "fail-finish"
		case "fail-close": return "fail-close"
		case "stuck-close": return "stuck-close"
		case "fail-cleanup": return "fail-cleanup"
		case "fail-roots": return "fail-roots"
		}
	}
	return ""
}

@(private = "file")
routine_release_trace :: proc(fault, what: string) {
	if fault == "" { return }
	_ = pdfcli.write_all(.Err, "routine release ")
	_ = pdfcli.write_all(.Err, what)
	_ = pdfcli.write_all(.Err, "\n")
}

@(private)
routine_admission_finish :: proc(a: ^Routine_Admission) -> bool {
	if !a.has_selection { return true }
	a.has_selection = false
	fault := routine_release_fault()
	routine_release_trace(fault, "selection")
	return catalog.finish(&a.selection) == .None && fault != "fail-finish"
}

// Release the selection, the owner and the roots, each once. The selection is
// consumed whatever finish answers. Only an owner that stays retained is tried
// again; a failed descriptor release has consumed it. An owner still retained
// after ROUTINE_CLOSE_ATTEMPTS keeps both roots in a, so a later call can try
// again; every command here handles one operation, and its exit releases them.
// False means that some release failed.
routine_admission_close :: proc(a: ^Routine_Admission) -> (released: bool) {
	fault := routine_release_fault()
	released = true
	released = routine_admission_finish(a)
	if a.has_owner {
		for attempt in 0 ..< ROUTINE_CLOSE_ATTEMPTS {
			routine_release_trace(fault, "owner")
			state := catalog.Close_State.Retained
			if fault != "stuck-close" && !(fault == "fail-close" && attempt == 0) {
				state, _ = catalog.close_checked(&a.owner)
			}
			if fault == "fail-cleanup" && state == .Closed { state = .Cleanup_Failed }
			if state != .Closed { released = false }
			if state != .Retained {
				a.has_owner = false
				break
			}
		}
		if a.has_owner { return false }
	}
	if a.has_root {
		routine_release_trace(fault, "roots")
		if !catalog_close_root_checked(a.root) || fault == "fail-roots" { released = false }
	}
	a^ = {}
	return
}

// ---------------------------------------------------------------------------
// The one write and read path of both adapters
// ---------------------------------------------------------------------------

routine_now :: proc() -> i64 {
	return time.to_unix_nanoseconds(time.now()) / 1_000_000
}

// What one write did. A commit whose catalog admission could not be released is
// neither a success nor a refusal. The same request replays its receipt. The
// zero value is Refused.
Routine_Written :: enum u8 {
	Refused, // err tells why, nothing was committed by this call
	Unreleased,
	Committed, // the only answer that returns a snapshot
}

// Receipt first, then catalog, then the writer. The receipt is checked again
// inside the transaction. The admission is released before this returns.
routine_write :: proc(root, actor, request: string, command: routine.Command, allocator := context.allocator, admin := false) -> (routinestore.Snapshot, Routine_Written, routine.Error) {
	replayed, found, rerr := routinestore.replay(root, actor, request, command, allocator, admin)
	if rerr != .None { return replayed, .Refused, rerr }
	if found { return replayed, .Committed, .None }

	admission: Routine_Admission
	#partial switch command.action {
	case .Create:
		routine_admit(&admission, actor, command.authority, command.workflow, command.sequence,
			routine_offer(command.criteria, command.instruction))
	case .Set_Status:
		if command.status == .Active {
			prior, perr := routinestore.get(root, actor, command.target, allocator, admin)
			if perr == .None {
				routine_admit(&admission, actor, prior.record.link.authority, prior.record.workflow, prior.record.link.sequence,
					routine_offer(prior.record.criteria, prior.record.instruction))
				routinestore.destroy(&prior)
			}
		}
	}
	link: ^routine.Link
	if admission.admitted { link = &admission.link }
	snap, err := routinestore.apply(root, actor, request, command, routine_now(), link, allocator, admin)
	released := routine_admission_close(&admission)
	if err != .None { return snap, .Refused, err }
	if !released {
		routinestore.destroy(&snap)
		return {}, .Unreleased, .None
	}
	return snap, .Committed, .None
}

// Read-only simulation at one host sample. The catalog is consulted only when
// the record would otherwise be due, and any failure, also of its release,
// makes it ineligible.
routine_simulate :: proc(r: routine.Record, counts: routine.Counts, actor := ROUTINE_PRINCIPAL) -> (routine.Verdict, routine.Counts) {
	now := routine_now()
	verdict, next := routine.project(r, now, true, counts)
	if verdict == .Ineligible { return verdict, next }
	admission: Routine_Admission
	routine_admit(&admission, actor, r.link.authority, r.workflow, r.link.sequence, routine_offer(r.criteria, r.instruction))
	approved := admission.admitted && admission.link == r.link
	released := routine_admission_close(&admission)
	return routine.project(r, now, approved && released, counts)
}

// ---------------------------------------------------------------------------
// Projection: one field list for both adapters. No owner, path or digest.
// ---------------------------------------------------------------------------

Routine_View :: struct {
	id, name, task, workflow, schedule, every:        string,
	criteria, status, policy, created, updated:       string,
	completed, note, revision:                        string,
	has_criteria, has_policy, has_completed, has_note: bool,
	queue_cap, concurrency_cap:                       u32, // 0 is null
	deleted, deactivate:                              bool,
	meta:                                             routine.Metadata, // GraphQL only
}

@(private = "file")
routine_time_text :: proc(ms: i64, arena := context.temp_allocator) -> string {
	out: [routine.UTC_BYTES]u8
	if !routine.format_utc(ms, &out) { return "" }
	return strings.clone(string(out[:]), arena)
}

// The text in this projection borrows the record.
@(private)
routine_view_fields :: proc(r: routine.Record) -> Routine_View {
	v := Routine_View {
		id = r.id, name = r.name, task = r.task, workflow = r.workflow,
		criteria = r.criteria, has_criteria = r.has_criteria,
		status = routine_status_name(r.status),
		policy = routine_policy_name(r.policy), has_policy = r.policy != .None,
		note = r.note, has_note = r.has_note,
		has_completed = r.status == .Completed,
		deleted = r.deleted, deactivate = r.deactivate, meta = r.meta,
	}
	if r.policy == .Queue { v.queue_cap = r.cap }
	if r.policy == .Concurrent { v.concurrency_cap = r.cap }
	return v
}

// Generated text uses the given arena.
routine_view :: proc(r: routine.Record, arena := context.temp_allocator) -> Routine_View {
	v := routine_view_fields(r)
	v.created = routine_time_text(r.created_ms, arena)
	v.updated = routine_time_text(r.updated_ms, arena)
	if v.has_completed { v.completed = routine_time_text(r.completed_ms, arena) }
	v.revision = fmt.aprintf("%d", r.revision, allocator = arena)
	v.schedule = fmt.aprintf("*/%d * * * *", r.step_minutes, allocator = arena)
	v.every = fmt.aprintf("%dm", r.step_minutes, allocator = arena)
	return v
}

@(private = "file")
routine_json_string :: proc(b: ^strings.Builder, s: string) {
	strings.write_byte(b, '"')
	for i in 0 ..< len(s) {
		c := s[i]
		switch c {
		case '"': strings.write_string(b, `\"`)
		case '\\': strings.write_string(b, `\\`)
		case '\n': strings.write_string(b, `\n`)
		case '\r': strings.write_string(b, `\r`)
		case '\t': strings.write_string(b, `\t`)
		case:
			if c < 0x20 {
				HEX := "0123456789abcdef"
				strings.write_string(b, `\u00`)
				strings.write_byte(b, HEX[c >> 4])
				strings.write_byte(b, HEX[c & 15])
			} else {
				strings.write_byte(b, c)
			}
		}
	}
	strings.write_byte(b, '"')
}

@(private)
routine_json_member :: proc(b: ^strings.Builder, name, value: string, present := true, first := false) {
	if !first { strings.write_byte(b, ',') }
	routine_json_string(b, name)
	strings.write_byte(b, ':')
	if present { routine_json_string(b, value) } else { strings.write_string(b, "null") }
}

@(private = "file")
routine_json_cap :: proc(b: ^strings.Builder, name: string, value: u32) {
	if value == 0 {
		fmt.sbprintf(b, `,"%s":null`, name)
	} else {
		fmt.sbprintf(b, `,"%s":%d`, name, value)
	}
}

// One record object without its closing brace, so inspect can add simulation.
routine_json_open :: proc(b: ^strings.Builder, v: Routine_View) {
	strings.write_byte(b, '{')
	routine_json_member(b, "id", v.id, first = true)
	routine_json_member(b, "name", v.name)
	routine_json_member(b, "task", v.task)
	routine_json_member(b, "workflow", v.workflow)
	routine_json_member(b, "schedule", v.schedule)
	routine_json_member(b, "every", v.every)
	routine_json_member(b, "completionCriteria", v.criteria, v.has_criteria)
	routine_json_member(b, "status", v.status)
	routine_json_member(b, "overlapPolicy", v.policy, v.has_policy)
	routine_json_cap(b, "queueCap", v.queue_cap)
	routine_json_cap(b, "concurrencyCap", v.concurrency_cap)
	routine_json_member(b, "createdAt", v.created)
	routine_json_member(b, "updatedAt", v.updated)
	routine_json_member(b, "completedAt", v.completed, v.has_completed)
	routine_json_member(b, "completionNote", v.note, v.has_note)
	routine_json_member(b, "revision", v.revision)
	strings.write_string(b, `,"deleted":true` if v.deleted else `,"deleted":false`)
	if v.deactivate { strings.write_string(b, `,"deactivateWorkflowOnCompletion":true`) }
}

@(private)
routine_fail :: proc(e: routine.Error) -> int {
	_ = pdfcli.write_all(.Err, "noko: routine: ")
	_ = pdfcli.write_all(.Err, routine_error_name(e))
	_ = pdfcli.write_all(.Err, "\n")
	return 1
}

@(private)
routine_emit :: proc(b: ^strings.Builder) -> int {
	strings.write_byte(b, '\n')
	return 0 if pdfcli.write_all(.Out, strings.to_string(b^)) else 1
}

routine_main :: proc(tail: []string) -> int {
	if len(tail) == 1 && tail[0] == "--help" { return 0 if pdfcli.write_all(.Out, ROUTINE_HELP) else 1 }
	if len(tail) >= 1 && tail[0] == "serve" { return routine_serve_main(tail[1:]) }
	args, ok := routine_parse(tail)
	if !ok {
		_ = pdfcli.write_all(.Err, "noko: routine: usage: noko routine --help\n")
		return 2
	}
	if args.intent || args.command.mode == .Bound { return routine_bound_main(args) }
	b := strings.builder_make()
	defer strings.builder_destroy(&b)
	#partial switch args.verb {
	case .Inspect:
		snap, err := routinestore.get(args.root, ROUTINE_PRINCIPAL, args.id)
		if err != .None { return routine_fail(err) }
		defer routinestore.destroy(&snap)
		routine_json_open(&b, routine_view(snap.record))
		if args.simulate {
			verdict, next := routine_simulate(snap.record, args.counts)
			// Braces are fmt placeholders, so they are written apart from the values.
			strings.write_string(&b, `,"simulation":{`)
			fmt.sbprintf(&b, `"decision":"%s","active":%d,"queued":%d`, routine_verdict_name(verdict), next.active, next.queued)
			strings.write_byte(&b, '}')
		}
		strings.write_byte(&b, '}')
	case .List:
		page, err := routinestore.list(args.root, ROUTINE_PRINCIPAL, args.filter)
		if err != .None { return routine_fail(err) }
		defer routinestore.destroy_page(&page)
		strings.write_string(&b, `{"routines":[`)
		for item, i in page.items {
			if i > 0 { strings.write_byte(&b, ',') }
			routine_json_open(&b, routine_view(item.record))
			strings.write_byte(&b, '}')
		}
		strings.write_string(&b, "]}")
	case:
		snap, written, err := routine_write(args.root, ROUTINE_PRINCIPAL, args.request, args.command)
		switch written {
		case .Refused: return routine_fail(err)
		case .Unreleased:
			_ = pdfcli.write_all(.Err, "noko: routine: committed-unreleased\n")
			return 1
		case .Committed:
		}
		defer routinestore.destroy(&snap)
		routine_json_open(&b, routine_view(snap.record))
		strings.write_byte(&b, '}')
	}
	return routine_emit(&b)
}
