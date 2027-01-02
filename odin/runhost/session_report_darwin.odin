#+build darwin
package runhost

// Confirmed read-only rows for `noko session export`, `logs` and `monitor`
// (docs/migration/noko-session-export-logs-monitor.md). No path here takes an
// owner or a lock, syncs, repairs, writes or launches. A run is read once,
// then read again before publication and must be unchanged. Layouts without a
// checked reader (family, derived, review and window) are refused.

import fr "../flowrun"
import rs "../runstate"
import st "../runstore"
import sr "../sessionreport"
import sv "../sessionview"
import "base:runtime"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:time"

Report_Reason :: enum u8 {None, Invalid, Missing, Corrupt, Mixed, Stale, Policy, Unsupported, Limit, IO}

REPORT_MAX_SESSIONS :: 1024

@(private)
REPORT_MAX_ATTEMPTS :: fr.MAX_BUDGET + rs.MAX_REPLACEMENTS

// What the confirmation pass must find unchanged.
@(private)
Report_Stamp :: struct {
	id, host_inode, revision: u64,
	digest:                   st.Digest,
	binding:                  [BINDING_BYTES]u8,
	// Monitored chain tip and ordered companion commitments, logs only.
	chain_tip, events:        st.Digest,
}

// Owns every row and string through one allocator. Release wipes and resets.
Report_Owner :: struct {
	allocator:  runtime.Allocator,
	runs:       [dynamic]Report_Run,
	stamps:     [dynamic]Report_Stamp, // every candidate, filtered ones included
	scanned:    bool,
	logs:       bool, // only the logs report reads event companions
}

@(private)
Report_Attempt :: struct {
	ticket:              fr.Ticket,
	attempt:             u64,
	outcome:             rs.Outcome,
	completed, replaced: bool,
	rejected:            bool, // a committed Prompt_Reject names this attempt
	recent:              sr.Recent, // watch projection from selected deltas only
}

@(private)
Report_Collector :: struct {
	items:    [REPORT_MAX_ATTEMPTS]Report_Attempt,
	n:        int,
	overflow: bool,
	events:   ^Report_Events, // nil unless a monitored logs read
}

// Scratch of one monitored logs read.
@(private)
Report_Events :: struct {
	progress: Progress_Ctx,
	join:     Events_Join,
}

@(private)
report_reason_of :: proc(r: st.Reason) -> Report_Reason {
	switch r {
	case .None: return .None
	case .Missing, .Missing_Result, .Incomplete: return .Missing
	case .Corrupt, .Bad_Result: return .Corrupt
	case .Identity_Mismatch: return .Mixed
	case .Stale, .Ownership_Lost: return .Stale
	case .Policy: return .Policy
	case .Unsupported: return .Unsupported
	case .Limit: return .Limit
	case .Invalid: return .Invalid
	case .Busy, .Frozen, .IO, .Cancelled, .Unknown_Commit: return .IO
	}
	return .IO
}

@(private)
report_code_reason :: proc(c: sv.Code) -> Report_Reason {
	switch c {
	case .Ok: return .None
	case .Missing: return .Missing
	case .Corrupt: return .Corrupt
	case .Mixed: return .Mixed
	case .Stale: return .Stale
	case .Unmonitored: return .Mixed
	case .Policy: return .Policy
	case .Unsupported: return .Unsupported
	case .Limit: return .Limit
	case .IO: return .IO
	}
	return .IO
}

// Exhaustive on purpose. A new source value must fail the build here.
@(private)
report_cause :: proc(c: rs.Cause) -> sr.Cause {
	switch c {
	case .None: return .None
	case .Succeeded: return .Succeeded
	case .Cancelled: return .Cancelled
	case .Failed: return .Failed
	case .Step_Limit: return .Step_Limit
	case .Timeout: return .Timeout
	case .Stalled: return .Stalled
	case .Ambiguous: return .Ambiguous
	case .Exhausted: return .Exhausted
	case .Internal: return .Internal
	case .Out_Of_Memory: return .Out_Of_Memory
	}
	return .Internal
}

