package workboard

import "core:mem"
import "core:unicode"
import "core:unicode/utf8"
import ta "../taskattempt"

// clone_string copies s with allocator a; empty strings allocate nothing.
@(private)
clone_string :: proc(s: string, a: mem.Allocator) -> (string, mem.Allocator_Error) {
	if len(s) == 0 {return "", .None}
	b, err := mem.alloc_bytes(len(s), 1, a)
	if err != .None {return "", err}
	copy(b, s)
	return string(b), .None
}

// Compile-time seeded defects for the negative controls in check.py. The
// production default is the empty string and none of the branches exist then.
MUTANT :: #config(WORKBOARD_MUTANT, "")

topic_make :: proc(text: string) -> (id: Topic_ID, ok: bool) {
	if len(text) <= len(TOPIC_PREFIX) || len(text) > len(id.bytes) {return {}, false}
	if text[:len(TOPIC_PREFIX)] != TOPIC_PREFIX {return {}, false}
	for c in transmute([]u8)text[len(TOPIC_PREFIX):] {
		if !(c >= 'a' && c <= 'z' || c >= '0' && c <= '9' || c == '-') {return {}, false}
	}
	id.n = u8(len(text))
	copy(id.bytes[:], text)
	return id, true
}

topic_valid :: proc(id: Topic_ID) -> bool {
	local := id
	n := int(local.n)
	if n <= len(TOPIC_PREFIX) || n > len(local.bytes) {return false}
	probe, ok := topic_make(string(local.bytes[:n]))
	return ok && probe == id
}

topic_string :: proc(id: ^Topic_ID) -> string {
	return string(id.bytes[:id.n])
}

// 1 to 4096 bytes of UTF-8 with no NUL and at least one non-space rune.
text_valid :: proc(text: string) -> bool {
	if len(text) == 0 || len(text) > MAX_TEXT || !utf8.valid_string(text) {return false}
	visible := false
	for r in text {
		if r == 0 {return false}
		if !unicode.is_space(r) {visible = true}
	}
	return visible
}

state_init :: proc(allocator := context.allocator) -> State {
	return State{allocator = allocator, next_task = 1, next_comment = 1, next_link = 1}
}

state_release :: proc(s: ^State) {
	context.allocator = s.allocator
	for &t in s.tasks {delete(t.title)}
	for &c in s.comments {delete(c.body)}
	for &e in s.externals {delete(e.target)}
	delete(s.externals)
	delete(s.topics)
	delete(s.tasks)
	delete(s.comments)
	delete(s.links)
	delete(s.attempts)
	delete(s.deps)
	handover_release(&s.handover, s.allocator)
	s^ = {}
}

find_task :: proc(s: ^State, id: Task_ID) -> int {
	lo, hi := 0, len(s.tasks)
	for lo < hi {
		mid := lo + (hi - lo) / 2
		switch {
		case s.tasks[mid].id == id: return mid
		case s.tasks[mid].id < id: lo = mid + 1
		case: hi = mid
		}
	}
	return -1
}

find_comment :: proc(s: ^State, id: Comment_ID) -> int {
	lo, hi := 0, len(s.comments)
	for lo < hi {
		mid := lo + (hi - lo) / 2
		switch {
		case s.comments[mid].id == id: return mid
		case s.comments[mid].id < id: lo = mid + 1
		case: hi = mid
		}
	}
	return -1
}

topic_registered :: proc(s: ^State, t: Topic_ID) -> bool {
	for x in s.topics {
		if x == t {return true}
	}
	return false
}

anchor_of :: proc(s: ^State, t: Topic_ID) -> int {
	for &task, i in s.tasks {
		if task.kind == .Topic && task.topic == t {return i}
	}
	return -1
}

location_index :: proc(t: ^Task, parent: Task_ID) -> int {
	for i in 0 ..< int(t.count) {
		if t.locations[i].parent == parent {return i}
	}
	return -1
}

primary_index :: proc(t: ^Task) -> int {
	for i in 0 ..< int(t.count) {
		if t.locations[i].primary {return i}
	}
	return -1
}

// Next parent-local position: zero, then the largest used plus one.
append_position :: proc(s: ^State, parent: Task_ID) -> (pos: u64, ok: bool) {
	found := false
	top: u64
	for &t in s.tasks {
		for i in 0 ..< int(t.count) {
			if t.locations[i].parent == parent {
				if !found || t.locations[i].position > top {top = t.locations[i].position}
				found = true
			}
		}
	}
	if !found {return 0, true}
	if top == max(u64) {return 0, false}
	return top + 1, true
}

scratch_ints :: proc(s: ^State, n: int) -> ([]i32, bool) {
	buf, err := make([]i32, n, s.allocator)
	return buf, err == .None
}

// Longest output of ta.wire_record: 12 identifiers and three full lists, each
// identifier a length byte and its bytes, three list counts, five digests,
// nineteen u64 fields and four single bytes.
@(private)
ATTEMPT_WIRE_MAX :: (12 + 3 * ta.MAX_LIST) * (1 + ta.MAX_ID) + 3 + 5 * size_of(ta.Digest) + 19 * size_of(u64) + 4

