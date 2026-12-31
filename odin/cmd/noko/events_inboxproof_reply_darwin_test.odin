#+test
#+build darwin
package main

import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import evs "../../eventsserve"
import rh "../../runhost"
import sc "../../sessioncli"
import tr "../../taskreconcile"

foreign import inboxproof_sql "../../../vendor/hako/.raven/libhako_sqlite.a"
foreign inboxproof_sql {
	@(private, link_name = "sqlite3_open_v2")
	inboxproof_sql_open :: proc "c" (path: cstring, db: ^rawptr, flags: i32, vfs: cstring) -> i32 ---
	@(private, link_name = "sqlite3_exec")
	inboxproof_sql_exec :: proc "c" (db: rawptr, sql: cstring, callback, user, error_text: rawptr) -> i32 ---
	@(private, link_name = "sqlite3_close")
	inboxproof_sql_close :: proc "c" (db: rawptr) -> i32 ---
	@(private, link_name = "sqlite3_prepare_v2")
	inboxproof_sql_prepare :: proc "c" (db: rawptr, sql: cstring, n: i32, stmt: ^rawptr, tail: ^cstring) -> i32 ---
	@(private, link_name = "sqlite3_step")
	inboxproof_sql_step :: proc "c" (stmt: rawptr) -> i32 ---
	@(private, link_name = "sqlite3_finalize")
	inboxproof_sql_finalize :: proc "c" (stmt: rawptr) -> i32 ---
	@(private, link_name = "sqlite3_column_int64")
	inboxproof_sql_int :: proc "c" (stmt: rawptr, index: i32) -> i64 ---
	@(private, link_name = "sqlite3_column_text")
	inboxproof_sql_text :: proc "c" (stmt: rawptr, index: i32) -> rawptr ---
	@(private, link_name = "sqlite3_column_type")
	inboxproof_sql_type :: proc "c" (stmt: rawptr, index: i32) -> i32 ---
}

@(private)
inboxproof_sql_count_is :: proc(db: rawptr, sql: cstring, count: i64) -> bool {
	stmt: rawptr
	if inboxproof_sql_prepare(db, sql, -1, &stmt, nil) != 0 do return false
	ok := inboxproof_sql_step(stmt) == 100 && inboxproof_sql_type(stmt, 0) == 1 &&
		inboxproof_sql_int(stmt, 0) == count && inboxproof_sql_step(stmt) == 101
	return inboxproof_sql_finalize(stmt) == 0 && ok
}

@(private)
Inboxproof_Reply_Cut :: enum { Exclusive, Commit, Deliver }

@(private)
Inboxproof_Reply_Probe :: struct {
	t: ^testing.T,
	root: i32,
	db: rawptr,
	a: mem.Allocator,
	id: rh.Inbound_ID,
	receipt: evs.Receipt,
	pending: rh.Inbound_Recovery,
	at: tr.Instant,
	completion: rh.Inbound_Observation,
	cut: Inboxproof_Reply_Cut,
	checks, callbacks, posts: int,
	sending, cancel_write: bool,
	held: bool,
}

@(private)
inboxproof_reply_binding :: proc(receipt: string) -> rh.Inbound_Binding {
	return {
		key = {"0123456789abcdef0123456789abcdef/chat-test", "chat-test", receipt},
		platform = .Telegram, caller = sc.LOCAL_OWNER, source = "source", rule = "rule", account = "anonymous-fixture",
		channel = "-4321", target = "17", capability = "chat", operation = "sendMessage", endpoint = "https://example.invalid",
		source_grants_sha256 = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
		reply_grants_sha256 = "fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210",
		workflow_sha256 = "4cb92add1277fbc7856810cfdb333535db96cb45f542e6823803fb3f853aee75",
		instance_sha256 = "3ff9068c3d40c9dd58f6bc660b83191914ff21a869bcae68ee115f90ebff1e96",
		sequence = 1, environment = 1, entry = "data", worker_step = "reply", worker_node = "reply", input = `{"enabled":true}`,
		source_bytes = `{"id":"chat-test","nodes":[{"id":"data","kind":"plugin","pluginId":"noko/json-compose","version":"1","config":{"payload":{"enabled":true}}},{"id":"reply","kind":"plugin","pluginId":"noko/chat-reply-worker","version":"1","config":{"textTemplate":"synthetic reply"}}],"steps":[{"id":"data","nodeId":"data","transitions":[{"toStepId":"reply"}]},{"id":"reply","nodeId":"reply"}]}`,
	}
}