@(private)
report_outcome :: proc(o: rs.Outcome) -> sr.Outcome {
	switch o {
	case .None: return .None
	case .Success: return .Success
	case .Failed: return .Failed
	case .Internal: return .Internal
	case .Out_Of_Memory: return .Out_Of_Memory
	case .Cancelled: return .Cancelled
	case .Timeout: return .Timeout
	case .Lost: return .Lost
	}
	return .None
}

@(private)
report_find :: proc(c: ^Report_Collector, key: rs.Key) -> ^Report_Attempt {
	for i in 0 ..< c.n {
		if c.items[i].ticket == key.ticket && c.items[i].attempt == key.attempt {return &c.items[i]}
	}
	return nil
}

// Executions exist only for a committed Dispatch, in first Dispatch order.
// The rows are provisional until the sealed read and the replay succeed.
@(private)
report_observe :: proc(ctx: rawptr, revision: u64, digest: st.Digest, record: ^rs.Record) {
	c := (^Report_Collector)(ctx)
	if c == nil {return}
	if c.events != nil {
		observe_progress(&c.events.progress, revision, digest, record)
		if record != nil {events_join_observe(&c.events.join, revision, record)}
	}
	if record == nil {return}
	key := record.event.key
	switch record.event.op {
	case .Dispatch:
		if c.n >= len(c.items) {c.overflow = true; return}
		c.items[c.n] = {ticket = key.ticket, attempt = key.attempt}
		c.n += 1
	case .Complete:
		if at := report_find(c, key); at != nil {
			at.completed, at.outcome = true, record.event.outcome
		}
	// Both records name the old attempt. A prompt retry supersedes its rejected
	// parent, and the successor appears only with its own Dispatch.
	case .Replace_Reserve, .Prompt_Retry:
		if at := report_find(c, key); at != nil {at.replaced = true}
	case .Prompt_Reject:
		if at := report_find(c, key); at != nil {at.rejected = true}
	// Neither record settles an execution. A lost dispatch stays open. A
	// reconciled one is closed as uncertain by the terminal receipt.
	case .Loss, .Reconcile:
	case .Reserve, .Progress, .Stop, .Poll, .Recover, .Park, .Answer_True, .Answer_False, .Watch_Meta:
	}
}

@(private)
report_run_release :: proc(run: ^Report_Run, a: runtime.Allocator) {
	mem.zero_explicit(raw_data(run.workflow_id), len(run.workflow_id))
	delete(run.workflow_id, a)
	for &e in run.executions {
		mem.zero_explicit(raw_data(e.step_id), len(e.step_id))
		delete(e.step_id, a)
		mem.zero_explicit(raw_data(e.events), len(e.events))
		delete(e.events, a)
	}
	mem.zero_explicit(raw_data(run.executions), len(run.executions) * size_of(Report_Execution))
	delete(run.executions, a)
	run^ = {}
}

session_report_release :: proc(o: ^Report_Owner) {
	if o == nil {return}
	for &run in o.runs {report_run_release(&run, o.allocator)}
	delete(o.runs)
	delete(o.stamps)
	o^ = {}
}

// Attempt evidence from the confirmed replayed head.
@(private)
report_disposition :: proc(head: ^rs.Workspace, at: Report_Attempt) -> (d: sr.Disposition, ok: bool) {
	if at.replaced {return .Replaced, true}
	if at.completed {return .Completed, true}
	// A rejected turn is a definitive failure without a successor yet. It
	// reports like a replaced attempt once the head confirms it: still held as
	// Rejected, or closed as Failure when the run froze first.
	if at.rejected {
		if head.terminal.cause == .None {
			for e in head.active[:head.active_n] {
				if e.key.ticket == at.ticket && e.key.attempt == at.attempt && e.phase == .Rejected {return .Replaced, true}
			}
			return .Replaced, false
		}
		index := int(at.ticket.serial)
		if index < 1 || index > len(head.receipts) {return .Replaced, false}
		failed := head.receipts[index - 1]
		return .Replaced, failed.disposition == .Failure && failed.ticket == at.ticket && failed.attempt == at.attempt
	}
	if head.terminal.cause == .None {
		for e in head.active[:head.active_n] {
			if e.key.ticket == at.ticket && e.key.attempt == at.attempt && e.phase == .Dispatched {return .Open, true}
		}
		return .Open, false
	}
	serial := int(at.ticket.serial)
	if serial < 1 || serial > len(head.receipts) {return .Closed_Uncertain, false}
	closed := head.receipts[serial - 1]
	return .Closed_Uncertain, closed.disposition == .Uncertain && closed.ticket == at.ticket && closed.attempt == at.attempt
}

