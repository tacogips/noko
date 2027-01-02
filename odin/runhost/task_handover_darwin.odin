#+build darwin
package runhost

// Production operations of local task handover packets
// (docs/migration/noko-task-handover-packets.md). Every write takes the run
// root owner, then one immediate SQLite transaction, and rechecks the confirmed
// run before commit. Reads create nothing. Callers supply identifiers and
// guards only, never packet contents, clocks, state or grants.

import st "../runstore"
import th "../taskhandover"
import "core:mem"
import "core:time"

Task_Code :: enum u8 {
	None,
	Invalid_Input,
	Not_Found,
	Conflict,
	Unauthorized,
	Internal,
}

Task_Change :: struct {
	generation:              u64,
	id:                      Task_Text, // request id or handover id, empty for bind
	revision, version, fence: u64,       // head counters after a committed change
}

// One verified sealed packet. All members are copies.
Task_Sealed :: struct {
	task, handover, created_at, request, question_id, resume: Task_Text,
	generation, run_id:                                       u64,
	revision, instance, park_chain:                           [32]u8,
	digest:                                                   [64]u8,
	presence, needs_answer, current, terminal:                bool,
}

// The packet inputs of one sealed result, borrowing its text.
task_sealed_packet :: proc(s: ^Task_Sealed) -> th.Packet {
	return {
		id = task_text(&s.handover),
		task_id = task_text(&s.task),
		from_attempt = task_text(&s.question_id),
		created_at = task_text(&s.created_at),
		request_id = task_text(&s.request),
		resume_step = task_text(&s.resume),
		run_id = s.run_id,
		generation = s.generation,
		revision = s.revision,
		instance = s.instance,
		park_chain = s.park_chain,
		presence = s.presence,
	}
}

// Fixed width UTC with milliseconds, from the host clock only.
@(private)
task_now :: proc() -> (out: Task_Text, ok: bool) {
	t := time.now()
	year, month, day := time.date(t)
	hour, minute, second := time.clock_from_time(t)
	nanos := time.time_to_unix_nano(t)
	if year < 1970 || year > 9999 || nanos < 0 {return {}, false}
	text := [24]u8{}
	put_decimal :: proc(dst: []u8, value: int) {
		v := value
		for i := len(dst) - 1; i >= 0; i -= 1 {
			dst[i] = u8('0') + u8(v % 10)
			v /= 10
		}
	}
	put_decimal(text[0:4], year)
	text[4] = '-'
	put_decimal(text[5:7], int(month))
	text[7] = '-'
	put_decimal(text[8:10], day)
	text[10] = 'T'
	put_decimal(text[11:13], hour)
	text[13] = ':'
	put_decimal(text[14:16], minute)
	text[16] = ':'
	put_decimal(text[17:19], second)
	text[19] = '.'
	put_decimal(text[20:23], int((nanos / 1_000_000) % 1000))
	text[23] = 'Z'
	ok = task_set(&out, string(text[:]))
	return
}

@(private)
task_new_id :: proc(prefix: string) -> (out: Task_Text, ok: bool) {
	text: [th.ID_BYTES]u8
	copy(text[:2], prefix)
	if !task_random_hex(text[2:]) {return {}, false}
	ok = task_set(&out, string(text[:]))
	return
}

// A writing session: root descriptor, run root owner, store and transaction.
@(private)
Task_Session :: struct {
	root_fd:       i32,
	device, inode: u64,
	owner:         st.Owner,
	token:         u64,
	store:         Task_Store,
	open:          bool,
}

@(private)
task_session_close :: proc(s: ^Task_Session) {
	if s.open {
		_ = task_write(s.store.db, "ROLLBACK")
		s.open = false
	}
	task_store_close(&s.store)
	if s.token != 0 {
		_ = st.close(&s.owner, s.token)
		s.token = 0
	}
	close_fd(s.root_fd)
	s.root_fd = -1
}