// An independent reader checks the exact attempt, receipt, claim and proof.
// Releasing uncertain work preserves its unsettled attempt proof.
@(private)
inboxproof_reply_check_fence :: proc(p: ^Inboxproof_Reply_Probe, released: bool) -> bool {
	id := rh.inbound_session_id(&p.id)
	phase := "released" if released else "active"
	settled := 1 if released else 0
	query, err := strings.clone_to_cstring(fmt.tprintf(`
		SELECT count(*)
		FROM workflow_inbound_receipt_state r
		JOIN workflow_session_claims c USING(session_id)
		JOIN workflow_inbound_attempts a USING(session_id)
		JOIN workflow_attempt_proofs p ON p.session_id=a.session_id AND p.attempt_id=a.attempt
		WHERE r.session_id='%s' AND r.outcome='uncertain'
		AND (r.terminal_at IS NOT NULL)=%d AND c.phase='%s' AND c.generation='1'
		AND a.attempt=r.session_id AND a.generation='1' AND a.result='uncertain'
		AND p.owner='local:owner' AND p.settled=0`, id, settled, phase), p.a)
	return err == nil && inboxproof_sql_count_is(p.db, query, 1)
}

@(private)
inboxproof_reply_authority :: proc(user: rawptr, b: rh.Inbound_Binding) -> bool {
	p := (^Inboxproof_Reply_Probe)(user)
	if p.sending {
		p.checks += 1
		if p.checks == 3 && !testing.expect(p.t, inboxproof_reply_check_fence(p, false),
			"post-commit authority check must see the uncertain fence on an independent connection") {
			return false
		}
	}
	return b.key == p.pending.key && b.caller == sc.LOCAL_OWNER
}

@(private)
inboxproof_reply_projection :: proc(user: rawptr, key: rh.Inbound_Key, id: rh.Inbound_ID, witness: rh.Inbound_Witness) -> bool {
	p := (^Inboxproof_Reply_Probe)(user)
	if key != p.pending.key || id != p.id || witness != p.pending.witness do return false
	guard: Ees_Guard
	_ = ees_guard_init(&guard, p.a)
	log := Ees_Log{fd = -1}
	defer testing.expect(p.t, ees_log_close(&log))
	agents: Ees_Agents
	if ees_log_open(&log, p.root, false, .Serve, &agents, &guard, existing_only = true, try_once = true) != .Ok do return false
	prior, found, valid := ees_reply_prior(&log, p.receipt)
	return found && valid && !log.needs_lf && prior.detail == rh.inbound_session_id(&p.id)
}

@(private)
inboxproof_reply_projected :: proc(user: rawptr, b: rh.Inbound_Binding, id: rh.Inbound_ID) -> bool {
	witness, ok := rh.inbound_binding_witness(b)
	return ok && inboxproof_reply_projection(user, b.key, id, witness)
}

@(private)
inboxproof_reply_reserve :: proc(_: rawptr, id: rh.Inbound_ID) -> rh.Inbound_Status {
	local := id
	return .Committed if sc.session_id_ok(rh.inbound_session_id(&local)) else .Denied
}