@(private)
report_project :: proc(run: ^Report_Run, id: u64, workflow: string, plan: ^fr.Plan, head: ^rs.Workspace, revision: u64, col: ^Report_Collector, a: runtime.Allocator, watch_logs := false) -> Report_Reason {
	cause := report_cause(head.terminal.cause)
	run.id = id
	run.status = sr.session_status(cause, revision == 1, head.wait.phase == .Pending)
	name, nerr := strings.clone(workflow, a)
	if nerr != nil {return .Limit}
	run.workflow_id = name
	execs, eerr := make([]Report_Execution, col.n, a)
	if eerr != nil {return .Limit}
	run.executions = execs
	for i in 0 ..< col.n {
		at := col.items[i]
		d, found := report_disposition(head, at)
		if !found {return .Corrupt}
		outcome := report_outcome(at.outcome) if d == .Completed else sr.Outcome.None
		status, ok := sr.execution_status(d, outcome, cause)
		if !ok {return .Corrupt}
		step, serr := strings.clone(fr.plan_step_id(plan, at.ticket.step), a)
		if serr != nil {return .Limit}
		run.executions[i] = {step_id = step, status = status}
		if watch_logs && at.recent.n > 0 {
			text, copied := report_events_text(at.recent, a)
			if !copied {return .Limit}
			run.executions[i].events, run.executions[i].has_events = text, true
		} else if col.events != nil {
			if joined := events_attempt(&col.events.join, at.ticket, at.attempt); joined != nil && joined.recent.n > 0 {
				text, copied := report_events_text(joined.recent, a)
				if !copied {return .Limit}
				run.executions[i].events = text
				run.executions[i].has_events = true
			}
		}
	}
	return .None
}

// Walk the monitored chain of the replayed head and join its companions. The
// walk owns a temporary progress state that is wiped and freed on each return.
@(private)
report_events_read :: proc(
	host: i32, device: u64, header: rs.Header, binding: []u8, fingerprint: [32]u8, summary: st.Summary,
	ev: ^Report_Events, a: runtime.Allocator,
) -> Report_Reason {
	if ev.progress.overflow {return .Limit}
	if ev.progress.head != summary.revision || ev.progress.digests[summary.revision] != summary.digest {return .Stale}
	s, err := new(Session, a)
	if err != nil {return .Limit}
	defer {
		progress_release(s)
		mem.zero_explicit(s, size_of(Session))
		free(s, a)
	}
	s.a = a
	s.host_fd, s.device, s.header = host, device, header
	if r := progress_open(s, binding, fingerprint); r != .None {return report_reason_of(r)}
	if r := progress_load_chain(host, device, s.mon, ev.progress.digests[:], summary.revision, &ev.progress, &ev.join); r != .None {
		return report_reason_of(r)
	}
	ev.join.tip = s.mon.chain.commit
	return .None
}

// Canonical compact JSON built only from the closed class names.
@(private)
report_events_text :: proc(recent: sr.Recent, a: runtime.Allocator) -> (text: string, ok: bool) {
	// The longest element is one comma and {"kind":"snapshot"}.
	buf: [2 + sr.RECENT_EVENT_LIMIT * 24]u8
	defer mem.zero_explicit(&buf, size_of(buf))
	b := Builder{buf = buf[:], ok = true}
	items := recent.items
	bput(&b, "[")
	for c, i in items[:recent.n] {
		if i > 0 {bput(&b, ",")}
		bput(&b, "{\"kind\":\"")
		bput(&b, sr.event_class_name(c))
		bput(&b, "\"}")
	}
	bput(&b, "]")
	if !b.ok {return "", false}
	owned, err := strings.clone(string(buf[:b.n]), a)
	if err != nil {return "", false}
	return owned, true
}