// s must stay at a stable address until closed. The owner points at itself.
@(private)
task_session_open :: proc(s: ^Task_Session, root: string, mode: Task_Mode) -> Task_Code {
	s.root_fd, s.store.db_fd = -1, -1
	fd, device, inode, walked := walk_root(root)
	if walked != .None {return .Not_Found if walked == .Missing else .Internal}
	s.root_fd, s.device, s.inode = fd, device, inode
	token, status := st.acquire(&s.owner, fd, device, inode)
	if status.reason != .None {return .Conflict if status.reason == .Busy else .Internal}
	s.token = token
	if !task_store_open(&s.store, root, fd, device, inode, mode) {return .Internal}
	if s.store.pristine {return .Not_Found}
	if !task_write(s.store.db, "BEGIN IMMEDIATE") {return .Conflict}
	s.open = true
	return .None
}

@(private)
task_session_commit :: proc(s: ^Task_Session) -> Task_Code {
	// An uncertain commit is never reported as success. A retry resolves it.
	task_barrier()
	if st.owner_bound(&s.owner, s.token) != .None {return .Conflict}
	if task_fault("sync_before") {return .Internal}
	task_cut("task_before_commit")
	if !task_write(s.store.db, "COMMIT") {return .Conflict}
	s.open = false
	task_cut("task_after_commit")
	if task_fault("sync_after") {return .Internal}
	return .None
}

// Advances the head of one changed image inside the open transaction. A zero
// revision keeps the stored one.
@(private)
task_advance :: proc(s: ^Task_Session, topic, task: string, revision: u64, fence_step: u64) -> (head: Task_Head, ok: bool) {
	current, found, loaded := task_load_head(s.store.db, topic, task)
	if !loaded || !found || current.version >= u64(max(i32)) || current.fence >= u64(max(i32)) - 1 {return}
	head = current
	head.version += 1
	head.fence += fence_step
	if revision != 0 {head.revision = revision}
	ok = task_write(
		s.store.db,
		"UPDATE heads SET fence=?1,version=?2,revision=?3 WHERE topic=?4 AND task=?5 AND version=?6",
		[]Task_Arg{i64(head.fence), i64(head.version), i64(head.revision), topic, task, i64(current.version)},
		1,
	)
	return
}

@(private)
task_counters :: proc(change: ^Task_Change, head: Task_Head) {
	change.revision, change.version, change.fence = head.revision, head.version, head.fence
}

// The committed counters of one task, read without creating anything.
task_head :: proc(root, topic, task: string) -> (head: Task_Head, generation: u64, code: Task_Code) {
	if !th.topic_ok(topic) || !th.task_id_ok(task) {return {}, 0, .Invalid_Input}
	r: Task_Reader
	defer task_reader_close(&r)
	if opened := task_reader_open(&r, root); opened != .None {return {}, 0, opened}
	if r.store.pristine {return {}, 0, .Not_Found}
	found, ok: bool
	head, found, ok = task_load_head(r.store.db, topic, task)
	if !ok {return {}, 0, .Internal}
	if !found {return {}, 0, .Not_Found}
	generation = head.source_generation
	if head.revision > 3 {generation += 1}
	return head, generation, .None
}

@(private)
task_evidence_code :: proc(r: st.Reason) -> Task_Code {
	#partial switch r {
	case .None: return .None
	case .Missing: return .Not_Found
	case .Unsupported, .Invalid: return .Invalid_Input
	case .Stale, .Busy: return .Conflict
	}
	return .Internal
}

@(private)
task_live :: proc(s: ^Task_Session, row: ^Task_Row, ev: ^Task_Evidence) -> th.Live {
	return {
		fence = {
			root_device = s.device,
			root_inode = s.inode,
			run_id = row.run_id,
			generation = row.generation,
			park_revision = ev.park_revision,
			head_revision = ev.head_revision,
			binding = ev.binding,
			head_chain = ev.head_chain,
			question = ev.question,
		},
		pending = ev.pending,
		sole_reserved = ev.sole_reserved,
		terminal = ev.cause != .None,
		stopped = ev.stopped,
		in_budget = ev.in_budget,
	}
}

