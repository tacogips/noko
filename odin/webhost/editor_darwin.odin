#+build darwin
package webhost

// The editor mount: one pinned private project, guarded copy publication and a
// process-owned executor over literal, pass and fail nodes. Production
// decisions are in ../webeditor. Nothing here starts a process or a provider:
// the agent that writes workflow drafts is behind Drafter (drafts_darwin.odin).

import "core:mem"
import "core:strings"
import "core:sys/posix"
import fr "../flowrun"
import we "../webeditor"
import ins "../instances"

// Startup authority. root is borrowed for the whole serve call.
Editor_Grant :: struct {
	root:     string,
	writable: bool,
}

// Set only by package tests to interrupt one publication.
@(private)
Fault :: enum u8 {
	None,
	Fail_Staged, // failure after staging, cleaned up
	Stop_Staged, // interruption that leaves the stage behind
	Stop_Published, // interruption after the rename
}

@(private)
Run :: struct {
	plan:   ^fr.Plan,
	sched:  fr.Sched,
	output: string, // borrows the plan
	receipt: ^Receipt_Owner,
}

@(private)
Editor :: struct {
	grant:         we.Grant,
	root:          string,
	device, inode: u64,
	registry:      ^we.Registry,
	runs:          [we.SESSIONS]Run,
	fault:         Fault,
	drafts:        Drafts,
	allocator:     mem.Allocator,
}

@(private)
identity :: proc(fd: i32) -> (device, inode: u64, ok: bool) {
	st: posix.stat_t
	if posix.fstat(posix.FD(fd), &st) != .OK {return}
	return u64(st.st_dev), u64(st.st_ino), true
}

// ROOT/NAME, traversed component by component without following links.
@(private)
open_project :: proc(root, profile: string) -> i32 {
	if !ins.path_ok(root) {return -1}
	fd := i32(posix.open("/", {.DIRECTORY, .CLOEXEC}))
	rest := root[1:]
	for fd >= 0 && len(rest) > 0 {
		end := strings.index_byte(rest, '/')
		if end < 0 {end = len(rest)}
		part := rest[:end]
		rest = rest[min(end + 1, len(rest)):]
		if part == "" {continue}
		name: [256]u8
		if part == "." || part == ".." || len(part) >= len(name) {
			close_fd(fd)
			return -1
		}
		copy(name[:], part)
		child := i32(posix.openat(posix.FD(fd), cstring(&name[0]), {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}, {}))
		close_fd(fd)
		fd = child
	}
	if fd < 0 {return -1}
	defer close_fd(fd)
	if _, ok := entry_ok(fd, MODE_DIR_PRIVATE); !ok {return -1}
	return open_dir(fd, profile, false)
}

@(private)
editor_open :: proc(grant: Editor_Grant, profile: string, generation: u64, allocator: mem.Allocator, drafter := Drafter{}) -> (^Editor, bool) {
	if !we.public_id(profile) {return nil, false}
	fd := open_project(grant.root, profile)
	if fd < 0 {return nil, false}
	defer close_fd(fd)
	device, inode, ok := identity(fd)
	if !ok {return nil, false}
	e, err := new(Editor, allocator)
	if err != nil {return nil, false}
	registry, registry_err := new(we.Registry, allocator)
	if registry_err != nil {
		free(e, allocator)
		return nil, false
	}
	we.registry_init(registry, generation, we.SESSIONS)
	e.grant = {profile, grant.writable}
	e.root, e.device, e.inode = grant.root, device, inode
	e.registry, e.allocator = registry, allocator
	e.drafts.agent = drafter
	we.draft_store_init(&e.drafts.store, profile, we.DRAFTS, we.DRAFT_TURNS, allocator)
	return e, true
}

@(private)
editor_close :: proc(e: ^Editor) {
	if e == nil {return}
	drafts_stop(e)
	we.drain(e.registry)
	for &run, slot in e.runs {
		if e.registry.sessions[slot].state == .Cancelled {receipt_cancelled(e, slot)}
		receipt_release(e, &run)
		fr.plan_release(&run.plan)
	}
	allocator := e.allocator
	mem.zero_explicit(e.registry, size_of(we.Registry))
	free(e.registry, allocator)
	free(e, allocator)
}