@(private)
inboxproof_reply_issue :: proc(user: rawptr, ticket: rh.Inbound_Ticket) -> rh.Inbound_Completion {
	p := (^Inboxproof_Reply_Probe)(user)
	p.callbacks += 1
	if !testing.expect(p.t, ticket.session == p.id && ticket.attempt == p.id && ticket.generation == 1 &&
		ticket.binding.key == p.pending.key && ticket.text == "synthetic reply" &&
		inboxproof_reply_check_fence(p, false), "send_once must see the exact committed attempt") {
		return {}
	}
	if !p.cancel_write do p.posts += 1
	if p.cut != .Deliver {
		// A RESERVED writer may proceed through BEGIN IMMEDIATE with a reader
		// present, but its terminal COMMIT requires that reader to leave.
		lock := cstring("BEGIN; SELECT count(*) FROM workflow_inbound_receipt_state")
		if p.cut == .Exclusive do lock = "BEGIN EXCLUSIVE"
		p.held = inboxproof_sql_exec(p.db, lock, nil, nil, nil) == 0
		testing.expect(p.t, p.held)
	}
	return {ticket.session, ticket.attempt, ticket.generation, p.completion}
}

@(private)
inboxproof_reply_clock :: proc(user: rawptr) -> tr.Instant {
	return ((^Inboxproof_Reply_Probe)(user)).at
}

@(private)
inboxproof_reply_open_probe :: proc(p: ^Inboxproof_Reply_Probe, store: ^rh.Inbound_Store) -> bool {
	path, err := strings.clone_to_cstring(store.database, p.a)
	if err != nil do return false
	return inboxproof_sql_open(path, &p.db, 2, nil) == 0
}

@(private)
inboxproof_reply_close_probe :: proc(p: ^Inboxproof_Reply_Probe) -> bool {
	if p.db == nil do return true
	if inboxproof_sql_close(p.db) != 0 do return false
	p.db = nil
	return true
}