@(private)
task_stored_row :: proc(s: ^Task_Session, row: ^Task_Row) -> th.Row {
	out := th.Row{phase = row.phase, current = true}
	out.fence = {
		root_device = s.device,
		root_inode = s.inode,
		run_id = row.run_id,
		generation = row.generation,
		park_revision = row.park_revision,
		head_revision = row.head_revision,
		binding = row.binding,
		head_chain = row.chain,
	}
	copy(out.fence.question[:], row.question.b[:row.question.n])
	return out
}

// The latest generation row of a task, or nil.
@(private)
task_current :: proc(rows: []Task_Row, task: string) -> ^Task_Row {
	found: ^Task_Row
	for &row in rows {
		if task_text(&row.task) == task {found = &row}
	}
	return found
}

@(private)
task_visible :: proc(rows: []Task_Row) -> (n: int) {
	for &row, i in rows {
		if i == 0 || task_text(&row.task) != task_text(&rows[i - 1].task) {n += 1}
	}
	return
}

@(private)
task_enrolled :: proc(root: string) -> bool {
	fd, _, _, walked := walk_root(root)
	if walked != .None {return false}
	defer close_fd(fd)
	marked, unsure := entry_exists(fd, TASK_MARKER_LEAF)
	return marked && !unsure
}

// Binds one confirmed pause to a task as its running attempt. expected is the
// current generation, zero for the first bind.
task_bind :: proc(root, topic, task: string, run_id: u64, question: string, revision, expected: u64, a: mem.Allocator) -> (change: Task_Change, code: Task_Code) {
	if !th.topic_ok(topic) || !th.task_id_ok(task) || !th.question_id_ok(question) || run_id == 0 || revision == 0 {return {}, .Invalid_Input}
	// Refuse an unusable run before anything is created.
	ev, reason := task_evidence(root, run_id, revision, a)
	if reason != .None {return {}, task_evidence_code(reason)}
	if string(ev.question[:]) != question {return {}, .Conflict}
	// A store without its marker is only created or recovered for a first bind
	// of a live pause, so a refused bind leaves no half made store behind.
	paused := ev.pending && ev.sole_reserved && ev.cause == .None && !ev.stopped && ev.in_budget
	if !task_enrolled(root) && (expected != 0 || !paused) {return {}, .Conflict}
	run_buf: [20]u8
	run_text := task_u64_text(run_id, &run_buf)

	s: Task_Session
	defer task_session_close(&s)
	if opened := task_session_open(&s, root, .Init); opened != .None {return {}, opened}
	recovering := !s.store.enrolled
	if !task_create_schema(&s.store) {return {}, .Internal}
	rows, rerr := make([]Task_Row, TASK_ROW_LIMIT, a)
	if rerr != nil {return {}, .Internal}
	defer delete(rows, a)
	n, loaded := task_load(s.store.db, topic, rows)
	if !loaded {return {}, .Internal}
	current := task_current(rows[:n], task)
	used, used_ok := task_count(s.store.db, "SELECT count(*) FROM attempts WHERE run_id=?1", []Task_Arg{run_text})
	total, total_ok := task_count(s.store.db, "SELECT count(*) FROM attempts")
	if !used_ok || !total_ok {return {}, .Internal}

	// Revalidate under the owner lock.
	held, held_reason := task_evidence(root, run_id, revision, a)
	if held_reason != .None {return {}, task_evidence_code(held_reason)}
	live := held.pending && held.sole_reserved && held.cause == .None && !held.stopped && held.in_budget && string(held.question[:]) == question

	input := th.Bind{run_used = used != 0, live = live, visible_tasks = task_visible(rows[:n]), expected = expected}
	if current != nil {
		input.has_current = true
		input.current_generation = current.generation
		input.same_attempt = current.run_id == run_id && current.park_revision == revision && task_text(&current.question) == question
		if !input.same_attempt {
			prior, prior_reason := task_evidence(root, current.run_id, current.park_revision, a)
			if prior_reason != .None {return {}, .Internal}
			input.current_terminal = prior.cause != .None
			// A successor owns the highest generation. An unsettled one blocks.
			successor, claimed, read := task_load_successor(s.store.db, topic, task, current.generation + 1)
			if !read {return {}, .Internal}
			if claimed {
				input.current_generation = successor.generation
				if successor.phase != 2 {input.current_terminal = false}
			}
		}
	}
	// An unpublished first commit is recovered only by the bind that made it.
	if recovering && total != 0 && !(total == 1 && input.has_current && input.same_attempt) {return {}, .Internal}

	switch th.decide_bind(input) {
	case .Apply:
		generation := expected + 1
		ok := task_write(
			s.store.db,
			"INSERT INTO attempts(topic,task,generation,phase,run_id,question,park_revision,head_revision,binding,chain,request_id,requested_at,handover_id,sealed_at,packet,digest) VALUES(?1,?2,?3,1,?4,?5,?6,?7,?8,?9,'','','','',x'','')",
			[]Task_Arg{topic, task, i64(generation), run_text, question, i64(revision), i64(held.head_revision), held.binding[:], held.head_chain[:]},
			1,
		)
		if !ok {return {}, .Conflict}
		change.generation = generation
		if current == nil {
			if !task_write(s.store.db, "INSERT INTO heads(topic,task,source_generation,fence,version,revision) VALUES(?1,?2,?3,1,1,1)", []Task_Arg{topic, task, i64(generation)}, 1) ||
			   !task_write(s.store.db, "UPDATE meta SET heads=heads+1 WHERE singleton=1", nil, 1) {
				return {}, .Conflict
			}
			task_counters(&change, {source_generation = generation, fence = 1, version = 1, revision = 1})
		} else {
			if !task_write(s.store.db, "UPDATE heads SET source_generation=?1 WHERE topic=?2 AND task=?3", []Task_Arg{i64(generation), topic, task}, 1) {return {}, .Conflict}
			head, advanced := task_advance(&s, topic, task, 1, 1)
			if !advanced {return {}, .Conflict}
			task_counters(&change, head)
		}
	case .Replay:
		change.generation = current.generation
		head, found, read := task_load_head(s.store.db, topic, task)
		if !read || !found {return {}, .Internal}
		task_counters(&change, head)
	case .Conflict, .Absent:
		return {}, .Conflict
	}
	if committed := task_session_commit(&s); committed != .None {return {}, committed}
	if recovering && !task_enroll(&s.store, s.root_fd, s.device, s.inode) {return {}, .Internal}
	return change, .None
}

