package topics

import th "../taskhandover"
import wb "../workboard"

MAX_PERMISSIONS :: 128
PERMISSION_TASK_BYTES :: 34
// Latest revision supported by the producer of the confirmed run journal.
// The host asserts this wire bound against its runstate limit.
MAX_PERMISSION_JOURNAL_REVISION :: 4096

// All fields are inline. These are observations of one committed Park, not
// execution authority.
Permission_Scope :: struct {
	device, inode: u64,
	key: Key,
	task_n: u8,
	task: [PERMISSION_TASK_BYTES]u8,
	generation, run_id, park: u64,
	question: [th.QUESTION_BYTES]u8,
	digest: [64]u8,
}

Permission_Pin :: struct {
	scope: Permission_Scope,
	packet: th.Answer_Pin,
	binding: [32]u8,
	version, fence, task_revision: u64,
}

Permission_Answer :: struct {
	revision: u64,
	value: bool,
}

Permission :: struct {
	pin: Permission_Pin,
	request, resolution: Sequence,
	answer: Permission_Answer,
}

// Activity owns only the public fields of the event. An earlier request
// never includes the result of a later answer.
Permission_Detail :: struct {
	task_n: u8,
	task: [PERMISSION_TASK_BYTES]u8,
	generation, run_id, park: u64,
	question: [th.QUESTION_BYTES]u8,
	digest: [64]u8,
	policy_revision: Revision,
	answer: Permission_Answer,
}

permission_task :: proc(s: ^Permission_Scope) -> string {
	return string(s.task[:min(int(s.task_n), len(s.task))])
}

permission_digest_ok :: proc(s: string) -> bool {
	if len(s) != 64 {return false}
	for c in transmute([]u8)s {
		if !('0' <= c && c <= '9' || 'a' <= c && c <= 'f') {return false}
	}
	return true
}

permission_scope_valid :: proc(s: ^Permission_Scope) -> bool {
	if s.device == 0 || s.inode == 0 || s.key.bot == 0 || s.key.revision == 0 || s.key.revision > MAX_REVISION {return false}
	if !wb.topic_valid(s.key.topic) || !th.topic_ok(wb.topic_string(&s.key.topic)) {return false}
	if int(s.task_n) > len(s.task) || !th.task_id_ok(permission_task(s)) {return false}
	for b in s.task[s.task_n:] {
		if b != 0 {return false}
	}
	if s.generation == 0 || s.generation > th.MAX_GENERATIONS || s.run_id == 0 ||
	   s.park < 2 || s.park > MAX_PERMISSION_JOURNAL_REVISION {return false}
	park, ok := th.answer_question_revision(string(s.question[:]))
	return ok && park == s.park && permission_digest_ok(string(s.digest[:]))
}

@(private)
permission_pin_valid :: proc(p: ^Permission_Pin) -> bool {
	return permission_scope_valid(&p.scope) && p.packet.digest == p.scope.digest &&
	       th.handover_id_ok(string(p.packet.handover[:])) && th.request_id_ok(string(p.packet.request[:])) &&
	       p.packet.instance != {} && p.packet.park_chain != {} && p.binding != {} &&
	       p.version != 0 && p.version <= u64(max(i32)) && p.fence != 0 && p.fence < u64(max(i32)) && p.task_revision == 3
}

@(private)
permission_index :: proc(s: ^State, pin: Permission_Scope) -> (int, Reason) {
	for i in 0 ..< int(s.n_permissions) {
		have := s.permissions[i].pin.scope
		if have.run_id != pin.run_id || have.park != pin.park {continue}
		when MUTANT != "permission_scope" {
			if have != pin {return -1, .Scope_Mismatch}
		}
		return i, .None
	}
	return -1, .Missing
}

permission_lookup :: proc(s: ^State, pin: Permission_Scope, live: bool) -> (Permission, Reason) {
	pin := pin
	if !permission_scope_valid(&pin) {return {}, .Invalid}
	i, why := scope(s, pin.key.bot, pin.key.topic, pin.key)
	if why != .None {return {}, why}
	if live {
		t := &s.topics[i]
		if t.revision != pin.key.revision {return {}, .Stale}
		if t.life != .Active {return {}, .Not_Active}
	}
	j, found := permission_index(s, pin)
	if found != .None {return {}, found}
	return s.permissions[j], .None
}

// next_seq is itself representable after the append. Outstanding resolutions
// each own one slot, including future appends from the ordinary topic verbs.
@(private)
permission_room :: proc(s: ^State, t: ^Topic, extra: u64) -> bool {
	needed := extra
	for i in 0 ..< int(s.n_permissions) {
		p := &s.permissions[i]
		if p.pin.scope.key.topic == t.id && p.resolution == 0 {needed += 1}
	}
	return needed <= u64(max(Sequence) - t.next_seq)
}