@(private)
inboxproof_reply_restart :: proc(t: ^testing.T, cut: Inboxproof_Reply_Cut, cancel_write := false, check_retained_proof := false) {
	arena: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) do return
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)
	tmp := posix.getenv("TMPDIR")
	if !testing.expect(t, tmp != nil && ees_absolute(string(tmp)), "TMPDIR must be the coordinator's private run directory") do return
	path: [posix.PATH_MAX]u8
	root := string(tmp)
	suffix :: "/inboxproof-reply.XXXXXX"
	if !testing.expect(t, len(root) + len(suffix) < len(path)) do return
	copy(path[:], root)
	copy(path[len(root):], suffix)
	dir := posix.mkdtemp(&path[0])
	if !testing.expect(t, dir != nil) do return
	defer testing.expect(t, os.remove_all(string(dir)) == nil)
	resolved: [posix.PATH_MAX]u8
	real := posix.realpath(dir, &resolved[0])
	if !testing.expect(t, real != nil) do return
	events, allocation := strings.concatenate({string(real), "/events"}, a)
	if !testing.expect(t, allocation == nil) do return
	events_name, name_error := strings.clone_to_cstring(events, a)
	if !testing.expect(t, name_error == nil) do return
	if !testing.expect_value(t, posix.mkdir(events_name, {.IRUSR, .IWUSR, .IXUSR}), posix.result.OK) do return
	fd := posix.open(events_name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if !testing.expect(t, fd >= 0) do return
	defer testing.expect_value(t, posix.close(fd), posix.result.OK)

	binding := evs.digest_fields({"inboxproof-reply"})
	reader := Ees_Reader{binding = {id = "source"}, store = {lock = -1, binding = binding, remote = true, operation = .Telegram_Updates}}
	cfg := Ees_Config{root = events, root_fd = i32(fd)}
	input: Ees_Stdin
	host := Ees_Sources{dir = i32(fd), allocator = context.allocator, config = &cfg, input = &input}
	defer if reader.store.lock >= 0 do testing.expect_value(t, posix.close(posix.FD(reader.store.lock)), posix.result.OK)
	defer delete(reader.store.data, host.allocator)
	if !testing.expect(t, ees_checkpoint_open(&host, &reader, a)) do return
	cp := Ees_Checkpoint{}
	offer := Ees_Source_Offer{host = &host, reader = &reader, cp = &cp, a = a}
	run := Ees_Run{config = &cfg, source_offer = &offer, mode = .Serve}
	head := Ees_Reply_Head{run = &run, origin = {ticket = {binding = reader.store.binding}, route = {"-4321", "17"}}}

	identifier := evs.digest_text(evs.digest_fields({"inboxproof-receipt"}))
	receipt := evs.Receipt{receipt_id = string(identifier[:]), event_id = "e", rule_id = "rule", source_id = "source",
		envelope = `{"event_id":"e","occurred_at":1,"payload":{},"source_id":"source"}`}
	guard: Ees_Guard
	_ = ees_guard_init(&guard, a)
	log := Ees_Log{fd = -1}
	defer testing.expect(t, ees_log_close(&log))
	if !testing.expect_value(t, ees_log_open(&log, i32(fd), true, .Serve, &run.agents, &guard), Ees_Done.Ok) do return
	digest := evs.digest_text(binding)
	pin := string(digest[:])
	cp = {batch = pin, rules = pin, pins = pin, credentials = pin,
		generation = 1, attempt = 1, remote_candidate = {1, "17"},
		routes = {{"-4321", "17"}}, semantics = {pin}}
	cp.events = make([dynamic]string, a)
	if _, append_err := append(&cp.events, receipt.envelope); !testing.expect(t, append_err == nil) do return
	if !testing.expect_value(t, ees_remote_preflight(&run, &log, {source_id = "source", event_id = "e"}, a), Ees_Done.Ok) do return

	b := inboxproof_reply_binding(receipt.receipt_id)
	binding_witness, valid := rh.inbound_binding_witness(b)
	if !testing.expect(t, valid) do return
	witness: Ees_Reply_Witness
	if !testing.expect(t, ees_reply_witness_read(&head, receipt, b.key, &witness, a) && !witness.present &&
		ees_reply_witness_write(&head, &witness, binding_witness, a)) {
		return
	}
	witness = {}
	if !testing.expect(t, ees_reply_witness_read(&head, receipt, b.key, &witness, a) && witness.present &&
		witness.pending.witness == binding_witness) {
		return
	}

	store, observer: rh.Inbound_Store
	defer testing.expect(t, rh.inbound_close(&store))
	defer testing.expect(t, rh.inbound_close(&observer))
	if !testing.expect_value(t, rh.inbound_open(&store, events, i32(fd)), rh.Inbound_Status.Committed) ||
	   !testing.expect_value(t, rh.inbound_open(&observer, events, i32(fd)), rh.Inbound_Status.Committed) {
		return
	}
	p := Inboxproof_Reply_Probe{t = t, root = i32(fd), a = a, receipt = receipt,
		pending = witness.pending, at = {seconds = 1_800_000_000}, completion = .Confirmed if cut == .Deliver else .Unknown,
		cut = cut, cancel_write = cancel_write}
	defer testing.expect(t, inboxproof_reply_close_probe(&p))
	if !testing.expect(t, inboxproof_reply_open_probe(&p, &observer)) do return
	custody, rival: rh.Inbound_Custody
	defer testing.expect(t, rh.inbound_custody_close(&custody))
	defer testing.expect(t, rh.inbound_custody_close(&rival))
	job := Ees_Reply_Run{head = &head, store = &store, binding = b, log = &log, guard = &guard, receipt = receipt, witness = &witness}
	p.id, valid = inboxproof_reply_admit(&p, &store, b, &custody)
	if !valid do return
	same, status := rh.inbound_admit(&observer, b, {&p, inboxproof_reply_reserve, inboxproof_reply_authority}, p.at, &rival)
	if !testing.expect_value(t, status, rh.Inbound_Status.Duplicate) ||
	   !testing.expect(t, same == p.id && rival.store == nil) {
		return
	}
	_, projected := ees_reply_write_projection(&job, p.id, a)
	if !testing.expect_value(t, projected, Ees_Done.Ok) do return
	projection := rh.Inbound_Projection{&p, inboxproof_reply_projection}
	if !testing.expect_value(t, rh.inbound_recover(&observer, p.id, p.pending, projection, p.at), rh.Inbound_Status.Busy) do return
	if !testing.expect_value(t, rh.inbound_activate(&custody, b, {&p, inboxproof_reply_projected, inboxproof_reply_authority}, p.at),
		rh.Inbound_Status.Committed) {
		return
	}
	if !testing.expect_value(t, rh.inbound_record(&custody, b, {"data", "data", b.input, b.input}, "reply", p.at),
		rh.Inbound_Status.Committed) {
		return
	}
	p.sending = true
	status = rh.inbound_send(&custody, b, {"reply", "reply", b.input, "synthetic reply"},
		{&p, inboxproof_reply_authority, inboxproof_reply_issue, inboxproof_reply_clock}, p.at)
	p.sending = false
	if cut == .Deliver {
		if testing.expect_value(t, status, rh.Inbound_Status.Delivered) &&
		   testing.expect(t, rh.inbound_custody_close(&custody)) {
			inboxproof_reply_prune(t, &head, &p, &observer, &log, &guard, check_retained_proof)
		}
		return
	}
	testing.expect_value(t, status, .Busy if cut == .Exclusive else rh.Inbound_Status.Unknown)
	testing.expect_value(t, ees_reply_status(status), .Busy if cut == .Exclusive else Ees_Done.Uncertain)
	if !testing.expect(t, p.held && inboxproof_sql_exec(p.db, "ROLLBACK", nil, nil, nil) == 0 &&
		inboxproof_reply_check_fence(&p, false)) {
		return
	}
	if !testing.expect(t, p.checks == 3 && p.callbacks == 1 && p.posts == (0 if cancel_write else 1)) do return

	if !testing.expect(t, rh.inbound_custody_close(&custody) && inboxproof_reply_close_probe(&p) &&
		rh.inbound_close(&observer) && rh.inbound_close(&store)) {
		return
	}
	if !testing.expect(t, posix.close(posix.FD(reader.store.lock)) == .OK) do return
	delete(reader.store.data, host.allocator)
	host.bytes = 0
	reader.store = {lock = -1, binding = binding, remote = true, operation = .Telegram_Updates}
	if !testing.expect(t, ees_checkpoint_open(&host, &reader, a)) do return
	cp, valid = ees_checkpoint(&reader.store, a)
	if !testing.expect(t, valid && cp.armed && cp.head == 0 && cp.remote_position == {} &&
		!evs.source_commit_allowed(len(cp.events)-cp.head, cp.marker != "")) {
		return
	}
	witness = {}
	if !testing.expect(t, ees_reply_witness_read(&head, receipt, b.key, &witness, a) &&
		witness.present && witness.pending == p.pending) {
		return
	}
	if !testing.expect_value(t, rh.inbound_open(&observer, events, i32(fd)), rh.Inbound_Status.Committed) ||
	   !testing.expect(t, inboxproof_reply_open_probe(&p, &observer)) {
		return
	}
	same, status = rh.inbound_find_pending(&observer, p.pending)
	if !testing.expect_value(t, status, rh.Inbound_Status.Duplicate) ||
	   !testing.expect(t, same == p.id && inboxproof_reply_check_fence(&p, false)) {
		return
	}
	for _ in 0..<2 {
		testing.expect_value(t, rh.inbound_recover(&observer, same, p.pending, projection, p.at), rh.Inbound_Status.Uncertain)
		testing.expect(t, inboxproof_reply_check_fence(&p, true))
	}
	testing.expect_value(t, p.callbacks, 1)
	testing.expect_value(t, p.posts, 0 if cancel_write else 1)
}

