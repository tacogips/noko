package records

import "core:mem"
import "core:unicode/utf8"

// Pattern grammar and the linear-state matcher. See query_design.md.
//
// A pattern is branches joined by a bar. A branch is an optional leading
// caret, scalar atoms and an optional trailing dollar. An atom is one literal
// Unicode scalar with at most one postfix: plus, star or question mark.
// Every other metacharacter is rejected. The matcher keeps two sparse FIFO
// lists of unique slot indices, so no path count multiplies work and nothing
// backtracks.

// Parse the pattern into one Alt per branch. The Alt text borrows from the
// pattern. Length is checked in bytes before anything else.
parse_pattern :: proc(pattern: string, allocator := context.allocator) -> (alts: []Alt, err: Query_Error) {
	if len(pattern) > MAX_PATTERN {
		return nil, .Pattern_Too_Long
	}
	if len(pattern) == 0 {
		return nil, .Empty_Pattern
	}
	if !utf8.valid_string(pattern) {
		return nil, .Unsupported_Syntax
	}
	out := make([dynamic]Alt, allocator)
	start := 0
	for i := 0; i <= len(pattern); i += 1 {
		if i < len(pattern) && pattern[i] != '|' {
			continue
		}
		part := pattern[start:i]
		start = i + 1
		a := Alt{}
		if len(part) > 0 && part[0] == '^' {
			a.front = true
			part = part[1:]
		}
		if len(part) > 0 && part[len(part) - 1] == '$' {
			a.back = true
			part = part[:len(part) - 1]
		}
		can_postfix := false
		for r in part {
			switch r {
			case '+', '*', '?':
				if !can_postfix {
					delete(out)
					return nil, .Unsupported_Syntax
				}
				can_postfix = false
			case '\\', '[', ']', '(', ')', '.', '{', '}', '^', '$':
				delete(out)
				return nil, .Unsupported_Syntax
			case:
				can_postfix = true
			}
		}
		// An empty alternative with no anchor matches everything and hides
		// misses, so it is not a pattern.
		if len(part) == 0 && !a.front && !a.back {
			delete(out)
			return nil, .Empty_Pattern
		}
		a.text = part
		append(&out, a)
	}
	return out[:], .None
}

@(private)
Mode :: enum u8 {
	Plain,
	Plus,
	Star,
	Opt,
	Terminal,
}

@(private)
Slot :: struct {
	r:    rune,
	mode: Mode,
}

// Compiled alternatives. Slots of branch b are slots[starts[b]:starts[b+1]]
// and the last one is its terminal. The workspace is fixed for the call.
@(private)
Machine :: struct {
	alts:   []Alt,
	slots:  []Slot,
	ws:     []int,
	starts: []int,
	lists:  [2][]int,
	stamps: [2][]int,
	lens:   [2]int,
	gens:   [2]int,
	gen:    int,
}

@(private)
release_machine :: proc(m: ^Machine, allocator: mem.Allocator) {
	delete(m.slots, allocator)
	delete(m.ws, allocator)
	m^ = {}
}

// Compile once per query. A hand-built Alt that the parser would refuse
// (malformed UTF-8, orphan or stacked postfix) fails the compile.
@(private)
compile :: proc(alts: []Alt, allocator: mem.Allocator) -> (m: Machine, ok: bool) {
	total, widest := 0, 0
	for a in alts {
		if !utf8.valid_string(a.text) {
			return {}, false
		}
		atoms := 0
		can_postfix := false
		for r in a.text {
			switch r {
			case '+', '*', '?':
				if !can_postfix {
					return {}, false
				}
				can_postfix = false
			case:
				atoms += 1
				can_postfix = true
			}
		}
		total += atoms + 1
		widest = max(widest, atoms + 1)
	}
	slots, serr := make([]Slot, total, allocator)
	if serr != nil {
		return {}, false
	}
	ws, werr := make([]int, 4 * widest + len(alts) + 1, allocator)
	if werr != nil {
		delete(slots, allocator)
		return {}, false
	}
	m.alts, m.slots, m.ws = alts, slots, ws
	m.lists[0], m.lists[1] = ws[0:widest], ws[widest:2 * widest]
	m.stamps[0], m.stamps[1] = ws[2 * widest:3 * widest], ws[3 * widest:4 * widest]
	m.starts = ws[4 * widest:]
	n := 0
	for a, b in alts {
		m.starts[b] = n
		for r in a.text {
			switch r {
			case '+':
				slots[n - 1].mode = .Plus
			case '*':
				slots[n - 1].mode = .Star
			case '?':
				slots[n - 1].mode = .Opt
			case:
				slots[n] = Slot {
					r    = r,
					mode = .Plain,
				}
				n += 1
			}
		}
		slots[n] = Slot {
			mode = .Terminal,
		}
		n += 1
	}
	m.starts[len(alts)] = n
	return m, true
}

