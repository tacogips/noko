package datastep

import "core:mem"

@(private)
Regex_Op :: enum u8 {
	Accept, Split, Rune, Class, Any, Start, End, Word, Not_Word, Save, Reference, Assert, Guard,
}

@(private)
Regex_Inst :: struct {
	op: Regex_Op,
	next, alt, lo, hi: i32,
	char: rune,
	flag: bool,
}

@(private)
Regex_Program :: struct {
	instructions: [dynamic]Regex_Inst,
	ranges: []Regex_Range,
	advanced: bool,
	captures: int,
	size: []Regex_Size,
}

@(private)
Regex_Size :: struct {
	code, repetitions, width: int, // width -1 is variable
}

@(private)
regex_sizes :: proc(w: ^Work, p: ^Regex_Parser, cap: int) -> (out: []Regex_Size, r: Reason) {
	sizes, err := make([]Regex_Size, len(p.nodes), w.a)
	if err != nil {return nil, .Out_Of_Memory}
	for n, i in p.nodes {
		tick(w) or_return
		s := Regex_Size{code = 1}
		#partial switch n.kind {
		case .Empty: s.code = 0
		case .Rune, .Any, .Class: s.width = 1
		case .Concat, .Alt:
			left, right := sizes[n.left], sizes[n.right]
			s.code = left.code+right.code
			s.repetitions = left.repetitions+right.repetitions
			if n.kind == .Concat {
				s.width = left.width+right.width if left.width >= 0 && right.width >= 0 else -1
			} else {
				s.code += 1
				s.width = left.width if left.width == right.width else -1
			}
		case .Capture:
			s = sizes[n.left]
			if p.advanced {s.code += 2}
		case .Assert:
			child := sizes[n.left]
			if n.behind && child.width < 0 {return nil, .Config}
			s = {child.code+2, child.repetitions, 0}
		case .Reference:
			if n.lo > p.captures {return nil, .Config}
			s.width = -1
		case .Repeat:
			child := sizes[n.left]
			copies := n.hi if n.hi >= 0 else n.lo+1
			splits := n.hi-n.lo if n.hi >= 0 else 1
			guard := 1 if p.advanced && n.hi < 0 else 0
			s.code = child.code*copies+splits+guard
			s.repetitions = (child.repetitions+1)*copies
			s.width = -1
			if child.width == 0 || copies == 0 {s.width = 0}
			if n.hi == n.lo && child.width >= 0 {s.width = child.width*n.lo}
		}
		if s.code > cap || s.repetitions > (1024 if p.advanced else 1_000_000) {return nil, .Limit}
		sizes[i] = s
	}
	return sizes, .None
}

@(private)
regex_emit :: proc(w: ^Work, p: ^Regex_Program, inst: Regex_Inst) -> (at: i32, r: Reason) {
	tick(w) or_return
	at = i32(len(p.instructions))
	if _, err := append(&p.instructions, inst); err != nil {return 0, .Out_Of_Memory}
	return at, .None
}

@(private)
regex_split :: proc(w: ^Work, p: ^Regex_Program, preferred, other: i32, lazy: bool) -> (i32, Reason) {
	if lazy {return regex_emit(w, p, {op = .Split, next = other, alt = preferred})}
	return regex_emit(w, p, {op = .Split, next = preferred, alt = other})
}

@(private)
regex_compile_node :: proc(w: ^Work, p: ^Regex_Program, ast: []Regex_Node, index: int, next: i32) -> (pc: i32, r: Reason) {
	tick(w) or_return
	n := ast[index]
	switch n.kind {
	case .Empty: return next, .None
	case .Rune: return regex_emit(w, p, {op = .Rune, char = n.char, next = next})
	case .Class: return regex_emit(w, p, {op = .Class, next = next, lo = i32(n.lo), hi = i32(n.hi), flag = n.flag})
	case .Any: return regex_emit(w, p, {op = .Any, next = next})
	case .Start: return regex_emit(w, p, {op = .Start, next = next})
	case .End: return regex_emit(w, p, {op = .End, next = next})
	case .Word: return regex_emit(w, p, {op = .Word, next = next})
	case .Not_Word: return regex_emit(w, p, {op = .Not_Word, next = next})
	case .Concat:
		to := regex_compile_node(w, p, ast, n.right, next) or_return
		return regex_compile_node(w, p, ast, n.left, to)
	case .Alt:
		left := regex_compile_node(w, p, ast, n.left, next) or_return
		right := regex_compile_node(w, p, ast, n.right, next) or_return
		return regex_split(w, p, left, right, false)
	case .Capture:
		if !p.advanced {return regex_compile_node(w, p, ast, n.left, next)}
		end := regex_emit(w, p, {op = .Save, next = next, lo = i32(2*(n.lo-1)+1)}) or_return
		to := regex_compile_node(w, p, ast, n.left, end) or_return
		return regex_emit(w, p, {op = .Save, next = to, lo = i32(2*(n.lo-1))})
	case .Reference:
		return regex_emit(w, p, {op = .Reference, next = next, lo = i32(2*(n.lo-1))})
	case .Assert:
		accept := regex_emit(w, p, {op = .Accept}) or_return
		to := regex_compile_node(w, p, ast, n.left, accept) or_return
		width := p.size[n.left].width if n.behind else -1
		return regex_emit(w, p, {op = .Assert, next = next, alt = to, lo = i32(width), flag = n.flag})
	case .Repeat:
		to := next
		if n.hi < 0 {
			split := regex_emit(w, p, {op = .Split}) or_return
			back := split
			if p.advanced {back = regex_emit(w, p, {op = .Guard, next = split}) or_return}
			more := regex_compile_node(w, p, ast, n.left, back) or_return
			p.instructions[split].next = next if n.flag else more
			p.instructions[split].alt = more if n.flag else next
			to = split
		} else {
			for _ in n.lo..<n.hi {
				more := regex_compile_node(w, p, ast, n.left, to) or_return
				to = regex_split(w, p, more, next, n.flag) or_return
			}
		}
		for _ in 0..<n.lo {
			to = regex_compile_node(w, p, ast, n.left, to) or_return
		}
		return to, .None
	}
	return 0, .Config
}