@(private)
inboxproof_reply_prune :: proc(t: ^testing.T, head: ^Ees_Reply_Head, p: ^Inboxproof_Reply_Probe,
	store: ^rh.Inbound_Store, log: ^Ees_Log, guard: ^Ees_Guard, check_retained_proof: bool) {
	neighbor := inboxproof_reply_binding("neighbor")
	at := p.at
	neighbor_custody: rh.Inbound_Custody
	defer testing.expect(t, rh.inbound_custody_close(&neighbor_custody))
	// Admission invokes retention at the exact age of the delivered row.
	at.seconds += rh.INBOUND_RETENTION_SECONDS
	current :: proc(_: rawptr, b: rh.Inbound_Binding) -> bool { return b.caller == sc.LOCAL_OWNER }
	_, admitted := rh.inbound_admit(store, neighbor, {nil, inboxproof_reply_reserve, current}, at, &neighbor_custody)
	if !testing.expect_value(t, admitted, rh.Inbound_Status.Committed) do return
	_, found := rh.inbound_find_pending(store, p.pending)
	if !testing.expect_value(t, found, rh.Inbound_Status.No_Effect) do return
	if check_retained_proof {
		session := rh.inbound_session_id(&p.id)
		query, err := strings.clone_to_cstring(fmt.tprintf(`
			SELECT count(*) FROM workflow_attempt_proofs p
			JOIN workflow_inbound_attempts a ON (a.session_id,a.attempt)=(p.session_id,p.attempt_id)
			JOIN workflow_session_claims c ON c.session_id=p.session_id
			JOIN workflow_runtime_snapshots s ON s.session_id=p.session_id
			WHERE p.session_id='%s' AND p.attempt_id=p.session_id AND p.owner='local:owner' AND p.settled=1
			AND a.result='delivered' AND a.generation='1' AND c.phase='released' AND c.generation='1'
			AND json_extract(s.header_json,'$.status')='completed'
			AND NOT EXISTS (SELECT 1 FROM workflow_inbound_receipt_state WHERE session_id=p.session_id)`, session), p.a)
		if !testing.expect(t, err == nil && inboxproof_sql_count_is(p.db, query, 1),
			"receipt retention must leave the released, settled session journal intact") { return }
	}
	if !testing.expect(t, inboxproof_reply_projection(p, p.pending.key, p.id, p.pending.witness)) do return
	run := head.run
	if !testing.expect_value(t, ees_log_open(log, p.root, true, .Serve, &run.agents, guard, existing_only = true), Ees_Done.Ok) do return
	defer if head.db_open do testing.expect(t, rh.inbound_close(&head.store))
	_, status := ees_reply_dispatch(head, {origin = p.pending.key.origin, workflow = p.pending.key.workflow},
		log, p.receipt, guard, 1)
	testing.expect_value(t, status, Ees_Done.Unrecorded)
	_, found = rh.inbound_find_pending(store, p.pending)
	testing.expect_value(t, found, rh.Inbound_Status.No_Effect)
	testing.expect_value(t, p.posts, 1)
}