// The pinned project, revalidated and exclusively locked. Closing unlocks.
@(private)
editor_lock :: proc(e: ^Editor) -> (i32, we.Status) {
	fd := open_project(e.root, e.grant.profile)
	if fd < 0 {return -1, .Unavailable}
	device, inode, ok := identity(fd)
	if !ok || device != e.device || inode != e.inode {
		close_fd(fd)
		return -1, .Unavailable
	}
	if wh_flock(fd, 2 | 4) != 0 { // LOCK_EX | LOCK_NB
		close_fd(fd)
		return -1, .Conflict
	}
	return fd, .Ok
}

@(private)
open_private :: proc(parent: i32, name: string) -> (i32, we.Status) {
	cname: [256]u8
	if len(name) >= len(cname) {return -1, .Invalid}
	copy(cname[:], name)
	fd := i32(posix.openat(posix.FD(parent), cstring(&cname[0]), {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}, {}))
	if fd < 0 {
		return -1, .Missing if posix.errno() == .ENOENT else .Corrupt
	}
	if _, ok := entry_ok(fd, MODE_DIR_PRIVATE); !ok {
		close_fd(fd)
		return -1, .Corrupt
	}
	return fd, .Ok
}

// One private single-link file of at most limit bytes, opened read-only.
@(private)
read_bounded :: proc(dir: i32, name: cstring, limit: int, allocator: mem.Allocator) -> ([]u8, we.Status) {
	fd := i32(posix.openat(posix.FD(dir), name, {.NOFOLLOW, .CLOEXEC, .NONBLOCK}, {}))
	if fd < 0 {
		return nil, .Missing if posix.errno() == .ENOENT else .Corrupt
	}
	defer close_fd(fd)
	size, ok := entry_ok(fd, MODE_FILE_PRIVATE)
	if !ok || size < 0 {return nil, .Corrupt}
	if size > i64(limit) {return nil, .Too_Large}
	data, err := make([]u8, int(size), allocator)
	if err != nil {return nil, .Unavailable}
	total := 0
	for total < len(data) {
		room: int = len(data) - total
		got := posix.read(posix.FD(fd), raw_data(data[total:]), uint(room))
		if got < 0 && posix.errno() == .EINTR {continue}
		if got <= 0 {
			delete(data, allocator)
			return nil, .Corrupt
		}
		total += int(got)
	}
	return data, .Ok
}

@(private)
load_source :: proc(e: ^Editor, project: i32, source: string) -> ([]u8, we.Status) {
	sources, found := open_private(project, "sources")
	if found != .Ok {return nil, .Unavailable if found == .Missing else found}
	defer close_fd(sources)
	one, status := open_private(sources, source)
	if status != .Ok {return nil, status}
	defer close_fd(one)
	return read_bounded(one, "workflow.json", we.SOURCE_MAX, e.allocator)
}

when ODIN_TEST {
	// Compilations made by this thread.
	@(private, thread_local)
	test_compiles: int
}

@(private)
editor_compile :: proc(data: []u8, allocator: mem.Allocator) -> (^fr.Plan, fr.Code) {
	when ODIN_TEST {test_compiles += 1}
	return fr.plan_compile(data, allocator)
}

// Narrow a compiled plan to the local operations. graph borrows plan and source.
@(private)
project_graph :: proc(plan: ^fr.Plan, data: []u8, source: string, graph: ^we.Graph) -> we.Status {
	ok := we.root_id_is(data, source) && plan.n_steps <= we.STEPS_MAX
	graph^ = {}
	graph.workflow = source
	for i := 0; ok && i < plan.n_steps; i += 1 {
		step := u32(i)
		raw := &plan.steps[i]
		out := &graph.steps[i]
		out.id, out.node = fr.plan_step_id(plan, step), fr.plan_node_id(plan, step)
		ok = we.public_id(out.id) && we.public_id(out.node)
		#partial switch fr.plan_node_kind(plan, step) {
		case .Literal:
			out.kind = .Literal
			out.text = fr.plan_literal(plan, step)
		case .Pass: out.kind = .Pass
		case .Fail: out.kind = .Fail
		case: ok = false
		}
		switch raw.succ {
		case .Finish: out.succ = .Finish
		case .Local: out.succ, out.a = .Local, int(raw.a)
		case .Branch:
			out.succ, out.a, out.b = .Branch, int(raw.a), int(raw.b)
			out.equals = fr.plan_text(plan, raw.eq)
		case .Fanout: ok = false
		}
		graph.count += 1
	}
	if !ok {return .Unsupported}
	graph.entry = int(plan.entry)
	return .Ok
}

