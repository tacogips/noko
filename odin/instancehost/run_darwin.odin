#+build darwin
// Private instance execution shared by the foreground CLI and the app job.
package instancehost

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import rq "../appscreens/operations/request"
import x "../instanceexecution"
import ins "../instances"
import rh "../runhost"

SLOT_LIMIT :: 101 // at most 100 settled executions plus an outstanding one
PATH_CAP :: 4096

// Value-only identity of the current local invocation, including the implicit
// default case. It is copied into the job, never read from borrowed UI data.
Profile :: struct {
	name: ins.Text,
	revision: i64,
	implicit: bool,
}

Subject :: struct {
	profile: Profile,
	root: ins.Root_Pin,
	scope: ins.Scope,
	identity, workflow: ins.Text,
	birth: x.Digests,
}

Proposal :: struct {
	subject: Subject,
	record: x.Record,
}

// The guard checks live private invocation authority. CLI authority is already
// established by argv and its pinned store. Context is borrowed synchronously.
Guard :: struct {
	ctx: rawptr,
	check: proc(ctx: rawptr, profile: Profile) -> bool,
}

Stage :: enum u8 { Reserve, Start, Engine, Terminal, Settle, Create }

Hooks :: struct {
	ctx: rawptr,
	before: proc(ctx: rawptr, stage: Stage),
	issue: proc(ctx: rawptr, stage: Stage) -> bool,
	journaled: proc(ctx: rawptr),
}

// Fit is the CLI's existing agent and grant adapter. It borrows the locked
// view and returns a fixed diagnostic. Compute callers supply no adapter.
Fit :: #type proc(ctx: rawptr, p: ^ins.Key_View, decision: x.Decision) -> string
Drive_Agent :: #type proc(ctx: rawptr, store, root: string, record: x.Record, source: []u8) -> (rh.Pinned_End, string)

Result :: struct {
	record: x.Record,
	failure: string,
	owned: bool, // a successful reserve returned to this caller
}

REASONS := [x.Reason]string {
	.None = "", .Denied = "Denied", .Not_Found = "NotFound",
	.Stale = "Stale", .Busy = "Busy", .Mismatch = "SelectionMismatch",
	.Unselected = "Unselected", .Exhausted = "Limit", .Settled = "Settled",
	.Unavailable = "Unavailable", .Invalid = "InvalidInput",
}

decision_context :: proc(p: ^ins.Key_View, session: u64) -> (c: x.Context, retired: bool) {
	c = {authorized = true, live = p.live, row = p.row.revision, selection = p.selection,
		next = p.next, birth = {p.row.binding.revision, p.row.binding.instance}}
	for &item in p.history {
		if x.active(item.record.phase) {c.held = item.record}
		if session != 0 && item.record.session == session {c.target, retired = item.record, item.retired}
	}
	return
}

@(private)
subject_matches :: proc(s: Subject, p: ^ins.Key_View) -> bool {
	return p.live && p.row.scope == s.scope && p.row.profile == s.profile.name &&
		p.row.identity == s.identity && p.row.binding.workflow == s.workflow &&
		p.row.binding.revision == s.birth.revision && p.row.binding.instance == s.birth.instance
}

@(private)
guard_ok :: proc(g: Guard, profile: Profile) -> bool {
	return g.check != nil && g.check(g.ctx, profile)
}

@(private)
root_matches :: proc(root: string, pin: ins.Root_Pin) -> bool {
	buf: [PATH_CAP]u8
	if pin.inode == 0 || len(root) >= len(buf) {return false}
	copy(buf[:], root)
	st: posix.stat_t
	return posix.lstat(cstring(&buf[0]), &st) == .OK &&
		posix.S_ISDIR(st.st_mode) && st.st_uid == posix.geteuid() &&
		u32(transmute(posix._mode_t)st.st_mode) & 0o7777 == 0o700 && u64(u32(st.st_dev)) == pin.device && u64(st.st_ino) == pin.inode
}

@(private)
scope_target :: proc(root: string, subject: ^Subject) -> ins.Target {
	return {root, ins.text_string(&subject.profile.name), subject.scope}
}

// The same validator is used when offering Run and when deciding admission.
@(private)
compute_fit :: proc(p: ^ins.Key_View, record: x.Record) -> string {
	applied, why := apply_settings(p.source, p.configuration, p.row.env.count > 0, context.allocator)
	defer delete(applied.source)
	if strings.has_prefix(why, "Unsupported instance configuration fields: ") {return "UnsupportedSettings"}
	if why != "" {return why}
	if applied.authored != record.selected {return "Corrupt"}
	if string(applied.source) != string(p.source) || applied.applied != record.selected {return "Unselected"}
	if applied.agents != 0 {return "LaunchNotAuthorized"}
	return ""
}

