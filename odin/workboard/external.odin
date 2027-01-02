// External references on board items. A target is an inert string. Nothing
// here fetches, resolves or executes it and it grants no access.
//
// The table is strictly ascending by task, kind and exact target bytes, so
// every task owns one contiguous range with drone targets before note targets.
package workboard

// Zero is not a kind.
Target_Kind :: enum u8 {
	Drone = 1,
	Note  = 2,
}

External :: struct {
	task:   Task_ID,
	kind:   Target_Kind,
	target: string,
}

Add_External :: struct {
	topic:  Topic_ID,
	task:   Task_ID,
	kind:   Target_Kind,
	target: string,
}

target_kind_valid :: proc "contextless" (kind: Target_Kind) -> bool {
	return kind == .Drone || kind == .Note
}

@(private)
external_less :: proc(a, b: External) -> bool {
	if a.task != b.task {return a.task < b.task}
	if a.kind != b.kind {return a.kind < b.kind}
	return a.target < b.target
}

// First index that does not order before the key.
@(private)
external_bound :: proc(s: ^State, key: External) -> int {
	lo, hi := 0, len(s.externals)
	for lo < hi {
		mid := lo + (hi - lo) / 2
		if external_less(s.externals[mid], key) {lo = mid + 1} else {hi = mid}
	}
	return lo
}

// The references of one task, borrowed from the state.
externals_of :: proc(s: ^State, task: Task_ID) -> []External {
	at := external_bound(s, External{task = task})
	end := at
	for end < len(s.externals) && s.externals[end].task == task {end += 1}
	return s.externals[at:end]
}

// Structural validity of a decoded table.
externals_valid :: proc(s: ^State) -> bool {
	if len(s.externals) > MAX_ROWS {return false}
	for e, i in s.externals {
		if !target_kind_valid(e.kind) || !text_valid(e.target) || find_task(s, e.task) < 0 {return false}
		if i > 0 && !external_less(s.externals[i - 1], e) {return false}
	}
	return true
}

// Task revision, edit version, placements and internal links never change.
@(private)
do_external :: proc(s: ^State, c: Add_External, r: ^Result) {
	if !topic_valid(c.topic) {r.reason = .Invalid_Topic;return}
	if !topic_registered(s, c.topic) {r.reason = .Missing_Topic;return}
	idx := find_task(s, c.task)
	if idx < 0 {r.reason = .Missing_Task;return}
	if s.tasks[idx].topic != c.topic {r.reason = .Scope_Mismatch;return}
	if !target_kind_valid(c.kind) {r.reason = .Invalid_Kind;return}
	if !text_valid(c.target) {r.reason = .Invalid_Text;return}
	key := External{c.task, c.kind, c.target}
	when MUTANT == "swapped_kinds" {
		key.kind = c.kind == .Drone ? .Note : .Drone
	}
	at := external_bound(s, key)
	if at < len(s.externals) && s.externals[at] == key {
		when MUTANT == "duplicate_bump" {
			r.changed = true
		}
		return
	}
	if len(s.externals) >= MAX_ROWS {r.reason = .Table_Full;return}
	target, err := clone_string(c.target, s.allocator)
	if err != .None {r.reason = .Out_Of_Memory;return}
	if rerr := reserve(&s.externals, len(s.externals) + 1); rerr != .None {
		delete(target, s.allocator)
		r.reason = .Out_Of_Memory
		return
	}
	key.target = target
	append(&s.externals, key)
	copy(s.externals[at + 1:], s.externals[at:len(s.externals) - 1])
	s.externals[at] = key
	r.changed = true
}