// Compile with the shared grammar and narrow it to the local operations.
// graph borrows the returned plan.
@(private)
compile_graph :: proc(e: ^Editor, data: []u8, source: string, graph: ^we.Graph) -> (^fr.Plan, we.Status) {
	plan, code := editor_compile(data, e.allocator)
	if code != .None {
		return nil, .Unavailable if code == .Out_Of_Memory else .Unsupported
	}
	if status := project_graph(plan, data, source, graph); status != .Ok {
		fr.plan_release(&plan)
		return nil, status
	}
	return plan, .Ok
}

// The verified copy of one source. record borrows data.
@(private)
Copy :: struct {
	data, base:    []u8,
	record:        we.Record,
	plan, current: ^fr.Plan,
	graph, now:    we.Graph,
}

@(private)
copy_release :: proc(e: ^Editor, c: ^Copy) {
	fr.plan_release(&c.plan)
	fr.plan_release(&c.current)
	delete(c.data, e.allocator)
	delete(c.base, e.allocator)
	free(c, e.allocator)
}

@(private)
record_name :: proc(buf: ^[we.ID_MAX + 8]u8, source, suffix: string) -> cstring {
	buf^ = {}
	n := copy(buf[:], source)
	copy(buf[n:], suffix)
	return cstring(&buf[0])
}

@(private)
load_copy :: proc(e: ^Editor, project: i32, source: string) -> (^Copy, we.Status) {
	c, err := new(Copy, e.allocator)
	if err != nil {return nil, .Unavailable}
	status := fill_copy(e, project, source, c)
	if status != .Ok {
		copy_release(e, c)
		return nil, status
	}
	return c, .Ok
}

@(private)
fill_copy :: proc(e: ^Editor, project: i32, source: string, c: ^Copy) -> we.Status {
	status: we.Status
	c.base, status = load_source(e, project, source)
	if status != .Ok {return status}
	copies, found := open_private(project, "copies")
	if found != .Ok {return .Unavailable if found == .Missing else found}
	defer close_fd(copies)
	name: [we.ID_MAX + 8]u8
	c.data, status = read_bounded(copies, record_name(&name, source, ".rec"), we.RECORD_LIMIT, e.allocator)
	if status != .Ok {return .Corrupt if status == .Too_Large else status}
	record, ok := we.decode_record(c.data)
	if !ok || record.device != e.device || record.inode != e.inode ||
	   record.profile != e.grant.profile || record.source != source {
		return .Corrupt
	}
	if string(record.base) != string(c.base) {return .Conflict}
	c.record = record
	c.plan, status = compile_graph(e, record.base, source, &c.graph)
	if status != .Ok {return status}
	// Refused storage says nothing about the copy, so it is not reported corrupt.
	switch we.derivation(&c.graph, record.base, record.current, e.allocator) {
	case .Unavailable: return .Unavailable
	case .Mismatch: return .Corrupt
	case .Match:
	}
	c.current, status = compile_graph(e, record.current, source, &c.now)
	return status
}

// Remove an abandoned stage, only when it is our private file. The caller holds
// the lock of the folder.
@(private)
recover_stage :: proc(copies: i32, stage: cstring) -> bool {
	fd := i32(posix.openat(posix.FD(copies), stage, {.NOFOLLOW, .CLOEXEC, .NONBLOCK}, {}))
	if fd < 0 {return posix.errno() == .ENOENT}
	_, ok := entry_ok(fd, MODE_FILE_PRIVATE)
	close_fd(fd)
	return ok && posix.unlinkat(posix.FD(copies), stage, {}) == .OK
}