Inspection :: struct {
	proposal: Proposal,
	history: [SLOT_LIMIT]x.Record,
	count: int,
	failure: string, // whole inspection
	refusal: string, // Run only
}

@(private)
Inspect_Call :: struct {
	subject: Subject,
	expected: u64,
	out: ^Inspection,
}

@(private)
visit_inspect :: proc(ctx: rawptr, p: ^ins.Key_View) -> ins.Change {
	call := (^Inspect_Call)(ctx)
	out := call.out
	if !subject_matches(call.subject, p) || p.row.revision != call.expected {
		out.failure = "Stale"
		return {}
	}
	#reverse for &item in p.history {
		if item.retired {continue}
		if out.count == len(out.history) {break}
		out.history[out.count] = item.record
		out.count += 1
	}
	c, _ := decision_context(p, 0)
	d := x.decide(c, {op = .Run, expected = call.expected})
	out.refusal = REASONS[d.reason]
	if rq.classify(.Preview, false, d.record, {}, false, d) == .Preview {
		out.refusal = compute_fit(p, d.record)
		if out.refusal == "" {out.proposal = {call.subject, d.record}}
	}
	return {}
}

inspect :: proc(root: string, subject: Subject, revision: u64, guard: Guard, out: ^Inspection) {
	out^ = {}
	if subject.root.inode == 0 || !guard_ok(guard, subject.profile) {
		out.failure = "Stale"
		return
	}
	call := Inspect_Call{subject, revision, out}
	pin := subject.root
	target := scope_target(root, &call.subject)
	why := ins.execution_transact(target, ins.text_string(&call.subject.identity), false, &pin, &call, visit_inspect)
	if why != .None || !root_matches(root, pin) || !guard_ok(guard, subject.profile) {
		out^ = {failure = ins.error_names[why] if why != .None else "Stale"}
	}
}

@(private)
Run_Call :: struct {
	target: ins.Target,
	identity: string,
	pin: ins.Root_Pin,
	proposal: Proposal,
	guard: Guard,
	intent: rq.Intent,
	consent: bool,
	local: bool,
	expected: u64,
	fit: Fit,
	fit_ctx: rawptr,
	hooks: Hooks,
	request: x.Request,
	terminal: rh.Pinned_Terminal,
	run_root: string,
	result: Result,
	desktop: ^Desktop_Run, // lifetime: borrowed by the synchronous foreground call
	source: []u8,
}

@(private)
authorized :: proc(call: ^Run_Call) -> bool {
	return root_matches(call.target.root, call.pin) &&
		(!call.local || guard_ok(call.guard, call.proposal.subject.profile)) &&
		(call.desktop == nil || desktop_alive(call.desktop))
}

@(private)
issued :: proc(call: ^Run_Call, stage: Stage) -> bool {
	return call.hooks.issue == nil || call.hooks.issue(call.hooks.ctx, stage)
}

@(private)
visit_reserve :: proc(ctx: rawptr, p: ^ins.Key_View) -> ins.Change {
	call := (^Run_Call)(ctx)
	c, retired := decision_context(p, call.proposal.record.session)
	request := x.Request{op = .Run, expected = call.expected}
	d := x.decide(c, request)
	if call.desktop != nil {
		frozen := call.desktop
		cohort := active_cohort(p)
		if !authorized(call) || !desktop_matches(frozen.binding, p) || p.next != frozen.next ||
		   cohort.sessions != frozen.sessions || cohort.count != frozen.count || cohort.inconsistent {
			call.result.failure = "Stale"
			return {}
		}
		if frozen.concurrent {d = x.decide_overlap(c, request, .Concurrent_Run, cohort)}
	}
	if call.local {
		if !subject_matches(call.proposal.subject, p) || !authorized(call) {
			call.result.failure = "Stale"
			return {}
		}
		switch rq.classify(call.intent, call.consent, call.proposal.record, c.target, retired, d) {
		case .Lookup:
			call.result.record = c.target
			return {}
		case .Admit:
		case .Preview, .Stale:
			call.result.failure = "Stale"
			return {}
		}
	}
	if d.reason != .None {
		call.result.failure = REASONS[d.reason]
		return {}
	}
	if call.fit != nil {
		call.result.failure = call.fit(call.fit_ctx, p, d)
	} else {
		call.result.failure = compute_fit(p, d.record)
	}
	if call.result.failure != "" {return {}}
	buffer, err := make([]u8, len(p.source))
	if err != nil {
		call.result.failure = "Resource"
		return {}
	}
	copy(buffer, p.source)
	call.source = buffer
	if call.local && !authorized(call) {
		call.result.failure = "Stale"
		return {}
	}
	if call.desktop != nil {
		guard := call.desktop
		if !authorized(call) || !guard.prepare(guard.user, d.record) || !authorized(call) {
			call.result.failure = "AdmissionInterrupted"
			return {}
		}
	}
	call.result.record = d.record
	return {effect = d.effect, record = d.record}
}