// Canonical decimal of a run id. SQLite integers cannot hold every u64.
@(private)
task_u64_text :: proc(v: u64, buf: ^[20]u8) -> string {
	i := len(buf)
	x := v
	for {
		i -= 1
		buf[i] = u8('0') + u8(x % 10)
		x /= 10
		if x == 0 {break}
	}
	return string(buf[i:])
}

// Records deferred manual intent for the current attempt of a task.
task_request :: proc(root, topic, task: string, generation: u64, reason: string, a: mem.Allocator) -> (change: Task_Change, code: Task_Code) {
	if !th.topic_ok(topic) || !th.task_id_ok(task) || generation == 0 || reason != "manual" {return {}, .Invalid_Input}
	s: Task_Session
	defer task_session_close(&s)
	if opened := task_session_open(&s, root, .Write); opened != .None {return {}, opened}
	rows, rerr := make([]Task_Row, TASK_ROW_LIMIT, a)
	if rerr != nil {return {}, .Internal}
	defer delete(rows, a)
	n, loaded := task_load(s.store.db, topic, rows)
	if !loaded {return {}, .Internal}
	row := task_current(rows[:n], task)
	if row == nil {return {}, .Not_Found}
	if row.generation != generation {return {}, .Conflict}
	ev, why := task_evidence(root, row.run_id, row.park_revision, a)
	if why != .None {return {}, task_evidence_code(why)}

	switch th.decide_request(task_stored_row(&s, row), task_live(&s, row, &ev)) {
	case .Apply:
		id, id_ok := task_new_id("x-")
		now, now_ok := task_now()
		if !id_ok || !now_ok {return {}, .Internal}
		ok := task_write(
			s.store.db,
			"UPDATE attempts SET phase=2,request_id=?1,requested_at=?2 WHERE topic=?3 AND task=?4 AND generation=?5 AND phase=1",
			[]Task_Arg{task_text(&id), task_text(&now), topic, task, i64(generation)},
			1,
		)
		if !ok {return {}, .Conflict}
		change = {generation = generation, id = id}
		head, advanced := task_advance(&s, topic, task, 2, 0)
		if !advanced {return {}, .Conflict}
		task_counters(&change, head)
	case .Replay:
		change = {generation = generation, id = row.request}
		head, found, read := task_load_head(s.store.db, topic, task)
		if !read || !found {return {}, .Internal}
		task_counters(&change, head)
	case .Absent:
		return {}, .Not_Found
	case .Conflict:
		return {}, .Conflict
	}
	if committed := task_session_commit(&s); committed != .None {return {}, committed}
	return change, .None
}

