// The two threads of `specialist serve` that talk to the homeserver: intake
// (sync and accept) and delivery (the outbox). Each lane has its own store
// connection and client. The main thread keeps the lease and runs the jobs.
// See docs/migration/noko-matrix.md.
package specialist_matrix

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import mx "../connectors/matrix"
import registry "../connectors/registry"
import secret "../connectors/secret"
import transport "../connectors/transport"
import sp "../specialist"
import host "../specialisthost"

// One full line without a line end. Called from both lanes; text is borrowed
// for the call.
Note_Proc :: #type proc(text: string)

// Everything is borrowed until close.
Settings :: struct {
	config:         ^mx.Config,
	root:           string, // job root
	open_directory: proc(path: string) -> i32,
	classify:       bool,
	routing:        string, // canonical object, or "" without --workflow
	position:       string, // --cursor, or ""
	test:           ^transport.Test_Setup, // nil in every command
	note:           Note_Proc,
}

Halt :: enum u32 {
	None,
	Store,
	Sync_Refused,
	Send_Refused,
	Address,
	Unreachable,
	Memory,
	Cursor_Conflict,
}

// Static text.
halt_text :: proc(h: Halt) -> string {
	switch h {
	case .None:
		return ""
	case .Store:
		return "specialist service lost its store or lease"
	case .Sync_Refused:
		return "Matrix sync was refused; check homeserver, token and --cursor"
	case .Send_Refused:
		return "Matrix refused the access token"
	case .Address:
		return "Matrix homeserver address is not allowed"
	case .Unreachable:
		return "Matrix homeserver did not answer"
	case .Memory:
		return "out of memory"
	case .Cursor_Conflict:
		return "another service moved the Matrix position; nothing was taken"
	}
	return "refused"
}

Lane_Kind :: enum u8 {
	Intake,
	Delivery,
}

Lane :: struct {
	thread:        ^thread.Thread, // owned by the main thread
	store:         host.Store, // used only by the lane while it runs
	client:        transport.Client,
	// The --once report, in the allocator of open. Read after join or stop.
	// Intake: accepted event ids and routed continuation ids. Delivery: event
	// ids of the delivered rows, in first.
	first, second: [dynamic]string,
}

// Must not move between open and close.
Lanes :: struct {
	settings: Settings,
	token:    secret.Secret,
	cancel:   transport.Cancel,
	halt:     u32, // atomic Halt; the first one stays
	hosts:    [1]string,
	lanes:    [Lane_Kind]Lane,
}

@(private)
POLL_SLICE :: 50 * time.Millisecond
@(private)
IDLE_WAIT_MS :: 250
@(private)
CANCEL_RETRY_MS :: 1000

// Passed by value to the lane thread.
@(private)
Lane_Work :: struct {
	// lifetime: owned by the frame of the caller of start, which joins the
	// thread (join, stop or close) before the value ends.
	lanes: ^Lanes,
	kind:  Lane_Kind,
	once:  bool,
}

// Copies the token and opens a store and a client for each lane. Nothing is
// left behind on failure. The caller created the store.
open :: proc(l: ^Lanes, s: Settings, token: string) -> Halt {
	l^ = {}
	l.settings = s
	family, registered := registry.find(mx.SERVICE)
	if !registered || !family.configured_host {return .Address}
	held, made := secret.make_secret(token)
	if !made {return .Memory}
	l.token = held
	l.hosts = {s.config.host}
	for kind in Lane_Kind {
		lane := &l.lanes[kind]
		lane.first = make([dynamic]string, context.allocator)
		lane.second = make([dynamic]string, context.allocator)
		store, status := host.open_store(s.root, .Write, s.open_directory)
		if status != .Ok {
			close(l)
			return .Store
		}
		lane.store = store
		if transport.client_open(&lane.client, {hosts = l.hosts[:], test = s.test}) != .None {
			close(l)
			return .Address
		}
	}
	return .None
}

// Starts one lane. once makes it do one pass and end.
start :: proc(l: ^Lanes, kind: Lane_Kind, once: bool) -> bool {
	lane := &l.lanes[kind]
	if lane.thread != nil {return false}
	lane.thread = thread.create_and_start_with_poly_data(Lane_Work{l, kind, once}, lane_main)
	return lane.thread != nil
}