@(private)
visit_owned :: proc(ctx: rawptr, p: ^ins.Key_View) -> ins.Change {
	call := (^Run_Call)(ctx)
	c, retired := decision_context(p, call.request.session)
	if call.local && (retired || !rq.matches(call.result.record, c.target) ||
	   !subject_matches(call.proposal.subject, p) ||
	   (call.request.op == .Start && (!authorized(call) || !p.selection.present ||
	   p.selection.revision != call.result.record.revision || string(p.source) != string(call.source)))) {
		call.result.failure = "Stale"
		return {}
	}
	if call.desktop != nil && (!rq.matches(call.result.record, c.target) ||
	   (call.request.op == .Start && (retired || !authorized(call) || !desktop_matches(call.desktop.binding, p) ||
	     string(p.source) != string(call.source)))) {
		call.result.failure = "Stale"
		return {}
	}
	if call.request.op == .Settle || call.request.op == .Abandon {
		if !root_matches(call.target.root, call.pin) {
			call.result.failure = "Indeterminate"
			return {}
		}
		t := c.target
		terminal := rh.pinned_terminal(call.run_root, t.session, t.selected.revision, t.selected.instance,
			{call.pin.device, call.pin.inode})
		phase, confirmed := end_phase(terminal.end)
		if (call.request.op == .Settle && (!confirmed || phase != call.request.outcome || terminal != call.terminal)) ||
		   (call.request.op == .Abandon && terminal.end != .Unstarted) {
			call.result.failure = "Indeterminate"
			return {}
		}
	}
	d := x.decide(c, call.request)
	call.result.failure = REASONS[d.reason]
	if d.reason != .None {return {}}
	return {effect = d.effect, record = d.record}
}

@(private)
transact :: proc(call: ^Run_Call, write: bool, visit: ins.Visitor) -> bool {
	call.result.failure = ""
	why := ins.execution_transact(call.target, call.identity, write, &call.pin, call, visit)
	if why != .None {call.result.failure = ins.error_names[why]}
	return call.result.failure == ""
}

@(private)
session_path :: proc(buf: []u8, root: string, session: u64) -> string {
	// Leave room for slash, prefix, all u64 digits and the trailing NUL.
	if len(root) == 0 || len(root) > len(buf) - 26 {return ""}
	return fmt.bprintf(buf[:len(buf)-1], "%s/run-%d", root, session)
}

