// Launch, finish, mock intake, lease and recovery transactions. Every decision
// comes from odin/specialist. No database lock is held while a workflow runs.
// Returned texts live in the temporary allocator.
package specialisthost

import sp "../specialist"
import "core:crypto/sha2"
import "core:strings"
import "core:sys/posix"
import "core:time"

foreign import libc "system:c"

@(default_calling_convention = "c")
foreign libc {
	@(private, link_name = "flock")
	run_flock :: proc(fd: i32, operation: i32) -> i32 ---
}

@(private) LOCK_EX :: i32(2)
@(private) LOCK_NB :: i32(4)

CHILD_PREFIX :: "specialist-"

// SHA-256 over each part prefixed by its big-endian length, in lowercase hex.
deterministic_id :: proc(parts: []string, allocator := context.temp_allocator) -> string {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	for part in parts {
		size := u64(len(part))
		prefix: [8]u8
		for i in 0 ..< 8 {
			prefix[i] = u8(size >> uint(56 - 8 * i))
		}
		sha2.update(&ctx, prefix[:])
		sha2.update(&ctx, transmute([]u8)part)
	}
	digest: [32]u8
	sha2.final(&ctx, digest[:])
	return hex_text(digest[:], allocator)
}

@(private)
DIGEST_HEX :: 2 * sha2.DIGEST_SIZE_256

// Lowercase hex of digest, or "" when it could not be built whole.
hex_text :: proc(digest: []u8, allocator := context.temp_allocator) -> string {
	if len(digest) == 0 || len(digest) > max(int) / 2 {return ""}
	encoded, failed := make([]u8, 2 * len(digest), allocator)
	if failed != nil || raw_data(encoded) == nil {return ""}
	digits := "0123456789abcdef"
	for value, i in digest {
		encoded[2 * i] = digits[value >> 4]
		encoded[2 * i + 1] = digits[value & 0xf]
	}
	return string(encoded)
}

// prefix and hex_len hex digits in temporary storage, or "" when either part is
// incomplete.
@(private)
prefixed_hex :: proc(prefix, digits: string, hex_len: int) -> string {
	if len(digits) != hex_len {return ""}
	text, failed := strings.concatenate({prefix, digits}, context.temp_allocator)
	return text if failed == nil else ""
}

// "specialist-" and the 64 hex digits of the dispatch id, or "". Temporary.
child_session_id :: proc(dispatch_id: string) -> string {
	return prefixed_hex(CHILD_PREFIX, deterministic_id({dispatch_id}), DIGEST_HEX)
}

// A process holds one lock file for as long as it runs a dispatch. The kernel
// drops the lock when the process dies, which is the only proof of an orphan.
Run_Lock :: struct {
	fd:   posix.FD,
	path: cstring, // temporary allocator
}

// The zero value is the refusal: it is no evidence about a run.
Run_Hold :: enum {
	Unusable, // the leaf is not a private regular file of this user
	Live, // another holder has it
	Held,
}

// Runs after the exclusive lock was taken and before the path is checked
// against it. nil in every command; tests replace the leaf here.
Lock_Seam :: proc(path: cstring)

// The path still names the file that is open.
@(private)
same_file :: proc(path: cstring, opened: ^posix.stat_t) -> bool {
	linked: posix.stat_t
	return posix.lstat(path, &linked) == .OK && linked.st_ino == opened.st_ino && linked.st_dev == opened.st_dev
}

@(private)
run_lock_path :: proc(root, dispatch_id: string) -> (path: cstring, ok: bool) {
	digest := deterministic_id({dispatch_id})
	if len(digest) != DIGEST_HEX {return nil, false}
	name, failed := strings.concatenate({root, "/run-", digest, ".lock"}, context.temp_allocator)
	if failed != nil {return nil, false}
	cloned, clone_failed := strings.clone_to_cstring(name, context.temp_allocator)
	return cloned, clone_failed == nil
}