// One complete read of one run below the pinned root. On any failure the run
// stays zero.
@(private)
report_read_one :: proc(root_fd: i32, device: u64, root: string, id: u64, logs: bool, a: runtime.Allocator) -> (run: Report_Run, stamp: Report_Stamp, reason: Report_Reason) {
	reason = report_read_into(&run, &stamp, root_fd, device, root, id, logs, a)
	if reason != .None {
		report_run_release(&run, a)
		stamp = {}
	}
	return
}

@(private)
report_read_into :: proc(run: ^Report_Run, stamp: ^Report_Stamp, root_fd: i32, device: u64, root: string, id: u64, logs: bool, a: runtime.Allocator) -> (reason: Report_Reason) {
	name: [18]u8
	copy(name[:2], "h-")
	hex := id_hex(id)
	copy(name[2:], hex[:])
	host_name := string(name[:])
	host, hr := open_named_dir(root_fd, host_name)
	if hr != .None {reason = report_reason_of(hr); return}
	defer close_fd(host)

	// Classify the layout before any fixed-size read.
	family, unsure := entry_exists(host, FAMILY_FILE_BINDING)
	if unsure {reason = .Policy; return}
	if family {reason = .Unsupported; return}
	check := Session_Read_Check{root = root_fd, host = host, binding = -1, receipt = -1, device = device, root_path = root, host_name = host_name, binding_size = BINDING_BYTES, receipt_size = RECEIPT_BYTES, pin_fd = -1}
	defer {
		close_fd(check.binding)
		close_fd(check.receipt)
	}
	bfd, br := session_open_file(host, "binding", device, check.binding_bytes[:])
	if br != .None {reason = report_reason_of(br); return}
	check.binding = bfd
	if binding_is_window(check.binding_bytes[:]) || binding_is_derived(check.binding_bytes[:]) ||
	   string(check.binding_bytes[:8]) == BINDING_MAGIC_REVIEW {
		reason = .Unsupported
		return
	}
	rfd, er := session_open_file(host, "receipt", device, check.receipt_bytes[:])
	if er != .None {reason = report_reason_of(er); return}
	check.receipt = rfd
	if watch_binding_mode(check.binding_bytes[:]) != .Off {
		read := Watch_Readback{check = &check, run = run, stamp = stamp, logs = logs}
		return report_reason_of(watch_read_projection(&read, id, a))
	}
	receipt, info, pr := session_pair_verified(host, device, &check, id)
	if pr != .None {reason = report_reason_of(pr); return}
	defer session_check_release(&check)

	monitored := binding_is_v4(check.binding_bytes[:])
	exists, uncertain := entry_exists(host, PROGRESS_MANIFEST_NAME)
	if uncertain {reason = .Policy; return}
	if monitored && !exists {reason = .Missing; return}
	if !monitored && exists {reason = .Mixed; return}
	if !progress_mode_ok(check.binding_bytes[:], info.header) {reason = .Mixed; return}

	source, serr := make([]u8, fr.MAX_INPUT_BYTES, a)
	if serr != nil {reason = .Limit; return}
	defer {
		mem.zero_explicit(raw_data(source), len(source))
		delete(source, a)
	}
	sn, sreason := read_private_file(host, "source", source, 0, device)
	if sreason != .None {reason = report_reason_of(sreason); return}
	if sha256(source[:sn]) != info.header.identity.definition {reason = .Corrupt; return}
	admitted, qplan, acode := admit_or_question(source[:sn], true, a, info.version, info.header.commands)
	if len(acode) != 0 {
		reason = .Limit if acode == "out_of_memory" || acode == "limit" else .Unsupported
		return
	}
	defer admitted_release(&admitted)
	defer question_release(&qplan)
	if qplan != nil && info.version != .Legacy {reason = .Corrupt; return}
	pin: Maybe([32]u8)
	if check.has_pin {pin = check.pin_bytes}
	if r := check_admitted_pin(info, pin, &admitted); r != .None {reason = report_reason_of(r); return}
	plan := qplan if qplan != nil else admitted_plan(&admitted)
	workflow, has_id := workflow_id_of(source[:sn])
	if !has_id || len(workflow) == 0 {reason = .Unsupported; return}
	// An escaped identifier has no checked decoder here.
	for c in workflow {
		if c == '\\' {reason = .Unsupported; return}
	}

	col, cerr := new(Report_Collector, a)
	if cerr != nil {reason = .Limit; return}
	defer {
		mem.zero_explicit(col, size_of(Report_Collector))
		free(col, a)
	}
	events: ^Report_Events
	defer if events != nil {
		mem.zero_explicit(events, size_of(Report_Events))
		free(events, a)
	}
	if logs && monitored {
		allocated, alloc_error := new(Report_Events, a)
		if alloc_error != nil {reason = .Limit; return}
		events = allocated
		col.events = events
	}
	selected, summary, status := st.committed(root_fd, id, session_read_final_check, &check, report_observe, col)
	if status.reason != .None {reason = report_reason_of(status.reason); return}
	if r := session_stream_reason(selected, summary, info.header, receipt); r != .None {reason = report_reason_of(r); return}
	if col.overflow {reason = .Limit; return}

	wa, aerr := new(rs.Workspace, a)
	if aerr != nil {reason = .Limit; return}
	defer {
		mem.zero_explicit(wa, size_of(rs.Workspace))
		free(wa, a)
	}
	wb, berr := new(rs.Workspace, a)
	if berr != nil {reason = .Limit; return}
	defer {
		mem.zero_explicit(wb, size_of(rs.Workspace))
		free(wb, a)
	}
	rctx := Result_Ctx{host_fd = host, device = device, identity = info.header.identity}
	head, replayed, rstatus := st.committed_replay(root_fd, info.header, plan, summary.revision, summary.digest, result_reader, &rctx, wa, wb, session_read_final_check, &check)
	if rstatus.reason != .None {reason = report_reason_of(rstatus.reason); return}
	if head == nil || replayed.revision != summary.revision || replayed.digest != summary.digest || replayed.terminal != summary.terminal {
		reason = .Corrupt
		return
	}
	// Monitored evidence must be complete and pinned to the same head.
	if monitored {
		view, code := progress_view_read(root, id)
		if code != .Ok {reason = report_code_reason(code); return}
		if view.revision != summary.revision {reason = .Stale; return}
	}
	if events != nil {
		reason = report_events_read(host, device, info.header, check.binding_bytes[:], info.fingerprint, summary, events, a)
		if reason != .None {return}
	}

	reason = report_project(run, id, string(workflow), plan, head, summary.revision, col, a)
	if reason != .None {return}
	if !session_read_final_check(&check) {reason = .Stale; return}
	_, host_inode, _, _, _, _, host_ok := fd_meta(host)
	if !host_ok {reason = .IO; return}
	stamp^ = {id = id, host_inode = host_inode, revision = summary.revision, digest = summary.digest, binding = check.binding_bytes}
	if events != nil {stamp.chain_tip, stamp.events = events.join.tip, events.join.commits}
	return
}