@(private)
create_session :: proc(root: string, pin: ins.Root_Pin, session: u64) -> bool {
	buf: [PATH_CAP]u8
	if len(root) >= len(buf) {return false}
	copy(buf[:], root)
	dir := posix.open(cstring(&buf[0]), {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if dir < 0 {return false}
	st: posix.stat_t
	ok := posix.fstat(dir, &st) == .OK && u64(u32(st.st_dev)) == pin.device && u64(st.st_ino) == pin.inode
	if ok {
		name: [32]u8
		fmt.bprintf(name[:], "run-%d", session)
		ok = posix.mkdirat(dir, cstring(&name[0]), {.IRUSR, .IWUSR, .IXUSR}) == .OK
	}
	return posix.close(dir) == .OK && ok
}

end_phase :: proc(end: rh.Pinned_End) -> (x.Phase, bool) {
	switch end {
	case .Completed: return .Completed, true
	case .Failed: return .Failed, true
	case .Cancelled: return .Cancelled, true
	case .Unstarted, .Unconfirmed:
	}
	return .Starting, false
}

@(private)
abandon :: proc(call: ^Run_Call, root, why: string) {
	record := call.result.record
	if !root_matches(call.target.root, call.pin) ||
	   rh.pinned_terminal(root, record.session, record.selected.revision, record.selected.instance,
		{call.pin.device, call.pin.inode}).end != .Unstarted {
		call.result.failure = "Indeterminate"
		return
	}
	call.request = {op = .Abandon, session = record.session}
	if transact(call, true, visit_owned) {call.result.failure = why}
}

@(private)
drive :: proc(call: ^Run_Call, agent: Drive_Agent = nil) {
	defer {
		if len(call.source) > 0 {mem.zero_explicit(raw_data(call.source), len(call.source))}
		delete(call.source)
		call.source = nil
	}
	if call.hooks.before != nil {call.hooks.before(call.hooks.ctx, .Reserve)}
	if !issued(call, .Reserve) {
		call.result.failure = "Cancelled"
		return
	}
	write := !call.local || (call.intent == .Confirm && call.consent)
	if !transact(call, write, visit_reserve) || call.source == nil {return}
	call.result.owned = true
	record := call.result.record
	buf: [PATH_CAP]u8
	root := session_path(buf[:], call.target.root, record.session)
	call.run_root = root
	if root == "" {
		call.result.failure = "Indeterminate"
		return
	}
	if call.desktop != nil {
		guard := call.desktop
		if !guard.reserved(guard.user, record) {
			// Publication may have won while the acknowledgement was lost.
			call.result.failure = "Indeterminate"
			return
		}
		if !authorized(call) {
			abandon(call, root, "AdmissionInterrupted")
			return
		}
	}
	// Observe the reservation before the session directory exists. Start
	// remains the separate boundary immediately before the store update.
	if call.hooks.before != nil {call.hooks.before(call.hooks.ctx, .Create)}
	if !create_session(call.target.root, call.pin, record.session) {
		abandon(call, root, "IO")
		return
	}
	if call.hooks.before != nil {call.hooks.before(call.hooks.ctx, .Start)}
	if !issued(call, .Start) {
		abandon(call, root, "Cancelled")
		return
	}
	call.request = {op = .Start, session = record.session}
	if !transact(call, true, visit_owned) {
		abandon(call, root, call.result.failure)
		return
	}
	if call.hooks.before != nil {call.hooks.before(call.hooks.ctx, .Engine)}
	if !authorized(call) || !issued(call, .Engine) {
		abandon(call, root, "Cancelled")
		return
	}
	end: rh.Pinned_End
	why := "IO"
	parent := rh.Instance_Root_Pin{call.pin.device, call.pin.inode}
	if agent != nil {
		end, why = agent(call.fit_ctx, call.target.root, root, record, call.source)
	} else {
		end = rh.pinned_execute({
			root = root, run_id = record.session, source = call.source,
			parent = parent,
			revision = record.selected.revision, instance = record.selected.instance,
			ctx = call.hooks.ctx, journaled = call.hooks.journaled,
		}, context.allocator)
	}
	if end == .Unstarted {
		abandon(call, root, why)
		return
	}
	if !root_matches(call.target.root, call.pin) {
		call.result.failure = "Indeterminate"
		return
	}
	if call.hooks.before != nil {call.hooks.before(call.hooks.ctx, .Terminal)}
	terminal := rh.pinned_terminal(root, record.session, record.selected.revision, record.selected.instance, parent)
	phase, confirmed := end_phase(terminal.end)
	if !confirmed {
		call.result.failure = "Indeterminate"
		return
	}
	if call.hooks.before != nil {call.hooks.before(call.hooks.ctx, .Settle)}
	call.terminal = terminal
	call.request = {op = .Settle, session = record.session, outcome = phase}
	if transact(call, true, visit_owned) {call.result.record.phase = phase}
}

// Ordinary fresh CLI allocation, with the original caller's fit and agent adapter.
run_fresh :: proc(target: ins.Target, identity: string, expected: u64, fit_ctx: rawptr, fit: Fit, agent: Drive_Agent, hooks: Hooks) -> Result {
	call := Run_Call{target = target, identity = identity, expected = expected, fit_ctx = fit_ctx, fit = fit, hooks = hooks}
	drive(&call, agent)
	return call.result
}

// A fixed local proposal can either reserve its exact number or look up that
// number. It never falls through to an ordinary fresh allocation.
run_local :: proc(root: string, proposal: Proposal, intent: rq.Intent, consent: bool, guard: Guard, hooks: Hooks) -> Result {
	call := Run_Call{proposal = proposal, local = true, pin = proposal.subject.root,
		expected = proposal.record.revision, guard = guard, intent = intent, consent = consent, hooks = hooks}
	call.target = scope_target(root, &call.proposal.subject)
	call.identity = ins.text_string(&call.proposal.subject.identity)
	if call.pin.inode == 0 {return {failure = "Stale"}}
	drive(&call)
	return call.result
}