hold_run :: proc(root, dispatch_id: string, seam: Lock_Seam = nil) -> (Run_Lock, Run_Hold) {
	path, named := run_lock_path(root, dispatch_id)
	if !named {return {}, .Unusable}
	// NONBLOCK: a FIFO at this leaf fails at once instead of waiting for a reader.
	fd := posix.open(path, {.WRONLY, .CREAT, .NOFOLLOW, .CLOEXEC, .NONBLOCK}, {.IRUSR, .IWUSR})
	if fd < 0 {return {}, .Unusable}
	opened: posix.stat_t
	if posix.fstat(fd, &opened) != .OK || !posix.S_ISREG(opened.st_mode) || opened.st_uid != posix.geteuid() {
		_ = posix.close(fd)
		return {}, .Unusable
	}
	if run_flock(i32(fd), LOCK_EX | LOCK_NB) != 0 {
		held := posix.errno() == .EAGAIN
		_ = posix.close(fd)
		return {}, .Live if held else .Unusable
	}
	if seam != nil {seam(path)}
	// The second look refuses a leaf that was removed or replaced meanwhile.
	// Winning the lock proves that no holder has this file, so a mismatch is not
	// evidence of a live run.
	if !same_file(path, &opened) {
		_ = posix.close(fd)
		return {}, .Unusable
	}
	return Run_Lock{fd, path}, .Held
}

// Removes the leaf if it is still the locked file when it is looked at. The
// look and the unlink are two calls, so this is no atomic compare-and-unlink:
// participants cooperate in a private directory and do not swap a held leaf
// while it is released.
release_run :: proc(lock: ^Run_Lock) {
	if lock.path == nil {return}
	opened: posix.stat_t
	if posix.fstat(lock.fd, &opened) == .OK && same_file(lock.path, &opened) {_ = posix.unlink(lock.path)}
	_ = posix.close(lock.fd)
	lock^ = {}
}

// Everything a launch needs to know about one dispatch.
Dispatch_Start :: struct {
	task_id, child_session, payload: string,
	running_version:                 i64,
	has_binding:                     bool,
	binding:                         Binding,
	classification:                  Classifier_Selection,
}

@(private)
Dispatch_Row :: struct {
	start: Dispatch_Start,
	task:  Task,
	facts: sp.Dispatch_Claim_Facts,
	phase: i64,
}

// The first continuation of a task. A test reads its plan.
@(private)
FIRST_PAYLOAD :: "SELECT payload FROM specialist_continuations WHERE task_id=?1 ORDER BY id LIMIT 1"

@(private)
dispatch_read :: proc(store: ^Store, dispatch_id: string) -> (out: Dispatch_Row, status: Status) {
	db := store.db
	existing, ok := query(db, "SELECT task_id,state,launch_phase,child_session_id FROM specialist_dispatches WHERE dispatch_id=?1", 4, dispatch_id)
	if !ok {return {}, .Store_Failed}
	out.start.task_id = existing.texts[0] if existing.found else dispatch_id
	out.start.child_session = child_session_id(dispatch_id)
	// An incomplete id is neither shown, compared nor stored.
	if out.start.child_session == "" {return {}, .Store_Failed}
	task, read := task_read(store, out.start.task_id)
	if read != .Ok {return {}, read}
	out.task = task
	state, _ := sp.parse_state(task.state)
	out.facts = sp.Dispatch_Claim_Facts {
		task_state    = state,
		has_owner     = task.has_owner,
		owner_matches = task.owner == sp.RUNNER_OWNER,
	}
	if existing.found {
		dispatched, known := sp.parse_dispatch_state(existing.texts[1])
		if !known {return {}, .Foreign_Store}
		out.facts.has_dispatch = true
		out.facts.dispatch_state = dispatched
		out.facts.dispatch_task_matches = true
		out.facts.child_matches = existing.texts[3] == out.start.child_session
		out.phase = existing.integers[2]
	}
	payload, payload_ok := query(db, FIRST_PAYLOAD, 1, out.start.task_id)
	if !payload_ok {return {}, .Store_Failed}
	if !payload.found {return {}, .Not_Found}
	out.start.payload = payload.texts[0]
	bound, bound_ok := query(db, "SELECT catalog_config_root,catalog_store_root,catalog_authority,workflow_id,snapshot_sequence,revision_digest FROM specialist_task_catalog_bindings WHERE task_id=?1", 6, out.start.task_id)
	if !bound_ok {return {}, .Store_Failed}
	if bound.found {
		instance, instance_ok := query(db, "SELECT instance_digest FROM specialist_task_catalog_bindings WHERE task_id=?1", 1, out.start.task_id)
		if !instance_ok || !instance.found {return {}, .Store_Failed}
		out.start.has_binding = true
		out.start.binding = Binding {
			config_root = bound.texts[0],
			store_root  = bound.texts[1],
			authority   = bound.texts[2],
			workflow    = bound.texts[3],
			sequence    = bound.integers[4],
			revision    = bound.texts[5],
			instance    = instance.texts[0],
		}
	}
	out.start.classification, status = classifier_status(store, out.start.task_id)
	if status != .Ok {return {}, status}
	return out, .Ok
}

