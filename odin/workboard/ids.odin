package workboard

import "core:mem"
import "core:unicode"
import "core:unicode/utf8"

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
	delete(s.topics)
	delete(s.tasks)
	delete(s.comments)
	delete(s.links)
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
	mix(&h, s.handover.bound ? 1 : 0)
	for b in s.handover.nonce {mix(&h, u64(b))}
	for e in s.handover.log {
		for b in e.id {mix(&h, u64(b))}
	}
	return h
}

// Deep copy used by the in-memory transaction check and by fault tests.
state_clone :: proc(s: ^State, allocator := context.allocator) -> (out: State, ok: bool) {
	out = state_init(allocator)
	out.version, out.next_task, out.next_comment, out.next_link = s.version, s.next_task, s.next_comment, s.next_link
	context.allocator = allocator
	failed := false
	if _, err := append(&out.topics, ..s.topics[:]); err != .None {failed = true}
	if !failed {
		reserve(&out.tasks, len(s.tasks))
		reserve(&out.comments, len(s.comments))
		reserve(&out.links, len(s.links))
	}
	if !failed {
		for t in s.tasks {
			c := t
			title, err := clone_string(t.title, allocator)
			if err != .None {failed = true;break}
			c.title = title
			append(&out.tasks, c)
		}
	}
	if !failed {
		for cm in s.comments {
			c := cm
			body, err := clone_string(cm.body, allocator)
			if err != .None {failed = true;break}
			c.body = body
			append(&out.comments, c)
		}
	}
	if !failed {append(&out.links, ..s.links[:])}
	if !failed {failed = !handover_clone(&s.handover, &out.handover, allocator)}
	if failed || len(out.tasks) != len(s.tasks) || len(out.comments) != len(s.comments) {
		state_release(&out)
		return {}, false
	}
	return out, true
}