done :: proc(l: ^Lanes, kind: Lane_Kind) -> bool {
	t := l.lanes[kind].thread
	return t == nil || thread.is_done(t)
}

halted :: proc(l: ^Lanes) -> Halt {
	return Halt(sync.atomic_load(&l.halt))
}

// Waits for the lane to end and releases its thread.
join :: proc(l: ^Lanes, kind: Lane_Kind) {
	lane := &l.lanes[kind]
	if lane.thread == nil {return}
	thread.destroy(lane.thread)
	lane.thread = nil
}

// Cancels both lanes and joins them. Safe to call twice.
stop :: proc(l: ^Lanes) {
	transport.cancel(&l.cancel)
	for kind in Lane_Kind {join(l, kind)}
}

// stop, then stores, clients, report lists and the token.
close :: proc(l: ^Lanes) {
	stop(l)
	for &lane in l.lanes {
		host.close_store(&lane.store)
		transport.client_close(&lane.client)
		drop_list(&lane.first)
		drop_list(&lane.second)
	}
	secret.destroy(&l.token)
}

@(private)
drop_list :: proc(list: ^[dynamic]string) {
	for item in list {delete(item, list.allocator)}
	delete(list^)
	list^ = nil
}

@(private)
set_halt :: proc(l: ^Lanes, h: Halt) {
	sync.atomic_compare_exchange_strong(&l.halt, u32(Halt.None), u32(h))
}

@(private)
cancelled :: proc(l: ^Lanes) -> bool {
	return sync.atomic_load(&l.cancel.flag) != 0
}

// Waits in slices that look at the cancel flag.
@(private)
pause :: proc(l: ^Lanes, ms: i64) {
	left := time.Duration(ms) * time.Millisecond
	for left > 0 && !cancelled(l) {
		slice := min(left, POLL_SLICE)
		time.sleep(slice)
		left -= slice
	}
}

// Appends copies. False when memory ran out.
@(private)
keep :: proc(list: ^[dynamic]string, items: []string) -> bool {
	for item in items {
		if reserve(list, len(list) + 1) != nil {return false}
		copied, failed := strings.clone(item, list.allocator)
		if failed != nil {return false}
		append(list, copied)
	}
	return true
}

// The last problem that the lane noted, so that it is not repeated.
@(private)
Problem :: struct {
	text: [160]u8,
	n:    int,
}

@(private)
emit :: proc(l: ^Lanes, text: string) {
	if l.settings.note == nil {return}
	l.settings.note(strings.concatenate({"specialist: matrix: ", text}, context.temp_allocator))
}

@(private)
problem :: proc(l: ^Lanes, p: ^Problem, text: string) {
	if string(p.text[:p.n]) == text {return}
	p.n = copy(p.text[:], text)
	emit(l, text)
}

@(private)
reason_text :: proc(what: string, status: int, code: transport.Code) -> string {
	if status != 0 {return fmt.tprintf("%s: status %d", what, status)}
	return fmt.tprintf("%s: %s", what, transport.code_text(code))
}

@(private)
address_refused :: proc(code: transport.Code) -> bool {
	return code == .Host_Refused || code == .Address_Refused
}

@(private)
lane_main :: proc(work: Lane_Work) {
	switch work.kind {
	case .Intake:
		intake(work.lanes, work.once)
	case .Delivery:
		delivery(work.lanes, work.once)
	}
}

@(private)
scope_of :: proc(l: ^Lanes) -> host.Matrix_Scope {
	return {l.settings.config.account, l.settings.config.room}
}

@(private)
session_of :: proc(l: ^Lanes, kind: Lane_Kind) -> mx.Session {
	return {config = l.settings.config, client = &l.lanes[kind].client, token = l.token, cancel = &l.cancel}
}

@(private = "file")
ROUTE_SCRATCH_BLOCK :: 64 * 1024

when ODIN_TEST {
	// A host test looks at each routed batch, with the scratch bytes it holds.
	// No product build has this.
	@(private, thread_local)
	after_route_batch: proc(l: ^Lanes, scratch_used: uint)
}