// A read for preflight. start_dispatch decides again under the write lock.
dispatch_preview :: proc(store: ^Store, dispatch_id: string) -> (Dispatch_Start, Status) {
	row, status := dispatch_read(store, dispatch_id)
	return row.start, status
}

@(private)
start_locked :: proc(store: ^Store, dispatch_id: string, lease: Lease_Claim, classifier: Classifier_Claim) -> (Dispatch_Start, Status) {
	db := store.db
	row, status := dispatch_read(store, dispatch_id)
	if status != .Ok {return {}, status}
	if permitted := classifier_claim_check(store, row.start, lease, classifier); permitted != .Ok {return {}, permitted}
	if !sp.dispatch_claim_admit(row.facts) {return {}, .Invalid_Transition}
	if row.phase < 0 || row.phase > i64(sp.launch_phase_rank(.Node_Started)) {return {}, .Invalid_Launch_Phase}
	task := row.start.task_id
	if !row.facts.has_dispatch {
		n, ok := execute(db, "INSERT INTO specialist_dispatches(dispatch_id,task_id,child_session_id,state,launch_phase) VALUES(?1,?2,?3,?4,0)",
			dispatch_id, task, row.start.child_session, sp.dispatch_state_name(.Prepared))
		if !ok || n != 1 {return {}, .Store_Failed}
	}
	now := stamp(time.now())
	version := row.task.version
	if !row.task.has_owner {
		claimed, fits := sp.next_version(version)
		if !fits {return {}, .Invalid_Transition}
		n, ok := execute(db, "UPDATE specialist_tasks SET owner=?3,version=?4,event_at=?5 WHERE task_id=?1 AND version=?2 AND owner IS NULL",
			task, version, sp.RUNNER_OWNER, claimed, now)
		if !ok || n != 1 {return {}, .Store_Failed}
		version = claimed
	}
	running, fits := sp.next_version(version)
	if !fits {return {}, .Invalid_Transition}
	moved, moved_ok := execute(db, "UPDATE specialist_tasks SET state=?3,version=?4,event_at=?5 WHERE task_id=?1 AND version=?2",
		task, version, sp.state_name(.Running), running, now)
	if !moved_ok || moved != 1 {return {}, .Store_Failed}
	phase := sp.Launch_Phase(row.phase)
	for target in sp.Launch_Phase {
		if sp.launch_phase_rank(target) <= int(row.phase) {continue}
		if !sp.launch_phase_next(phase, target) {return {}, .Invalid_Launch_Phase}
		n, ok := execute(db, "UPDATE specialist_dispatches SET launch_phase=?3 WHERE dispatch_id=?1 AND launch_phase=?2",
			dispatch_id, i64(sp.launch_phase_rank(phase)), i64(sp.launch_phase_rank(target)))
		if !ok || n != 1 {return {}, .Store_Failed}
		phase = target
	}
	n, ok := execute(db, "UPDATE specialist_dispatches SET state=?2 WHERE dispatch_id=?1 AND state=?3",
		dispatch_id, sp.dispatch_state_name(.Running), sp.dispatch_state_name(.Prepared))
	if !ok || n != 1 {return {}, .Store_Failed}
	row.start.running_version = running
	return row.start, .Ok
}

// The service lease that a claim depends on. The zero value claims without a
// lease, which is the explicit execute of one dispatch.
Lease_Claim :: struct {
	name, holder: string,
	generation:   i64,
}

// Reserves, claims and starts one dispatch in a single transaction. A leased
// claim reads the lease in that transaction, so a superseded service that was
// paused after its last renewal takes nothing.
start_dispatch :: proc(store: ^Store, dispatch_id: string, lease := Lease_Claim{}, classifier := Classifier_Claim{}) -> (Dispatch_Start, Status) {
	db := store.db
	if !begin(db) {return {}, .Store_Failed}
	if lease.name != "" {
		if held := lease_held_by(db, lease.name, lease.holder, lease.generation); held != .Ok {
			return {}, finish(db, held)
		}
	}
	started, status := start_locked(store, dispatch_id, lease, classifier)
	status = finish(db, status)
	if status != .Ok {return {}, status}
	return started, .Ok
}