permission_register :: proc(s: ^State, pin: Permission_Pin) -> (seq: Sequence, fresh: bool, why: Reason) {
	pin := pin
	if !permission_pin_valid(&pin) {return 0, false, .Invalid}
	if s.n_permissions != 0 {
		dir := &s.permissions[0].pin.scope
		if pin.scope.device != dir.device || pin.scope.inode != dir.inode {return 0, false, .Scope_Mismatch}
	}
	old, found := permission_lookup(s, pin.scope, false)
	if found == .None {
		if old.pin != pin {return 0, false, .Conflict}
		return old.request, false, .None
	}
	if found != .Missing {return 0, false, found}
	i, scoped := scope(s, pin.scope.key.bot, pin.scope.key.topic, pin.scope.key)
	if scoped != .None {return 0, false, scoped}
	t := &s.topics[i]
	if t.revision != pin.scope.key.revision {return 0, false, .Stale}
	if t.life != .Active {return 0, false, .Not_Active}
	if s.n_permissions == MAX_PERMISSIONS {return 0, false, .Limit}
	if !permission_room(s, t, 2) {return 0, false, .Overflow}
	seq = t.next_seq
	s.permissions[s.n_permissions] = {pin = pin, request = seq}
	s.n_permissions += 1
	push_event(t, .Permission_Requested, u64(s.n_permissions))
	return seq, true, .None
}

// Only the host may supply a confirmed Answer. This transition makes the
// journal observation idempotent together with its activity event.
permission_project :: proc(s: ^State, pin: Permission_Pin, answer: Permission_Answer) -> (Sequence, bool, Reason) {
	i, why := permission_index(s, pin.scope)
	if why != .None {return 0, false, why}
	p := &s.permissions[i]
	if p.pin != pin {return 0, false, .Scope_Mismatch}
	if answer.revision <= pin.scope.park || answer.revision > MAX_PERMISSION_JOURNAL_REVISION {return 0, false, .Invalid}
	if p.resolution != 0 {
		if p.answer != answer {return 0, false, .Conflict}
		when MUTANT != "permission_repeat" {return p.resolution, false, .None}
	}
	t := &s.topics[find(s, pin.scope.key.topic)]
	if !permission_room(s, t, 0) || t.next_seq == max(Sequence) {return 0, false, .Overflow}
	p.resolution, p.answer = t.next_seq, answer
	push_event(t, .Permission_Resolved, u64(i + 1))
	return p.resolution, true, .None
}

@(private)
permission_event_valid :: proc(s: ^State, t: ^Topic, e: Event) -> bool {
	if e.kind != .Permission_Requested && e.kind != .Permission_Resolved {return true}
	if e.arg == 0 || e.arg > u64(s.n_permissions) {return false}
	p := &s.permissions[e.arg - 1]
	if p.pin.scope.key.topic != t.id || p.pin.scope.key.bot != s.bot {return false}
	if e.kind == .Permission_Requested {return e.seq == p.request && e.revision == p.pin.scope.key.revision}
	return e.seq == p.resolution && e.revision >= p.pin.scope.key.revision
}

@(private)
permissions_valid :: proc(s: ^State) -> bool {
	for i in 0 ..< int(s.n_permissions) {
		p := &s.permissions[i]
		k := &p.pin.scope
		if !permission_pin_valid(&p.pin) || k.key.bot != s.bot {return false}
		j := find(s, k.key.topic)
		if j < 0 {return false}
		t := &s.topics[j]
		if k.key.revision > t.revision || p.request < 2 || p.request >= t.next_seq {return false}
		if p.resolution == 0 {
			if p.answer != {} {return false}
		} else if p.resolution <= p.request || p.resolution >= t.next_seq || p.answer.revision <= k.park ||
		          p.answer.revision > MAX_PERMISSION_JOURNAL_REVISION {
			return false
		}
		for earlier in 0 ..< i {
			q := &s.permissions[earlier]
			if q.pin.scope.device != k.device || q.pin.scope.inode != k.inode {return false}
			if q.pin.scope.run_id == k.run_id && q.pin.scope.park == k.park {return false}
			if q.pin.scope.key.topic != k.key.topic {continue}
			if p.request == q.request || p.request == q.resolution ||
			   (p.resolution != 0 && (p.resolution == q.request || p.resolution == q.resolution)) {return false}
		}
		oldest := t.events[0].seq
		if p.request >= oldest {
			e := t.events[p.request - oldest]
			if e.kind != .Permission_Requested || e.arg != u64(i + 1) {return false}
		}
		if p.resolution >= oldest {
			e := t.events[p.resolution - oldest]
			if e.kind != .Permission_Resolved || e.arg != u64(i + 1) {return false}
		}
	}
	return true
}