// Stage a complete private sibling, flush, rename and sync. The caller holds
// the project lock, so the create check cannot race another writer.
@(private)
publish_copy :: proc(e: ^Editor, project: i32, record: we.Record, create: bool) -> we.Status {
	copies, found := open_private(project, "copies")
	if found != .Ok {return .Unavailable if found == .Missing else found}
	defer close_fd(copies)
	final_buf, stage_buf: [we.ID_MAX + 8]u8
	final := record_name(&final_buf, record.source, ".rec")
	stage := record_name(&stage_buf, record.source, ".stage")
	if !recover_stage(copies, stage) {return .Corrupt}
	if create {
		existing: posix.stat_t
		if posix.fstatat(posix.FD(copies), final, &existing, {.SYMLINK_NOFOLLOW}) == .OK {return .Conflict}
		if posix.errno() != .ENOENT {return .Corrupt}
	}
	data, encoded := we.encode_record(record, e.allocator)
	if !encoded {return .Too_Large}
	defer delete(data, e.allocator)
	fd := i32(posix.openat(posix.FD(copies), stage, {.WRONLY, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC}, transmute(posix.mode_t)u16(0o600)))
	if fd < 0 {return .Unavailable}
	written := posix.fchmod(posix.FD(fd), transmute(posix.mode_t)u16(0o600)) == .OK && write_fd(fd, data) && posix.fsync(posix.FD(fd)) == .OK
	closed := close_stage(fd)
	outcome := we.Publication.Staging_Failed
	if e.fault == .Stop_Staged {
		status, _ := we.publication_status(outcome)
		return status
	}
	if written && closed && e.fault != .Fail_Staged && posix.renameat(posix.FD(copies), stage, posix.FD(copies), final) == .OK {
		outcome = .Unsynced
		if e.fault != .Stop_Published && posix.fsync(posix.FD(copies)) == .OK {outcome = .Durable}
	}
	status, visible := we.publication_status(outcome)
	if !visible {_ = posix.unlinkat(posix.FD(copies), stage, {})}
	return status
}

@(private)
views_of :: proc(c: ^Copy, views: ^[we.STEPS_MAX]we.Node_View) -> bool {
	for i in 0 ..< c.graph.count {
		node := c.graph.steps[i].node
		step, ok := we.editable(&c.graph, node)
		if !ok || step != i {continue}
		choice, known := we.choice_of(&c.graph, i, c.now.steps[i].text)
		object, _, found := we.node_span(c.record.current, node)
		if !known || !found {return false}
		views[i] = {true, choice, we.asset_revision(node, c.record.current[object.lo:object.hi])}
	}
	return true
}

@(private)
op_definition :: proc(e: ^Editor, project: i32, request: ^we.Request, out: ^strings.Builder) -> we.Status {
	source := we.text(&request.source)
	views, err := new([we.STEPS_MAX]we.Node_View, e.allocator)
	if err != nil {return .Unavailable}
	defer free(views, e.allocator)
	switch we.text(&request.view) {
	case "copy":
		c, status := load_copy(e, project, source)
		if status != .Ok {return status}
		defer copy_release(e, c)
		if !views_of(c, views) {return .Corrupt}
		we.definition_body(out, &c.now, views, we.copy_revision(e.grant.profile, source, c.record.base, c.record.counter, c.record.current))
		return .Ok
	case "source":
		base, status := load_source(e, project, source)
		if status != .Ok {return status}
		defer delete(base, e.allocator)
		graph, graph_err := new(we.Graph, e.allocator)
		if graph_err != nil {return .Unavailable}
		defer free(graph, e.allocator)
		plan, compiled := compile_graph(e, base, source, graph)
		if compiled != .Ok {return compiled}
		defer fr.plan_release(&plan)
		for i in 0 ..< graph.count {
			node := graph.steps[i].node
			step, ok := we.editable(graph, node)
			if !ok || step != i {continue}
			object, _, found := we.node_span(base, node)
			if !found {return .Corrupt}
			views[i] = {true, 0, we.asset_revision(node, base[object.lo:object.hi])}
		}
		we.definition_body(out, graph, views, we.source_revision(e.grant.profile, source, base))
		return .Ok
	}
	return .Invalid
}