// answer is posted with the completed state of a Matrix job. It must be valid
// UTF-8 without U+0000, or empty.
finish_dispatch :: proc(store: ^Store, dispatch_id, task_id: string, expected_version: i64, succeeded: bool, answer := "") -> Status {
	db := store.db
	if !begin(db) {return .Store_Failed}
	task, status := task_read(store, task_id)
	if status != .Ok {return finish(db, status)}
	row, ok := query(db, "SELECT state FROM specialist_dispatches WHERE dispatch_id=?1 AND task_id=?2", 1, dispatch_id, task_id)
	if !ok {return finish(db, .Store_Failed)}
	state, _ := sp.parse_state(task.state)
	version_matches := task.version == expected_version
	running := row.found && row.texts[0] == sp.dispatch_state_name(.Running)
	if !sp.finish_admit(state, task.has_owner && task.owner == sp.RUNNER_OWNER, version_matches, running) {
		return finish(db, .Invalid_Transition if version_matches else .Version_Conflict)
	}
	next, fits := sp.next_version(expected_version)
	if !fits {return finish(db, .Invalid_Transition)}
	task_state := sp.Task_State.Completed if succeeded else sp.Task_State.Failed
	dispatch_state := sp.Dispatch_State.Completed if succeeded else sp.Dispatch_State.Recovery_Required
	moved, moved_ok := execute(db, "UPDATE specialist_tasks SET state=?3,version=?4,event_at=?5 WHERE task_id=?1 AND version=?2",
		task_id, expected_version, sp.state_name(task_state), next, stamp(time.now()))
	settled, settled_ok := execute(db, "UPDATE specialist_dispatches SET state=?2 WHERE dispatch_id=?1 AND state=?3",
		dispatch_id, sp.dispatch_state_name(dispatch_state), sp.dispatch_state_name(.Running))
	if !moved_ok || !settled_ok || moved != 1 || settled != 1 {return finish(db, .Store_Failed)}
	if succeeded && answer != "" {
		// The newest row is the completed state that the update just wrote. A CLI
		// job has no room, so zero changed rows is right for it.
		message, unmade := strings.concatenate({"task ", task_id, " is ", sp.state_name(.Completed), "\n\n", answer}, context.temp_allocator)
		if unmade != nil {return finish(db, .Store_Failed)}
		_, posted := execute(db, "UPDATE specialist_outbox SET payload=json_set(payload,'$.message',?2) WHERE seq=(SELECT max(seq) FROM specialist_outbox WHERE task_id=?1) AND room_id IS NOT NULL",
			task_id, message)
		if !posted {return finish(db, .Store_Failed)}
	}
	return finish(db, .Ok)
}

// Keeps the cancel request and marks the reaped run for reconciliation.
fence_cancelled_dispatch :: proc(store: ^Store, dispatch_id, task_id: string) -> Status {
	db := store.db
	if !begin(db) {return .Store_Failed}
	task, status := task_read(store, task_id)
	if status != .Ok {return finish(db, status)}
	if task.state != sp.state_name(.Cancel_Requested) {return finish(db, .Invalid_Transition)}
	n, ok := execute(db, "UPDATE specialist_dispatches SET state=?3 WHERE dispatch_id=?1 AND task_id=?2 AND state=?4",
		dispatch_id, task_id, sp.dispatch_state_name(.Recovery_Required), sp.dispatch_state_name(.Running))
	if !ok || n != 1 {return finish(db, .Store_Failed)}
	return finish(db, .Ok)
}

is_cancel_requested :: proc(store: ^Store, task_id: string) -> (bool, Status) {
	task, status := task_read(store, task_id)
	if status != .Ok {return false, status}
	return task.state == sp.state_name(.Cancel_Requested), .Ok
}

// Queued tasks whose stored payload names a workflow.
list_dispatchable :: proc(store: ^Store) -> ([dynamic]string, Status) {
	ids, ok := query_texts(store.db,
		"SELECT COALESCE(d.dispatch_id,t.task_id) FROM specialist_tasks t JOIN specialist_continuations c ON c.task_id=t.task_id LEFT JOIN specialist_dispatches d ON d.task_id=t.task_id WHERE t.state=?1 AND (d.state IS NULL OR d.state=?2) AND CASE WHEN json_valid(c.payload) THEN json_type(c.payload,'$.workflow')='text' ELSE 0 END GROUP BY t.task_id ORDER BY t.task_id",
		sp.state_name(.Queued), sp.dispatch_state_name(.Prepared))
	if !ok {return ids, .Store_Failed}
	return ids, .Ok
}