// Rebuilds one sealed row from the confirmed run and requires byte equality.
@(private)
task_verify_sealed :: proc(db: rawptr, root: string, row: ^Task_Row, current: bool, a: mem.Allocator) -> (out: Task_Sealed, code: Task_Code) {
	ev, reason := task_evidence(root, row.run_id, row.park_revision, a)
	if reason != .None {return {}, .Internal}
	return task_verify_sealed_evidence(db, row, current, ev)
}

@(private)
task_verify_sealed_evidence :: proc(db: rawptr, row: ^Task_Row, current: bool, ev: Task_Evidence) -> (out: Task_Sealed, code: Task_Code) {
	ev := ev
	if string(ev.question[:]) != task_text(&row.question) || ev.binding != row.binding {return {}, .Internal}
	out.task, out.handover, out.created_at = row.task, row.handover, row.sealed_at
	out.request, out.question_id, out.resume = row.request, row.question, ev.resume
	out.generation, out.run_id = row.generation, row.run_id
	out.revision, out.instance, out.park_chain = ev.revision, ev.instance, ev.park_chain
	out.presence, out.current, out.terminal = ev.presence, current, ev.cause != .None
	out.needs_answer = th.needs_answer(ev.presence, ev.answered, false)
	if !th.handover_id_ok(task_text(&out.handover)) || !th.request_id_ok(task_text(&out.request)) || out.created_at.n != 24 {return {}, .Internal}
	buf: [th.MAX_PACKET_BYTES]u8
	n, digest, sealed := th.seal_packet(task_sealed_packet(&out), buf[:])
	if !sealed || task_text(&row.digest) != string(digest[:]) || n != row.packet_n || !task_packet_equals(db, task_text(&out.handover), buf[:n]) {
		return {}, .Internal
	}
	out.digest = digest
	return out, .None
}