@(private)
Run :: struct {
	poll:  proc(data: rawptr, visited: int) -> bool,
	data:  rawptr,
	limit: int,
}

// Account one unit of matcher work before it is done. A denied unit is not
// counted.
@(private)
charge :: proc(r: ^Query_Result, run: Run) -> Reason {
	if run.poll != nil && run.poll(run.data, r.visited) {
		return .Interrupted
	}
	if r.steps >= run.limit {
		return .Transitions
	}
	r.steps += 1
	return .None
}

@(private)
enqueue :: proc(m: ^Machine, l, j: int) {
	if m.stamps[l][j] == m.gens[l] {
		return
	}
	m.stamps[l][j] = m.gens[l]
	m.lists[l][m.lens[l]] = j
	m.lens[l] += 1
}

// Match one branch against the text. Every scalar boundary including the
// start and the end is tried. A stop reason other than None means the answer
// is unknown.
@(private)
match_branch :: proc(m: ^Machine, b: int, text: string, r: ^Query_Result, run: Run) -> (hit: bool, stop: Reason) {
	alt := m.alts[b]
	base := m.starts[b]
	cur, nxt := 0, 1
	m.lens = {0, 0}
	m.gen += 1
	m.gens[0] = m.gen
	m.gen += 1
	m.gens[1] = m.gen
	pos := 0
	after_lf := false
	for {
		if s := charge(r, run); s != .None {
			return false, s
		}
		eof := pos >= len(text)
		rn: rune
		w := 0
		if !eof {
			rn, w = utf8.decode_rune_in_string(text[pos:])
			if rn == utf8.RUNE_ERROR && w <= 1 {
				return false, .Interrupted
			}
		}
		if !alt.front || pos == 0 || after_lf {
			enqueue(m, cur, 0)
		}
		head := 0
		for head < m.lens[cur] {
			if s := charge(r, run); s != .None {
				return false, s
			}
			j := m.lists[cur][head]
			head += 1
			slot := m.slots[base + j]
			if slot.mode == .Terminal {
				if !alt.back || eof || rn == '\n' {
					return true, .None
				}
				continue
			}
			if slot.mode == .Star || slot.mode == .Opt {
				enqueue(m, cur, j + 1)
			}
			if !eof && rn == slot.r {
				if slot.mode == .Star || slot.mode == .Plus {
					enqueue(m, nxt, j)
				}
				if slot.mode != .Star {
					enqueue(m, nxt, j + 1)
				}
			}
		}
		if eof {
			return false, .None
		}
		after_lf = rn == '\n'
		pos += w
		cur, nxt = nxt, cur
		m.lens[nxt] = 0
		m.gen += 1
		m.gens[nxt] = m.gen
	}
}

// Try the branches in order. Only exhausting all of them is a miss.
@(private)
match_row :: proc(m: ^Machine, text: string, r: ^Query_Result, run: Run) -> (hit: bool, stop: Reason) {
	for b in 0 ..< len(m.alts) {
		h, s := match_branch(m, b, text, r, run)
		if s != .None {
			return false, s
		}
		if h {
			return true, .None
		}
	}
	return false, .None
}