// Deterministic digest over every logical field, for state-preservation checks.
state_digest :: proc(s: ^State) -> u64 {
	h: u64 = 0xcbf29ce484222325
	mix :: proc(acc: ^u64, v: u64) {
		x := v
		for _ in 0 ..< 8 {
			acc^ = (acc^ ~ (x & 0xff)) * 0x100000001b3
			x >>= 8
		}
	}
	mixs :: proc(acc: ^u64, text: string) {
		mix(acc, u64(len(text)))
		for b in transmute([]u8)text {acc^ = (acc^ ~ u64(b)) * 0x100000001b3}
	}
	mix(&h, s.version)
	mix(&h, s.next_task)
	mix(&h, s.next_comment)
	mix(&h, s.next_link)
	for &t in s.topics {mixs(&h, topic_string(&t))}
	for &t in s.tasks {
		mix(&h, u64(t.id))
		mixs(&h, topic_string(&t.topic))
		mix(&h, u64(t.kind))
		mix(&h, u64(t.status))
		mix(&h, t.revision)
		mix(&h, t.edit_version)
		mixs(&h, t.title)
		mix(&h, u64(t.count))
		for i in 0 ..< int(t.count) {
			l := t.locations[i]
			mix(&h, u64(l.parent))
			mix(&h, l.position)
			mix(&h, l.primary ? 1 : 0)
		}
	}
	for &c in s.comments {
		mix(&h, u64(c.id))
		mix(&h, u64(c.task))
		mix(&h, u64(c.reply))
		mixs(&h, c.body)
		mix(&h, u64(c.promoted))
	}
	for l in s.links {
		mix(&h, u64(l.id))
		mix(&h, u64(l.from))
		mix(&h, u64(l.to))
	}
	mix(&h, u64(len(s.externals)))
	for e in s.externals {
		mix(&h, u64(e.task))
		mix(&h, u64(e.kind))
		mixs(&h, e.target)
	}
	for d in s.deps {
		mix(&h, u64(d.task))
		mix(&h, u64(d.required))
	}
	mix(&h, s.handover.bound ? 1 : 0)
	// An unbound board carries only the transient identity of its directory.
	if s.handover.bound {
		mix(&h, s.handover.device)
		mix(&h, s.handover.inode)
	}
	for b in s.handover.nonce {mix(&h, u64(b))}
	mix(&h, u64(len(s.handover.log)))
	for e in s.handover.log {
		for b in e.id {mix(&h, u64(b))}
		mix(&h, e.at)
	}
	mix(&h, u64(len(s.handover.sessions)))
	for e in s.handover.sessions {
		for b in e.id {mix(&h, u64(b))}
		mix(&h, e.at)
	}
	mix(&h, u64(len(s.attempts)))
	if len(s.attempts) > 0 {
		// One record at a time in local storage, so no allocation can shorten the
		// digest. The spare byte fills only if the walker outgrows its ceiling.
		// lifetime: w.out views storage, never grows and is never freed.
		storage: [ATTEMPT_WIRE_MAX + 1]u8 = ---
		w := ta.Wire{writing = true, out = mem.buffer_from_slice(storage[:])}
		for &rec in s.attempts {
			clear(&w.out)
			copy_of := rec
			ta.wire_record(&w, &copy_of)
			assert(len(w.out) <= ATTEMPT_WIRE_MAX, "attempt record exceeds its wire ceiling")
			mixs(&h, string(w.out[:]))
		}
	}
	return h
}

// Deep copy used by the in-memory transaction check and by fault tests. Every
// reservation is checked before the appends that rely on it.
state_clone :: proc(s: ^State, allocator := context.allocator) -> (out: State, ok: bool) {
	out = state_init(allocator)
	out.version, out.next_task, out.next_comment, out.next_link = s.version, s.next_task, s.next_comment, s.next_link
	context.allocator = allocator
	if !clone_rows(s, &out, allocator) || !clone_history(&s.handover, &out.handover, allocator) {
		state_release(&out)
		return {}, false
	}
	return out, true
}

// Partial results stay in out, so one state_release frees them.
@(private)
clone_rows :: proc(s, out: ^State, allocator: mem.Allocator) -> bool {
	if reserve(&out.topics, len(s.topics)) != .None || reserve(&out.tasks, len(s.tasks)) != .None ||
	   reserve(&out.comments, len(s.comments)) != .None || reserve(&out.links, len(s.links)) != .None ||
	   reserve(&out.externals, len(s.externals)) != .None || reserve(&out.attempts, len(s.attempts)) != .None ||
	   reserve(&out.deps, len(s.deps)) != .None {
		return false
	}
	append(&out.topics, ..s.topics[:])
	append(&out.links, ..s.links[:])
	append(&out.deps, ..s.deps[:])
	append(&out.attempts, ..s.attempts[:])
	for t in s.tasks {
		c := t
		title, err := clone_string(t.title, allocator)
		if err != .None {return false}
		c.title = title
		append(&out.tasks, c)
	}
	for cm in s.comments {
		c := cm
		body, err := clone_string(cm.body, allocator)
		if err != .None {return false}
		c.body = body
		append(&out.comments, c)
	}
	for ex in s.externals {
		c := ex
		target, err := clone_string(ex.target, allocator)
		if err != .None {return false}
		c.target = target
		append(&out.externals, c)
	}
	return true
}

// The signed histories and the derived table, rebuilt through the entry
// constructors.
@(private)
clone_history :: proc(src, dst: ^Handover, allocator: mem.Allocator) -> bool {
	dst.bound, dst.nonce, dst.device, dst.inode = src.bound, src.nonce, src.device, src.inode
	dst.next_attempt, dst.last_at = src.next_attempt, src.last_at
	if reserve(&dst.log, len(src.log)) != .None || reserve(&dst.tasks, len(src.tasks)) != .None ||
	   reserve(&dst.sessions, len(src.sessions)) != .None {
		return false
	}
	append(&dst.tasks, ..src.tasks[:])
	for e in src.log {
		c, ok := entry_make(e.req, e.sig, allocator, e.at)
		if !ok {return false}
		append(&dst.log, c)
	}
	for e in src.sessions {
		c, ok := session_entry_make(e.intent, e.sig, e.at, allocator)
		if !ok {return false}
		append(&dst.sessions, c)
	}
	return true
}