// The explicit host checkpoint. It consumes the request and publishes the
// waiting task and its immutable packet in one commit. No resume right results.
task_seal :: proc(root, topic, task, request_id: string, generation: u64, a: mem.Allocator) -> (change: Task_Change, code: Task_Code) {
	if !th.topic_ok(topic) || !th.task_id_ok(task) || !th.request_id_ok(request_id) || generation == 0 {return {}, .Invalid_Input}
	s: Task_Session
	defer task_session_close(&s)
	if opened := task_session_open(&s, root, .Write); opened != .None {return {}, opened}
	rows, rerr := make([]Task_Row, TASK_ROW_LIMIT, a)
	if rerr != nil {return {}, .Internal}
	defer delete(rows, a)
	n, loaded := task_load(s.store.db, topic, rows)
	if !loaded {return {}, .Internal}
	row := task_current(rows[:n], task)
	if row == nil {return {}, .Not_Found}
	if row.generation != generation {return {}, .Conflict}
	matches := task_text(&row.request) == request_id
	ev, why := task_evidence(root, row.run_id, row.park_revision, a)
	if why != .None {return {}, task_evidence_code(why)}

	switch th.decide_seal(task_stored_row(&s, row), task_live(&s, row, &ev), matches) {
	case .Apply:
		id, id_ok := task_new_id("h-")
		now, now_ok := task_now()
		if !id_ok || !now_ok {return {}, .Internal}
		if task_text(&now) < task_text(&row.requested_at) {return {}, .Conflict}
		for &prior in rows[:n] {
			if task_text(&prior.task) == task && prior.phase == .Sealed &&
			   !th.newer(task_text(&now), task_text(&id), task_text(&prior.sealed_at), task_text(&prior.handover)) {
				return {}, .Conflict
			}
		}
		sealed: Task_Sealed
		sealed.task, sealed.handover, sealed.created_at = row.task, id, now
		sealed.request, sealed.question_id, sealed.resume = row.request, row.question, ev.resume
		sealed.generation, sealed.run_id = row.generation, row.run_id
		sealed.revision, sealed.instance, sealed.park_chain = ev.revision, ev.instance, ev.park_chain
		sealed.presence = ev.presence
		buf: [th.MAX_PACKET_BYTES]u8
		size, digest, built := th.seal_packet(task_sealed_packet(&sealed), buf[:])
		if !built {return {}, .Internal}
		ok := task_write(
			s.store.db,
			"UPDATE attempts SET phase=3,handover_id=?1,sealed_at=?2,packet=?3,digest=?4 WHERE topic=?5 AND task=?6 AND generation=?7 AND phase=2 AND request_id=?8",
			[]Task_Arg{task_text(&id), task_text(&now), buf[:size], string(digest[:]), topic, task, i64(generation), request_id},
			1,
		)
		if !ok {return {}, .Conflict}
		// The run must still show the very same pause at publication.
		again, again_reason := task_evidence(root, row.run_id, row.park_revision, a)
		if again_reason != .None || again.head_revision != ev.head_revision || again.head_chain != ev.head_chain ||
		   again.binding != ev.binding || !again.pending || !again.sole_reserved || again.stopped || !again.in_budget {
			return {}, .Conflict
		}
		change = {generation = generation, id = id}
		head, advanced := task_advance(&s, topic, task, 3, 0)
		if !advanced {return {}, .Conflict}
		task_counters(&change, head)
	case .Replay:
		verified, vcode := task_verify_sealed(s.store.db, root, row, true, a)
		if vcode != .None {return {}, vcode}
		change = {generation = generation, id = verified.handover}
		head, found, read := task_load_head(s.store.db, topic, task)
		if !read || !found {return {}, .Internal}
		task_counters(&change, head)
	case .Absent:
		return {}, .Not_Found
	case .Conflict:
		return {}, .Conflict
	}
	if committed := task_session_commit(&s); committed != .None {return {}, committed}
	return change, .None
}

// A read-only snapshot. Nothing is created, locked, repaired or migrated.
@(private)
Task_Reader :: struct {
	root_fd: i32,
	store:   Task_Store,
	open:    bool,
}

@(private)
task_reader_close :: proc(r: ^Task_Reader) {
	if r.open {
		_ = task_write(r.store.db, "ROLLBACK")
		r.open = false
	}
	task_store_close(&r.store)
	close_fd(r.root_fd)
	r.root_fd = -1
}

@(private)
task_reader_open :: proc(r: ^Task_Reader, root: string) -> Task_Code {
	r.root_fd, r.store.db_fd = -1, -1
	fd, device, inode, walked := walk_root(root)
	if walked != .None {return .Internal}
	r.root_fd = fd
	if !task_store_open(&r.store, root, fd, device, inode, .Read) {return .Internal}
	if r.store.pristine {return .None}
	if !task_write(r.store.db, "BEGIN") {return .Internal}
	r.open = true
	return .None
}