@(private)
Report_Ids :: struct {
	hosts, journals: [REPORT_MAX_SESSIONS]u64,
	n_hosts, n_journals: int,
}

// Sixteen hexadecimal digits of either case. exact is false for an alias
// spelling that is not all lowercase.
@(private)
report_hex_id :: proc(s: string) -> (id: u64, exact, ok: bool) {
	if len(s) != 16 {return 0, false, false}
	exact = true
	for i in 0 ..< len(s) {
		c := s[i]
		d: u64
		switch c {
		case '0' ..= '9': d = u64(c - '0')
		case 'a' ..= 'f': d = u64(c - 'a') + 10
		case 'A' ..= 'F':
			d = u64(c - 'A') + 10
			exact = false
		case: return 0, false, false
		}
		id = id << 4 | d
	}
	return id, exact, true
}

// Canonical host and journal names below the pinned root, each ascending
// whatever the directory order. Unrelated names are ignored. A broken pair,
// an orphan journal or an alias refuses the whole scan.
@(private)
report_list :: proc(root_fd: i32, ids: ^Report_Ids) -> Report_Reason {
	ids.n_hosts, ids.n_journals = 0, 0
	duplicate := posix.dup(posix.FD(root_fd))
	if duplicate < 0 {return .IO}
	note_scan(i32(duplicate))
	dir := posix.fdopendir(duplicate)
	if dir == nil {
		posix.close(duplicate)
		return .IO
	}
	defer {_ = posix.closedir(dir)}
	posix.rewinddir(dir)
	for {
		rh_errno()^ = 0
		item := posix.readdir(dir)
		if item == nil {
			if rh_errno()^ != 0 {return .IO}
			break
		}
		leaf := string(cstring(rawptr(&item.d_name[0])))
		is_host := len(leaf) == 18 && (leaf[0] == 'h' || leaf[0] == 'H') && leaf[1] == '-'
		id, exact, ok := report_hex_id(leaf[2:] if is_host else leaf)
		if !ok {continue}
		if !exact || (is_host && leaf[0] != 'h') || id == 0 {return .Policy}
		added: bool
		if is_host {added = sr.sorted_insert(ids.hosts[:], &ids.n_hosts, id)}
		else {added = sr.sorted_insert(ids.journals[:], &ids.n_journals, id)}
		if !added {return .Limit}
	}
	if ids.n_hosts != ids.n_journals || ids.hosts != ids.journals {return .Corrupt}
	return .None
}