@(private)
inboxproof_reply_admit :: proc(p: ^Inboxproof_Reply_Probe, store: ^rh.Inbound_Store, b: rh.Inbound_Binding,
	custody: ^rh.Inbound_Custody) -> (rh.Inbound_ID, bool) {
	id, status := rh.inbound_admit(store, b, {p, inboxproof_reply_reserve, inboxproof_reply_authority}, p.at, custody)
	return id, testing.expect_value(p.t, status, rh.Inbound_Status.Committed)
}

when NOKO_INBOXPROOF {
	@(test)
	inboxproof_reply_fence_survives_busy_settlement :: proc(t: ^testing.T) {
		inboxproof_reply_restart(t, .Exclusive)
		inboxproof_reply_restart(t, .Exclusive, cancel_write = true)
	}

	@(test)
	inboxproof_reply_fence_survives_failed_commit :: proc(t: ^testing.T) {
		inboxproof_reply_restart(t, .Commit)
	}

	@(test)
	inboxproof_reply_retention_keeps_physical_proof :: proc(t: ^testing.T) {
		inboxproof_reply_restart(t, .Deliver, check_retained_proof = true)
	}

	@(test)
	inboxproof_reply_pruned_projection_blocks_dispatch :: proc(t: ^testing.T) {
		inboxproof_reply_restart(t, .Deliver)
	}
}
