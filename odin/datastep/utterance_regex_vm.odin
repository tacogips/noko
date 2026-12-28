package datastep

@(private)
Regex_Linear :: struct {
	list, stack: []i32,
	seen: []int,
	count: int,
}

@(private)
regex_closure :: proc(w: ^Work, p: ^Regex_Program, s: ^Regex_Linear, text: []rune, at: int, start: i32) -> (matched: bool, r: Reason) {
	top := 1
	s.stack[0] = start
	for top > 0 {
		top -= 1
		i := s.stack[top]
		tick(w) or_return
		if s.seen[i] == at+1 {continue}
		s.seen[i] = at+1
		inst := p.instructions[i]
		#partial switch inst.op {
		case .Accept: return true, .None
		case .Rune, .Class, .Any:
			s.list[s.count] = i
			s.count += 1
			continue
		case .Split:
			s.stack[top] = inst.alt
			top += 1
		case .Start: if at != 0 {continue}
		case .End: if at != len(text) {continue}
		case .Word, .Not_Word:
			if regex_boundary(text, at) != (inst.op == .Word) {continue}
		case: return false, .Config
		}
		s.stack[top] = inst.next
		top += 1
	}
	return false, .None
}

@(private)
regex_linear :: proc(w: ^Work, p: ^Regex_Program, start: i32, text: []rune) -> (matched: bool, r: Reason) {
	n := len(p.instructions)
	// No DFA cache is built. The two active lists, closure stack and visitation
	// array remain within the linear DFA memory allowance.
	space, e1 := make([]i32, 3*n+1, w.a)
	seen, e2 := make([]int, n, w.a)
	if e1 != nil || e2 != nil {return false, .Out_Of_Memory}
	current, next := space[:n], space[n:2*n]
	s := Regex_Linear{current, space[2*n:], seen, 0}
	for at in 0..=len(text) {
		found := regex_closure(w, p, &s, text, at, start) or_return
		if found {return true, .None}
		if at == len(text) {break}
		n_current := s.count
		s.list, s.count = next, 0
		for pc in current[:n_current] {
			tick(w) or_return
			inst := p.instructions[pc]
			accept := regex_consumes(w, p, inst, text[at]) or_return
			if accept {
				found = regex_closure(w, p, &s, text, at+1, inst.next) or_return
				if found {return true, .None}
			}
		}
		current, next = next, current
	}
	return false, .None
}

@(private)
Regex_Choice :: struct {pc: i32, at, undo: int}
@(private)
Regex_Undo :: struct {slot, previous: int}
@(private)
Regex_Backtrack :: struct {
	w: ^Work,
	program: ^Regex_Program,
	text: []rune,
	slots: []int,
	choices: [dynamic]Regex_Choice,
	undo: [dynamic]Regex_Undo,
	backtracks: int,
}

@(private)
regex_restore :: proc(s: ^Regex_Backtrack, base: int) -> (r: Reason) {
	for len(s.undo) > base {
		tick(s.w) or_return
		undo := pop(&s.undo)
		s.slots[undo.slot] = undo.previous
	}
	return .None
}

@(private)
regex_save :: proc(s: ^Regex_Backtrack, slot, at: int) -> Reason {
	if len(s.undo) >= 200_000 {return .Limit}
	change := Regex_Undo{slot, s.slots[slot]}
	if _, err := append(&s.undo, change); err != nil {return .Out_Of_Memory}
	s.slots[slot] = at
	return .None
}

@(private)
regex_backtrack :: proc(s: ^Regex_Backtrack, start: i32, at, required_end: int) -> (matched: bool, r: Reason) {
	pc, moved := start, at
	base, saved := len(s.choices), len(s.undo)
	for {
		tick(s.w) or_return
		inst := s.program.instructions[pc]
		accept := true
		switch inst.op {
		case .Accept:
			if required_end < 0 || moved == required_end {
				resize(&s.choices, base)
				return true, .None
			}
			accept = false
		case .Split:
			if len(s.choices) >= 100_000 {return false, .Limit}
			choice := Regex_Choice{inst.alt, moved, len(s.undo)}
			if _, err := append(&s.choices, choice); err != nil {return false, .Out_Of_Memory}
		case .Rune, .Class, .Any:
			accept = moved < len(s.text)
			if accept {accept = regex_consumes(s.w, s.program, inst, s.text[moved]) or_return}
			if accept {moved += 1}
		case .Start: accept = moved == 0
		case .End: accept = moved == len(s.text)
		case .Word, .Not_Word: accept = regex_boundary(s.text, moved) == (inst.op == .Word)
		case .Save: regex_save(s, int(inst.lo), moved) or_return
		case .Guard:
			slot := 2*s.program.captures+int(pc)
			accept = s.slots[slot] != moved
			if accept {regex_save(s, slot, moved) or_return}
		case .Reference:
			lo, hi := s.slots[inst.lo], s.slots[inst.lo+1]
			accept = lo >= 0 && hi >= lo && hi-lo <= len(s.text)-moved
			if accept {
				for i in 0..<hi-lo {
					tick(s.w) or_return
					if regex_fold(s.text[lo+i]) != regex_fold(s.text[moved+i]) {accept = false; break}
				}
				if accept {moved += hi-lo}
			}
		case .Assert:
			assert_at, end := moved, -1
			if inst.lo >= 0 {assert_at, end = moved-int(inst.lo), moved}
			captures := len(s.undo)
			found := false
			if assert_at >= 0 {found = regex_backtrack(s, inst.alt, assert_at, end) or_return}
			accept = found != inst.flag
			if inst.flag {regex_restore(s, captures) or_return}
		}
		if accept {pc = inst.next; continue}
		if len(s.choices) == base {
			regex_restore(s, saved) or_return
			return false, .None
		}
		s.backtracks += 1
		if s.backtracks > 100_000 {return false, .Limit}
		choice := pop(&s.choices)
		regex_restore(s, choice.undo) or_return
		pc, moved = choice.pc, choice.at
	}
}

@(private)
regex_advanced :: proc(w: ^Work, p: ^Regex_Program, start: i32, text: []rune) -> (matched: bool, r: Reason) {
	slots, e1 := make([]int, 2*p.captures+len(p.instructions), w.a)
	choices, e2 := make([dynamic]Regex_Choice, 0, 32, w.a)
	undo, e3 := make([dynamic]Regex_Undo, 0, 32, w.a)
	if e1 != nil || e2 != nil || e3 != nil {return false, .Out_Of_Memory}
	for &slot in slots {slot = -1}
	s := Regex_Backtrack{w, p, text, slots, choices, undo, 0}
	for at in 0..=len(text) {
		ok := regex_backtrack(&s, start, at, -1) or_return
		if ok {return true, .None}
	}
	return false, .None
}