@(private)
regex_fold :: proc "contextless" (c: rune) -> rune {
	folded, _ := utterance_case(c, true)
	return folded
}

@(private)
regex_range_matches :: proc(w: ^Work, c: rune, item: Regex_Range) -> (ok: bool, r: Reason) {
	tick(w) or_return
	matched := false
	switch item.kind {
	case .Range:
		if item.lo == item.hi {
			matched = regex_fold(c) == regex_fold(item.lo)
		} else {
			folded := regex_fold(c)
			matched = item.lo <= c && c <= item.hi || item.lo <= folded && folded <= item.hi
			if !matched {
				lo, hi := 0, len(UT_FOLD_REVERSE)
				for lo < hi {
					mid := lo+(hi-lo)/2
					if UT_FOLD_REVERSE[mid][0] < u32(folded) {lo = mid+1} else {hi = mid}
				}
				for i := lo; i < len(UT_FOLD_REVERSE) && UT_FOLD_REVERSE[i][0] == u32(folded); i += 1 {
					tick(w) or_return
					unfolded := rune(UT_FOLD_REVERSE[i][1])
					if item.lo <= unfolded && unfolded <= item.hi {matched = true; break}
				}
			}
		}
	case .Digit: matched = utterance_class(c)&8 != 0
	case .Word: matched = utterance_class(c)&4 != 0
	case .Space: matched = utterance_space(c) && c != 0x200B
	case .Punct: matched = utterance_class(c)&1 != 0
	case .Control: matched = c < 32 || c >= 127 && c <= 159
	}
	return matched != item.negate, .None
}

@(private)
regex_consumes :: proc(w: ^Work, p: ^Regex_Program, inst: Regex_Inst, c: rune) -> (ok: bool, r: Reason) {
	#partial switch inst.op {
	case .Rune: return regex_fold(c) == regex_fold(inst.char), .None
	case .Any: return c != '\n', .None
	case .Class:
		for item in p.ranges[inst.lo:inst.hi] {
			match := regex_range_matches(w, c, item) or_return
			if match {return !inst.flag, .None}
		}
		return inst.flag, .None
	}
	return false, .Config
}

@(private)
regex_boundary :: proc "contextless" (text: []rune, at: int) -> bool {
	before := at > 0 && utterance_class(text[at-1])&4 != 0
	after := at < len(text) && utterance_class(text[at])&4 != 0
	return before != after
}

@(private)
regex_run :: proc(w: ^Work, source: string, text: []rune, match: bool) -> (matched: bool, r: Reason) {
	// One pattern owns this temporary arena. The enclosing Work retains its
	// cumulative budgets and stop poll across every pattern.
	arena: mem.Dynamic_Arena
	backing := w.a
	mem.dynamic_arena_init(&arena, w.arena.block_allocator, w.arena.block_allocator)
	w.a = mem.dynamic_arena_allocator(&arena)
	defer {
		w.a = backing
		mem.dynamic_arena_destroy(&arena)
	}
	normalized := utterance_pattern_text(w, source) or_return
	nodes, err := make([dynamic]Regex_Node, 0, len(normalized)+1, w.a)
	ranges, range_err := make([dynamic]Regex_Range, 0, 16, w.a)
	if err != nil || range_err != nil {return false, .Out_Of_Memory}
	parser := Regex_Parser{w = w, text = normalized, nodes = nodes, ranges = ranges}
	root := regex_expression(&parser) or_return
	if parser.at != len(normalized) {return false, .Config}
	byte_limit := 1_000_000 if !parser.advanced else 128*1024
	code_limit := (byte_limit-len(parser.ranges)*size_of(Regex_Range))/size_of(Regex_Inst)
	if parser.advanced {code_limit = min(code_limit, 512)}
	if code_limit < 1 {return false, .Limit}
	sizes := regex_sizes(w, &parser, code_limit-1) or_return
	code, code_err := make([dynamic]Regex_Inst, 0, sizes[root].code+1, w.a)
	if code_err != nil {return false, .Out_Of_Memory}
	p := Regex_Program{code, parser.ranges[:], parser.advanced, parser.captures, sizes}
	end := regex_emit(w, &p, {op = .Accept}) or_return
	start := regex_compile_node(w, &p, parser.nodes[:], root, end) or_return
	if !match {return false, .None}
	if p.advanced {return regex_advanced(w, &p, start, text)}
	return regex_linear(w, &p, start, text)
}