@(private)
op_copy :: proc(e: ^Editor, project: i32, source: string, request: ^we.Request, out: ^strings.Builder) -> we.Status {
	base, status := load_source(e, project, source)
	if status != .Ok {return status}
	defer delete(base, e.allocator)
	revision := we.source_revision(e.grant.profile, source, base)
	if we.text(&request.revision) != string(revision[:]) {return .Conflict}
	graph, err := new(we.Graph, e.allocator)
	if err != nil {return .Unavailable}
	defer free(graph, e.allocator)
	plan, compiled := compile_graph(e, base, source, graph)
	if compiled != .Ok {return compiled}
	fr.plan_release(&plan)
	record := we.Record{e.device, e.inode, 0, e.grant.profile, source, base, base}
	published := publish_copy(e, project, record, true)
	if published != .Ok {return published}
	if out != nil {we.copy_body(out, source, revision, we.copy_revision(e.grant.profile, source, base, 0, base))}
	return .Ok
}

@(private)
op_settings :: proc(e: ^Editor, project: i32, request: ^we.Request, change: we.Change, out: ^strings.Builder) -> we.Status {
	source, node := we.text(&request.source), we.text(&request.node)
	c, status := load_copy(e, project, source)
	if status != .Ok {return status}
	defer copy_release(e, c)
	known := false
	for i in 0 ..< c.graph.count {
		if c.graph.steps[i].node == node {known = true}
	}
	if !known {return .Missing}
	step, ok := we.editable(&c.graph, node)
	if !ok {return .Unsupported}
	object, _, found := we.node_span(c.record.current, node)
	current, chosen := we.choice_of(&c.graph, step, c.now.steps[step].text)
	if !found || !chosen {return .Corrupt}
	revision := we.copy_revision(e.grant.profile, source, c.record.base, c.record.counter, c.record.current)
	asset := we.asset_revision(node, c.record.current[object.lo:object.hi])
	guard := we.guard_edit(we.text(&request.revision), string(revision[:]), we.text(&request.asset), string(asset[:]))
	if guard != .Ok {return guard}
	choice, counter, planned := we.plan_change(current, c.record.counter, change)
	if planned != .Ok {return planned}
	if change.kind != .Read {
		changed, built := we.rewrite(c.record.base, c.record.current, node, c.graph.steps[step].id, choice, e.allocator)
		if !built {return .Unavailable}
		defer delete(changed, e.allocator)
		graph, err := new(we.Graph, e.allocator)
		if err != nil {return .Unavailable}
		defer free(graph, e.allocator)
		plan, compiled := compile_graph(e, changed, source, graph)
		if compiled != .Ok {return compiled}
		fr.plan_release(&plan)
		record := c.record
		record.counter, record.current = counter, changed
		published := publish_copy(e, project, record, false)
		if published != .Ok {return published}
		after, _, again := we.node_span(changed, node)
		if !again {return .Corrupt}
		revision = we.copy_revision(e.grant.profile, source, record.base, counter, changed)
		asset = we.asset_revision(node, changed[after.lo:after.hi])
	}
	if out != nil {we.settings_body(out, source, node, choice, revision, asset)}
	return .Ok
}

@(private)
new_token :: proc() -> (out: we.Token, ok: bool) {
	full: [64]u8
	if !mint_token(&full) {return}
	copy(out[:], full[:])
	mem.zero_explicit(raw_data(full[:]), len(full))
	return out, true
}