// One pass over one run or over every candidate. On failure the owner is zero.
@(private)
report_collect :: proc(o: ^Report_Owner, req: Report_Args, a: runtime.Allocator) -> Report_Reason {
	o^ = {allocator = a}
	reason := report_collect_into(o, req, a)
	if reason != .None {session_report_release(o)}
	return reason
}

@(private)
report_collect_into :: proc(o: ^Report_Owner, req: Report_Args, a: runtime.Allocator) -> Report_Reason {
	o.scanned = req.action == .Monitor
	o.logs = req.action == .Logs

	root_fd, device, inode, wr := walk_root(req.root)
	if wr != .None {return report_reason_of(wr)}
	defer close_fd(root_fd)

	ids, ierr := new(Report_Ids, a)
	if ierr != nil {return .Limit}
	defer free(ids, a)
	if o.scanned {
		if r := report_list(root_fd, ids); r != .None {return r}
	} else {
		ids.hosts[0], ids.n_hosts = req.id, 1
	}
	// Exact capacity, so no append below allocates.
	runs, rerr := make([dynamic]Report_Run, 0, ids.n_hosts, a)
	if rerr != nil {return .Limit}
	o.runs = runs
	stamps, serr := make([dynamic]Report_Stamp, 0, ids.n_hosts, a)
	if serr != nil {return .Limit}
	o.stamps = stamps
	for id in ids.hosts[:ids.n_hosts] {
		run, stamp, r := report_read_one(root_fd, device, req.root, id, o.logs, a)
		if r != .None {return r}
		if _, err := append(&o.stamps, stamp); err != nil {
			report_run_release(&run, a)
			return .Limit
		}
		keep := !o.scanned || sr.matches(req.has_workflow, run.workflow_id == req.workflow)
		if !keep {
			report_run_release(&run, a)
			continue
		}
		if _, err := append(&o.runs, run); err != nil {
			report_run_release(&run, a)
			return .Limit
		}
	}
	if !diff_root_ok(root_fd, req.root, device, inode) {return .Stale}
	return .None
}

// Read every candidate again. Membership, pinned objects, source and selected
// heads must be what the collection pass saw.
@(private)
report_confirm :: proc(o: ^Report_Owner, root: string) -> Report_Reason {
	root_fd, device, inode, wr := walk_root(root)
	if wr != .None {return report_reason_of(wr)}
	defer close_fd(root_fd)
	if o.scanned {
		ids, ierr := new(Report_Ids, o.allocator)
		if ierr != nil {return .Limit}
		defer free(ids, o.allocator)
		if r := report_list(root_fd, ids); r != .None {return r}
		if ids.n_hosts != len(o.stamps) {return .Stale}
		for stamp, i in o.stamps {
			if ids.hosts[i] != stamp.id {return .Stale}
		}
	}
	for stamp in o.stamps {
		run, again, r := report_read_one(root_fd, device, root, stamp.id, o.logs, o.allocator)
		if r != .None {return r}
		report_run_release(&run, o.allocator)
		if again != stamp {return .Stale}
	}
	if !diff_root_ok(root_fd, root, device, inode) {return .Stale}
	return .None
}