// Routes every waiting job, in batches. False after setting a halt.
@(private)
route :: proc(l: ^Lanes, once: bool) -> bool {
	if l.settings.routing == "" {return true}
	lane := &l.lanes[.Intake]
	// The ids and rows of one batch live in scratch until the next one, so a long
	// backlog costs the memory of one batch. What the caller borrowed from its
	// temporary allocator stays as it is, and once-report ids are copied into the
	// lane's list before the reset.
	scratch := runtime.Arena{backing_allocator = context.allocator, minimum_block_size = ROUTE_SCRATCH_BLOCK}
	defer runtime.arena_destroy(&scratch)
	context.temp_allocator = runtime.arena_allocator(&scratch)
	for !cancelled(l) {
		free_all(context.temp_allocator)
		ids, status := host.matrix_route_waiting(&lane.store, scope_of(l), l.settings.routing)
		if status != .Ok {
			set_halt(l, .Store)
			return false
		}
		when ODIN_TEST {if after_route_batch != nil {after_route_batch(l, scratch.total_used)}}
		if once && !keep(&lane.second, ids[:]) {
			set_halt(l, .Memory)
			return false
		}
		if len(ids) < host.MATRIX_ROUTE_BATCH {break}
	}
	return true
}

@(private)
intake_events :: proc(page: mx.Page) -> ([]host.Matrix_Event, bool) {
	events, failed := make([]host.Matrix_Event, len(page.events), context.temp_allocator)
	if failed != nil {return nil, false}
	for event, i in page.events {
		task := host.matrix_task_id(event.id)
		if task == "" {return nil, false}
		events[i] = host.Matrix_Event {
			id      = event.id,
			task_id = task,
			actor   = event.sender,
			thread  = event.thread,
			body    = event.body,
			route   = sp.matrix_route(event.body),
		}
	}
	return events, true
}

when ODIN_TEST {
	// A host test answers the poll or a send on its own thread. No product build
	// has these.
	@(private, thread_local)
	test_poll: proc(since: string) -> (mx.Page, mx.Poll_Report)
	@(private, thread_local)
	test_send: proc(txn, thread, text: string) -> mx.Send_Report
}

@(private)
send_message :: proc(l: ^Lanes, send: host.Matrix_Send) -> mx.Send_Report {
	when ODIN_TEST {if test_send != nil {return test_send(send.txn, send.thread, send.text)}}
	session := session_of(l, .Delivery)
	return mx.send(&session, send.txn, send.thread, send.text)
}

@(private)
poll_page :: proc(l: ^Lanes, since: string, wait: int) -> (mx.Page, mx.Poll_Report) {
	when ODIN_TEST {if test_poll != nil {return test_poll(since)}}
	session := session_of(l, .Intake)
	return mx.poll(&session, since, wait)
}

@(private)
Intake_State :: struct {
	positioned: bool, // --cursor has been used, or was not given
	failures:   int,
	problem:    Problem,
}

// One poll and what follows from it. False ends the lane.
@(private)
intake_step :: proc(l: ^Lanes, once: bool, state: ^Intake_State) -> bool {
	lane := &l.lanes[.Intake]
	config := l.settings.config
	key := host.matrix_position_key(config.base, config.user, config.room)
	if key == "" {
		set_halt(l, .Memory)
		return false
	}
	stored, has_stored, read := host.get_cursor(&lane.store, key)
	if read != .Ok {
		set_halt(l, .Store)
		return false
	}
	since := stored if has_stored else ""
	if !state.positioned && l.settings.position != "" {since = l.settings.position}
	wait := 0 if once || since == "" else mx.LONG_POLL_MS
	page, report := poll_page(l, since, wait)
	switch report.end {
	case .Cancelled:
		return false
	case .Halt:
		set_halt(l, .Address if address_refused(report.code) || report.code == .Invalid_Request else .Sync_Refused)
		return false
	case .Retry:
		if once {
			set_halt(l, .Unreachable)
			return false
		}
		state.failures += 1
		problem(l, &state.problem, reason_text("sync failed", report.status, report.code))
		pause(l, sp.matrix_backoff_ms(state.failures, report.retry_after_s))
		return true
	case .Page:
	}
	if since == "" {
		page.events = nil
		emit(l, "first start, only messages from now on become jobs")
	} else if page.limited {
		emit(l, "older messages were left out")
	}
	events, made := intake_events(page)
	if !made {
		set_halt(l, .Memory)
		return false
	}
	accepted := make([dynamic]string, context.temp_allocator)
	status := host.matrix_accept(&lane.store, scope_of(l), {key, stored, has_stored, page.next, events}, &accepted, l.settings.classify)
	#partial switch status {
	case .Ok:
	case .Conflict:
		// Another service moved the position and its checkpoint wins, also over
		// --cursor: the page asked from there is dropped.
		state.positioned = true
		if once {
			set_halt(l, .Cursor_Conflict)
			return false
		}
		state.failures += 1
		pause(l, sp.matrix_backoff_ms(state.failures, -1))
		return true
	case:
		set_halt(l, .Store)
		return false
	}
	state.positioned = true
	state.failures, state.problem = 0, {}
	if once && !keep(&lane.first, accepted[:]) {
		set_halt(l, .Memory)
		return false
	}
	if len(accepted) > 0 && !route(l, once) {return false}
	if once {return false}
	// A server that ignores the long poll is not asked in a tight loop.
	pause(l, IDLE_WAIT_MS)
	return true
}