@(private)
op_launch :: proc(e: ^Editor, project: i32, request: ^we.Request, out: ^strings.Builder, label := "") -> we.Status {
	owner: ^Receipt_Owner
	if label != "" {
		prepared: we.Status
		owner, prepared = receipt_reserve(e, project, label)
		if prepared != .Ok {return prepared}
	}
	moved := false
	defer if owner != nil && !moved {free(owner, e.allocator)}
	source := we.text(&request.source)
	c, status := load_copy(e, project, source)
	if status != .Ok {return status}
	defer copy_release(e, c)
	revision := we.copy_revision(e.grant.profile, source, c.record.base, c.record.counter, c.record.current)
	if we.text(&request.revision) != string(revision[:]) {return .Conflict}
	if owner != nil {
		steps := u64(c.current.n_steps)
		if !we.fits(steps, 0, we.EXECUTIONS) ||
		   !we.fits(512, steps * we.RECEIPT_ROW_MAX, we.RECEIPT_LIMIT) ||
		   !receipt_reply_room(out, we.RECORDED_REPLY_MAX) {return .Unavailable}
		owner.snapshot.source, owner.snapshot.revision = we.small(source), revision
	}
	launch, first := new_token()
	session, second := new_token()
	if !first || !second {return .Unavailable}
	sched, ready := fr.sched_init(c.current, u64(e.registry.count) + 1, we.EXECUTIONS)
	if !ready {return .Unavailable}
	slot, reserved := we.reserve(e.registry, launch, session, source, source, revision)
	if reserved != .Accepted {return reserved}
	if owner != nil {
		owner.generation, owner.registry_slot, owner.run_id = e.registry.generation, slot, sched.run_id
		published := receipt_publish_snapshot(e, project, owner, true)
		if published != .Ok {
			e.registry.sessions[slot] = {}
			e.registry.count -= 1
			return published
		}
	}
	// The job takes the accepted snapshot.
	e.runs[slot] = {plan = c.current, sched = sched, receipt = owner}
	moved = true
	c.current = nil
	if owner == nil {
		we.launch_body(out, &e.registry.sessions[slot])
	} else {
		we.recorded_launch_body(out, &e.registry.sessions[slot], label)
	}
	return .Accepted
}

// One bounded unit of work per nonterminal job. True while work remains.
@(private)
editor_advance :: proc(e: ^Editor) -> (busy: bool) {
	if e == nil {return false}
	drafts_advance(e)
	for &run, slot in e.runs {
		if run.plan == nil {continue}
		session := &e.registry.sessions[slot]
		if !we.terminal(session.state) {
			if run.receipt == nil {
				advance_run(e, &run, slot)
			} else if !receipt_advance(e, &run, slot) {
				fr.sched_stop(&run.sched, .Cancelled)
				receipt_release(e, &run)
				_ = we.cancel(e.registry, e.registry.generation, session.session)
			}
		}
		if we.terminal(session.state) {
			receipt_release(e, &run)
			run.output = ""
			fr.plan_release(&run.plan)
		} else {
			busy = true
		}
	}
	return busy
}

@(private)
advance_run :: proc(e: ^Editor, run: ^Run, slot: int) {
	ticket, issued := fr.sched_issue(&run.sched)
	id, minted := new_token()
	owned: we.Ticket
	ok := issued && minted
	if ok {
		owned, ok = we.issue(e.registry, slot, id, fr.plan_step_id(run.plan, ticket.step), fr.plan_node_id(run.plan, ticket.step))
	}
	if !ok {
		// No work was recorded, so the job stops without inventing evidence.
		_ = we.cancel(e.registry, e.registry.generation, e.registry.sessions[slot].session)
		return
	}
	succeeded := evaluate_run(run, ticket.step)
	if succeeded {
		route := fr.plan_route(run.plan, ticket.step, transmute([]u8)run.output)
		succeeded = fr.sched_settle_success(&run.sched, ticket, route)
	} else {
		_ = fr.sched_settle_fail(&run.sched, ticket, .Failed)
	}
	_ = we.settle(e.registry, owned, succeeded, fr.sched_terminal(&run.sched))
}

@(private)
evaluate_run :: proc(run: ^Run, step: u32) -> bool {
	#partial switch fr.plan_node_kind(run.plan, step) {
	case .Literal: run.output = fr.plan_literal(run.plan, step)
	case .Pass: // the previous output passes through
	case: return false
	}
	return true
}