// A store without the cursor table has no cursor yet.
get_cursor :: proc(store: ^Store, provider_key: string) -> (cursor: string, found: bool, status: Status) {
	present, known := cursors_present(store.db)
	if !known {return "", false, .Store_Failed}
	if !present {return "", false, .Ok}
	row, ok := query(store.db, "SELECT cursor FROM specialist_provider_cursors WHERE provider=?1", 1, provider_key)
	if !ok {return "", false, .Store_Failed}
	return row.texts[0], row.found, .Ok
}

// Task, continuation and cursor move together or not at all.
ingest_mock_event :: proc(store: ^Store, task_id, principal, event_id, payload, provider_key, cursor: string) -> (created: bool, status: Status) {
	db := store.db
	if !begin(db) {return false, .Store_Failed}
	digest := request_hash(principal, payload)
	row, ok := query(db, "SELECT hex(request_hash) FROM specialist_tasks WHERE task_id=?1", 1, task_id)
	if !ok {return false, finish(db, .Store_Failed)}
	fresh := false
	switch sp.intake_decide(row.found, same_request(row.texts[0], digest)) {
	case .Conflict:
		return false, finish(db, .Conflict)
	case .Create:
		n, done := execute(db, "INSERT INTO specialist_tasks(task_id,principal,request_hash,state,created_at,event_at) VALUES(?1,?2,?3,?4,?5,?5)",
			task_id, principal, digest[:], sp.state_name(.Queued), stamp(time.now()))
		if !done || n != 1 {return false, finish(db, .Store_Failed)}
		fresh = true
	case .Reuse:
	}
	prior, prior_ok := query(db, "SELECT task_id,payload FROM specialist_continuations WHERE id=?1", 2, event_id)
	if !prior_ok {return false, finish(db, .Store_Failed)}
	if prior.found {
		if prior.texts[0] != task_id || prior.texts[1] != payload {return false, finish(db, .Conflict)}
	} else {
		n, done := execute(db, "INSERT INTO specialist_continuations(id,task_id,payload) VALUES(?1,?2,?3)", event_id, task_id, payload)
		if !done || n != 1 {return false, finish(db, .Store_Failed)}
	}
	saved, saved_ok := execute(db, "INSERT INTO specialist_provider_cursors(provider,cursor) VALUES(?1,?2) ON CONFLICT(provider) DO UPDATE SET cursor=excluded.cursor",
		provider_key, cursor)
	if !saved_ok || saved != 1 {return false, finish(db, .Store_Failed)}
	status = finish(db, .Ok)
	return fresh && status == .Ok, status
}

// An empty dispatch id means the event names no stored task of this principal.
select_mock_dispatchable :: proc(store: ^Store, task_id, principal, event_id: string) -> (dispatch_id: string, eligible: bool, status: Status) {
	row, ok := query(store.db,
		"SELECT t.state,COALESCE(d.dispatch_id,t.task_id),COALESCE(d.state,?4) FROM specialist_tasks t JOIN specialist_continuations c ON c.task_id=t.task_id LEFT JOIN specialist_dispatches d ON d.task_id=t.task_id WHERE t.task_id=?1 AND t.principal=?2 AND c.id=?3",
		3, task_id, principal, event_id, sp.dispatch_state_name(.Prepared))
	if !ok {return "", false, .Store_Failed}
	if !row.found {return "", false, .Ok}
	queued := row.texts[0] == sp.state_name(.Queued)
	return row.texts[1], queued && row.texts[2] == sp.dispatch_state_name(.Prepared), .Ok
}

// The mock transport acknowledges each row at once, oldest first. A row in any
// other unfinished state blocks the rows behind it.
deliver_mock_outbox :: proc(store: ^Store, task_id: string) -> (delivered: [dynamic]string, status: Status) {
	db := store.db
	sent, unmade := make([dynamic]string, context.temp_allocator)
	if unmade != nil || !begin(db) {return nil, .Store_Failed}
	for {
		head, ok := query(db,
			"SELECT o.seq,o.state,COALESCE(o.event_id,'outbox-' || o.seq) FROM specialist_outbox o JOIN specialist_tasks t ON t.task_id=o.task_id AND t.principal=o.destination WHERE o.task_id=?1 AND o.state NOT IN ('delivered','permanent_failure') ORDER BY o.seq LIMIT 1",
			3, task_id)
		if !ok {return nil, finish(db, .Store_Failed)}
		if !head.found || head.texts[1] != "pending" {break}
		n, done := execute(db, "UPDATE specialist_outbox SET state='delivered',generation=generation+1,event_id=?2 WHERE seq=?1 AND state='pending'",
			head.integers[0], head.texts[2])
		if !done || n != 1 {return nil, finish(db, .Store_Failed)}
		if _, failed := append(&sent, head.texts[2]); failed != nil {return nil, finish(db, .Store_Failed)}
	}
	status = finish(db, .Ok)
	if status != .Ok {return nil, status}
	return sent, .Ok
}