// Public typed readers. Root and selectors are borrowed only for the call.
// The rows are confirmed, or the reason is set and the owner is zero.
session_report_read :: proc(root: string, id: u64, a: runtime.Allocator) -> (owner: Report_Owner, reason: Report_Reason) {
	if id == 0 || !root_spelling_ok(root) {return {}, .Invalid}
	req := Report_Args{action = .Export, root = root, id = id}
	if r := report_collect(&owner, req, a); r != .None {return {}, r}
	if r := report_confirm(&owner, root); r != .None {
		session_report_release(&owner)
		return {}, r
	}
	return owner, .None
}

session_report_scan :: proc(root: string, has_workflow: bool, workflow: string, a: runtime.Allocator) -> (owner: Report_Owner, reason: Report_Reason) {
	if !root_spelling_ok(root) || (has_workflow && len(workflow) == 0) {return {}, .Invalid}
	req := Report_Args{action = .Monitor, root = root, has_workflow = has_workflow, workflow = workflow}
	if r := report_collect(&owner, req, a); r != .None {return {}, r}
	if r := report_confirm(&owner, root); r != .None {
		session_report_release(&owner)
		return {}, r
	}
	return owner, .None
}

@(private)
report_error_line :: proc(r: Report_Reason) -> string {
	switch r {
	case .Missing: return "noko session: error: evidence missing\n"
	case .Corrupt: return "noko session: error: evidence corrupt\n"
	case .Mixed: return "noko session: error: evidence mixed\n"
	case .Stale: return "noko session: error: evidence changed\n"
	case .Policy: return "noko session: error: store policy refused\n"
	case .Unsupported: return "noko session: error: evidence unsupported\n"
	case .Limit: return "noko session: error: limit exceeded\n"
	case .None, .Invalid, .IO: return "noko session: error: read failed\n"
	}
	return "noko session: error: read failed\n"
}

// noko session export|logs|monitor. args[0] is the action.
@(private)
session_report_main :: proc(args: []string) -> int {
	req, kind := parse_report_args(args)
	switch kind {
	case .Help:
		if !fr.native_write(.Out, report_usage(req.action)) || !fr.native_write(.Out, report_unsupported(req.action)) {
			_ = fr.native_write(.Err, "noko session: error: write failed\n")
			return 1
		}
		return 0
	case .Usage:
		_ = fr.native_write(.Err, report_usage(req.action))
		return 2
	case .Unsupported:
		_ = fr.native_write(.Err, "noko session: error: unsupported option\n")
		_ = fr.native_write(.Err, report_usage(req.action))
		return 2
	case .Ok:
	}
	a := runtime.heap_allocator()
	owner: Report_Owner
	if r := report_collect(&owner, req, a); r != .None {
		_ = fr.native_write(.Err, report_error_line(r))
		return 1
	}
	defer session_report_release(&owner)
	now := time.time_to_unix_nano(time.now())
	if req.action == .Monitor && now <= 0 {
		_ = fr.native_write(.Err, "noko session: error: clock unavailable\n")
		return 1
	}
	text, staged := session_report_render(req, owner.runs[:], now, a)
	if !staged {
		_ = fr.native_write(.Err, "noko session: error: report unavailable\n")
		return 1
	}
	defer {
		mem.zero_explicit(raw_data(text), len(text))
		delete(text, a)
	}
	confirmed := report_confirm(&owner, req.root)
	if !sr.publication(true, true, true, staged, confirmed == .None, 0) {
		_ = fr.native_write(.Err, report_error_line(confirmed))
		return 1
	}
	if len(text) > 0 && !fr.native_write(.Out, string(text)) {
		_ = fr.native_write(.Err, "noko session: error: write failed\n")
		return 1
	}
	return 0
}