@(private)
intake :: proc(l: ^Lanes, once: bool) {
	{
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		if !route(l, once) {return}
	}
	state: Intake_State
	for !cancelled(l) {
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		if !intake_step(l, once, &state) {break}
	}
}

@(private)
Delivery_State :: struct {
	failures: int, // consecutive unsuccessful sends
	problem:  Problem,
}

// One send and its settlement. False ends the lane.
@(private)
delivery_step :: proc(l: ^Lanes, once: bool, state: ^Delivery_State) -> bool {
	lane := &l.lanes[.Delivery]
	waiting, looked := host.matrix_send_waiting(&lane.store, scope_of(l))
	if looked != .Ok {
		set_halt(l, .Store)
		return false
	}
	if !waiting {
		if once {return false}
		pause(l, IDLE_WAIT_MS)
		return true
	}
	send, found, expired, begun := host.matrix_send_begin(&lane.store, scope_of(l))
	if begun != .Ok {
		set_halt(l, .Store)
		return false
	}
	if expired > 0 {emit(l, fmt.tprintf("%d deliveries are uncertain, see specialist reconcile", expired))}
	if !found {
		if expired == 0 {pause(l, IDLE_WAIT_MS)}
		return true
	}
	report := send_message(l, send)
	if report.outcome == .Sent {
		state.failures = 0
	} else {
		state.failures += 1
	}
	wait := sp.matrix_backoff_ms(state.failures, report.retry_after_s)
	if report.code == .Cancelled {wait = CANCEL_RETRY_MS}
	next, settled := host.matrix_send_settle(&lane.store, send.seq, send.generation, report.outcome, report.receipt, wait)
	// .Delivery_Fence: another process owns the row now.
	if settled != .Ok && settled != .Delivery_Fence {
		set_halt(l, .Store)
		return false
	}
	if settled == .Ok && next == .Uncertain {
		emit(l, fmt.tprintf("delivery of %s is uncertain, see specialist reconcile", send.event_id))
	}
	if report.code == .Cancelled {return false}
	switch report.outcome {
	case .Sent:
		state.problem = {}
		if once && settled == .Ok && !keep(&lane.first, {send.event_id}) {
			set_halt(l, .Memory)
			return false
		}
	case .Refused:
		problem(l, &state.problem, reason_text("a message was refused", report.status, report.code))
	case .Halt:
		set_halt(l, .Address if address_refused(report.code) else .Send_Refused)
		return false
	case .Retry, .Unknown:
		if once {
			set_halt(l, .Unreachable)
			return false
		}
		problem(l, &state.problem, reason_text("delivery failed", report.status, report.code))
		// A backlog of many tasks must not hammer a failing server.
		pause(l, wait)
	}
	return true
}

@(private)
delivery :: proc(l: ^Lanes, once: bool) {
	state: Delivery_State
	for !cancelled(l) {
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		if !delivery_step(l, once, &state) {break}
	}
}