Lease :: struct {
	generation: i64,
}

@(private)
later :: proc(ttl_seconds: i64) -> Stamp {
	return stamp(time.time_add(time.now(), time.Duration(ttl_seconds) * time.Second))
}

acquire_lease :: proc(store: ^Store, name, holder: string, ttl_seconds: i64) -> (Lease, Status) {
	db := store.db
	if !begin(db) {return {}, .Store_Failed}
	row, ok := query(db, "SELECT holder,generation,stale_after FROM specialist_service_leases WHERE name=?1", 3, name)
	if !ok {return {}, finish(db, .Store_Failed)}
	has_holder := row.found && !row.null[0]
	now := stamp(time.now())
	next, admitted := sp.lease_acquire_admit(has_holder, row.texts[2] < string(now[:]), row.integers[1])
	if !admitted {return {}, finish(db, .Lease_Held)}
	n, done := execute(db, "INSERT INTO specialist_service_leases(name,holder,generation,stale_after) VALUES(?1,?2,?3,?4) ON CONFLICT(name) DO UPDATE SET holder=excluded.holder,generation=excluded.generation,stale_after=excluded.stale_after",
		name, holder, next, later(ttl_seconds))
	if !done || n != 1 {return {}, finish(db, .Store_Failed)}
	status := finish(db, .Ok)
	if status != .Ok {return {}, status}
	return Lease{next}, .Ok
}

@(private)
lease_held_by :: proc(db: rawptr, name, holder: string, generation: i64) -> Status {
	row, ok := query(db, "SELECT holder,generation FROM specialist_service_leases WHERE name=?1", 2, name)
	if !ok {return .Store_Failed}
	matches := row.found && !row.null[0] && row.texts[0] == holder
	if !sp.lease_hold_admit(matches, row.found && row.integers[1] == generation) {return .Lease_Held}
	return .Ok
}

renew_lease :: proc(store: ^Store, name, holder: string, generation, ttl_seconds: i64) -> Status {
	db := store.db
	if !begin(db) {return .Store_Failed}
	if status := lease_held_by(db, name, holder, generation); status != .Ok {return finish(db, status)}
	n, ok := execute(db, "UPDATE specialist_service_leases SET stale_after=?2 WHERE name=?1", name, later(ttl_seconds))
	if !ok || n != 1 {return finish(db, .Store_Failed)}
	return finish(db, .Ok)
}

release_lease :: proc(store: ^Store, name, holder: string, generation: i64) -> Status {
	db := store.db
	if !begin(db) {return .Store_Failed}
	if status := lease_held_by(db, name, holder, generation); status != .Ok {return finish(db, status)}
	n, ok := execute(db, "UPDATE specialist_service_leases SET holder=NULL WHERE name=?1", name)
	if !ok || n != 1 {return finish(db, .Store_Failed)}
	return finish(db, .Ok)
}

// Moves running dispatches without a live owner process to recovery. A held
// run lock proves a live owner, whatever its age. An unusable lock proves
// nothing: its dispatch is left alone and the result is .Unsafe_Path.
recover_orphans :: proc(store: ^Store, root: string, seam: Lock_Seam = nil) -> (recovered: i64, status: Status) {
	db := store.db
	running, ok := query_texts(db, "SELECT dispatch_id FROM specialist_dispatches WHERE state=?1 ORDER BY dispatch_id", sp.dispatch_state_name(.Running))
	if !ok {return 0, .Store_Failed}
	unusable := false
	for id in running {
		lock, held := hold_run(root, id, seam)
		if held == .Unusable {unusable = true}
		if held != .Held {continue}
		n, done := execute(db, "UPDATE specialist_dispatches SET state=?2 WHERE dispatch_id=?1 AND state=?3",
			id, sp.dispatch_state_name(.Recovery_Required), sp.dispatch_state_name(.Running))
		release_run(&lock)
		if !done {return recovered, .Store_Failed}
		recovered += i64(n)
	}
	return recovered, .Unsafe_Path if unusable else .Ok
}