// Owner API only: there is no cancel route.
@(private)
editor_cancel :: proc(e: ^Editor, session: we.Token) -> bool {
	if !we.cancel(e.registry, e.registry.generation, session) {return false}
	for slot in 0 ..< e.registry.count {
		if e.registry.sessions[slot].session == session {
			receipt_cancelled(e, slot)
			break
		}
	}
	return true
}

// Decode, authorize, lock and run one matched operation. The reply body is
// appended to out, an error body replaces it on failure.
@(private)
editor_handle :: proc(e: ^Editor, route: ^we.Route, profile: string, body: []u8, out: ^strings.Builder) -> (status: int) {
	result := editor_operate(e, route, profile, body, out)
	if strings.builder_len(out^) > we.REPLY_MAX {result = .Too_Large}
	if result != .Ok && result != .Accepted {
		strings.builder_reset(out)
		we.error_body(out, result)
	}
	status, _ = we.status_http(result)
	return status
}

@(private)
editor_operate :: proc(e: ^Editor, route: ^we.Route, profile: string, body: []u8, out: ^strings.Builder) -> we.Status {
	if we.op_is_draft(route.op) {return drafts_operate(e, route, profile, body, out)}
	request: we.Request
	change: we.Change
	ok := true
	writes := false
	switch route.op {
	case .None: return .Missing
	case .Definition:
		request, ok = we.decode_request(body, {.Source_Id, .View}, {.Source_Id, .View})
	case .Editable_Copy:
		request, ok = we.decode_request(body, {.Expected_Revision}, {.Expected_Revision})
		writes = true
	case .Node_Settings:
		required := we.Fields{.Source_Id, .Node_Id, .Expected_Revision, .Expected_Asset}
		request, ok = we.decode_request(body, required + {.Choice, .Restore}, required)
		if request.present >= {.Choice, .Restore} {ok = false}
		if .Choice in request.present {change = {.Choose, request.choice}}
		if .Restore in request.present {change = {kind = .Restore}}
		writes = change.kind != .Read
	case .Launch_Start, .Recorded_Start:
		request, ok = we.decode_request(body, {.Source_Id, .Expected_Revision}, {.Source_Id, .Expected_Revision})
		writes = true
	case .Receipt_Read:
		ok = len(body) == 0
	case .Launch_Status, .Run_Evidence, .Step_Evidence:
	case .Draft_Start, .Draft_Status, .Draft_Edit, .Draft_Save, .Draft_Discard: return .Missing // handled above
	}
	if !ok || (.Source_Id in request.present && !we.public_id(we.text(&request.source))) {return .Invalid}
	if .Node_Id in request.present && !we.public_id(we.text(&request.node)) {return .Invalid}
	allowed := we.admit_request(e.grant, profile, true, writes)
	if allowed != .Ok {return allowed}
	project, locked := editor_lock(e)
	if locked != .Ok {return locked}
	defer close_fd(project)
	switch route.op {
	case .None:
	case .Definition: return op_definition(e, project, &request, out)
	case .Editable_Copy: return op_copy(e, project, we.text(&route.a), &request, out)
	case .Node_Settings: return op_settings(e, project, &request, change, out)
	case .Launch_Start: return op_launch(e, project, &request, out)
	case .Recorded_Start: return op_launch(e, project, &request, out, we.text(&route.a))
	case .Receipt_Read: return op_receipt(e, project, we.text(&route.a), out)
	case .Launch_Status:
		s, found := we.find_launch(e.registry, we.text(&route.a))
		if !found {return .Missing}
		we.launch_body(out, s)
		return .Ok
	case .Run_Evidence, .Step_Evidence:
		s, found := we.find_session(e.registry, we.text(&route.a))
		if !found {return .Missing}
		if route.op == .Run_Evidence {
			we.run_body(out, s)
			return .Ok
		}
		index, has := we.find_execution(s, we.text(&route.b))
		if !has {return .Missing}
		we.execution_body(out, s, index)
		return .Ok
	case .Draft_Start, .Draft_Status, .Draft_Edit, .Draft_Save, .Draft_Discard:
	}
	return .Missing
}