// The exact named packet, or the latest one when handover is empty. An unknown
// lookup is found=false without an error.
task_lookup :: proc(root, topic, task, handover: string, a: mem.Allocator) -> (out: Task_Sealed, found: bool, code: Task_Code) {
	if !th.topic_ok(topic) || !th.task_id_ok(task) || (handover != "" && !th.handover_id_ok(handover)) {return {}, false, .Invalid_Input}
	r: Task_Reader
	defer task_reader_close(&r)
	if opened := task_reader_open(&r, root); opened != .None {return {}, false, opened}
	if r.store.pristine {return {}, false, .None}
	rows, rerr := make([]Task_Row, TASK_ROW_LIMIT, a)
	if rerr != nil {return {}, false, .Internal}
	defer delete(rows, a)
	n, loaded := task_load(r.store.db, topic, rows)
	if !loaded {return {}, false, .Internal}
	latest_row := task_current(rows[:n], task)
	pick: ^Task_Row
	for &row in rows[:n] {
		if row.phase != .Sealed {continue}
		if handover != "" {
			if task_text(&row.handover) != handover {continue}
			// A visible packet of another task is never returned.
			if task_text(&row.task) != task {return {}, false, .Not_Found}
			pick = &row
		} else if task_text(&row.task) == task {
			if pick == nil || th.newer(task_text(&row.sealed_at), task_text(&row.handover), task_text(&pick.sealed_at), task_text(&pick.handover)) {pick = &row}
		}
	}
	if pick == nil {return {}, false, .None}
	_, spent, read := task_load_successor(r.store.db, topic, task, pick.generation + 1)
	if !read {return {}, false, .Internal}
	current := latest_row != nil && latest_row.generation == pick.generation && !spent
	verified, vcode := task_verify_sealed(r.store.db, root, pick, current, a)
	if vcode != .None {return {}, false, vcode}
	return verified, true, .None
}

// The current sealed nonterminal packet of each task, filtered by traits, in
// ascending (createdAt, id) order. The caller deletes the slice with a. Any
// invalid evidence fails the whole result.
task_awaiting :: proc(root, topic: string, supplied: bool, traits: []string, a: mem.Allocator) -> (items: []Task_Sealed, code: Task_Code) {
	if !th.topic_ok(topic) || len(traits) > th.MAX_TRAITS {return nil, .Invalid_Input}
	for t in traits {
		if !th.trait_ok(t) {return nil, .Invalid_Input}
	}
	r: Task_Reader
	defer task_reader_close(&r)
	if opened := task_reader_open(&r, root); opened != .None {return nil, opened}
	if r.store.pristine {return nil, .None}
	rows, rerr := make([]Task_Row, TASK_ROW_LIMIT, a)
	if rerr != nil {return nil, .Internal}
	defer delete(rows, a)
	n, loaded := task_load(r.store.db, topic, rows)
	if !loaded {return nil, .Internal}

	verified, verr := make([]Task_Sealed, n, a)
	if verr != nil {return nil, .Internal}
	defer delete(verified, a)
	candidates, cerr := make([]th.Candidate, n, a)
	if cerr != nil {return nil, .Internal}
	defer delete(candidates, a)
	order, oerr := make([]int, n, a)
	if oerr != nil {return nil, .Internal}
	defer delete(order, a)
	count := 0
	for &row in rows[:n] {
		if row.phase != .Sealed {continue}
		current := task_current(rows[:n], task_text(&row.task))
		// A spent seal stays the latest one, so no older packet is revived.
		_, spent, read := task_load_successor(r.store.db, topic, task_text(&row.task), row.generation + 1)
		if !read {return nil, .Internal}
		one, vcode := task_verify_sealed(r.store.db, root, &row, current != nil && current.generation == row.generation && !spent, a)
		if vcode != .None {return nil, vcode}
		verified[count] = one
		v := &verified[count]
		candidates[count] = {
			task_id = task_text(&v.task),
			handover_id = task_text(&v.handover),
			created_at = task_text(&v.created_at),
			current = v.current,
			terminal = v.terminal,
			presence = v.presence,
			needs_answer = v.needs_answer,
		}
		count += 1
	}
	selected := th.select_awaiting(candidates[:count], supplied, traits, order)
	out, out_err := make([]Task_Sealed, selected, a)
	if out_err != nil {return nil, .Internal}
	for i in 0 ..< selected {
		out[i] = verified[order[i]]
	}
	return out, .None
}
