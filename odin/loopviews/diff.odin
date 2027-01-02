package loopviews

// A small structural diff over a closed JSON-like tree. Arrays walk numeric
// indices. Objects walk the sorted union of keys. Pointer segments escape tilde
// before slash. Equal subtrees are skipped. Finished pointers are never sorted.

import "core:mem"

MAX_CHANGES :: 128
MAX_KEYS :: 16
MAX_DEPTH :: 8
MAX_PATH :: 256

Node_Kind :: enum u8 {String, Int, Array, Object}

// keys is parallel to items for an Object and unused otherwise.
Node :: struct {
	kind:  Node_Kind,
	text:  string,
	num:   i64,
	items: []Node,
	keys:  []string,
}

// has_before or has_after is false when that side lacks the whole subtree.
Change :: struct {
	path, before, after:   string,
	has_before, has_after: bool,
}

Diff_Error :: enum u8 {None, Invalid, Limit, Out_Of_Memory}

@(private)
Emit :: struct {
	dst: []u8, // nil while counting
	n:   int,
}

@(private)
put :: proc(e: ^Emit, s: string) {
	if e.dst != nil { copy(e.dst[e.n:], s) }
	e.n += len(s)
}

@(private)
put_string :: proc(e: ^Emit, s: string) {
	digits := "0123456789abcdef"
	put(e, "\"")
	for i in 0 ..< len(s) {
		c := s[i]
		switch {
		case c == '"': put(e, "\\\"")
		case c == '\\': put(e, "\\\\")
		case c < 0x20:
			escaped := [6]u8{'\\', 'u', '0', '0', digits[c >> 4], digits[c & 15]}
			put(e, string(escaped[:]))
		case: put(e, s[i:i + 1])
		}
	}
	put(e, "\"")
}

@(private)
put_int :: proc(e: ^Emit, v: i64) {
	digits: [21]u8
	i := len(digits)
	negative := v < 0
	x := u64(v)
	if negative { x = 0 - x }
	for {
		i -= 1
		digits[i] = u8('0' + x % 10)
		x /= 10
		if x == 0 { break }
	}
	if negative {
		i -= 1
		digits[i] = '-'
	}
	put(e, string(digits[i:]))
}

// Keys of an object in ascending order, as indices into its items.
@(private)
sorted_keys :: proc(n: Node, out: ^[MAX_KEYS]int) -> (int, bool) {
	if len(n.keys) != len(n.items) || len(n.keys) > MAX_KEYS { return 0, false }
	for i in 0 ..< len(n.keys) {
		j := i
		for j > 0 && n.keys[out[j - 1]] > n.keys[i] {
			out[j] = out[j - 1]
			j -= 1
		}
		if j > 0 && n.keys[out[j - 1]] == n.keys[i] { return 0, false }
		out[j] = i
	}
	return len(n.keys), true
}

@(private)
emit_node :: proc(e: ^Emit, n: Node, depth: int) -> bool {
	if depth > MAX_DEPTH { return false }
	switch n.kind {
	case .String: put_string(e, n.text)
	case .Int: put_int(e, n.num)
	case .Array:
		put(e, "[")
		for item, i in n.items {
			if i > 0 { put(e, ",") }
			if !emit_node(e, item, depth + 1) { return false }
		}
		put(e, "]")
	case .Object:
		order: [MAX_KEYS]int
		count, ok := sorted_keys(n, &order)
		if !ok { return false }
		put(e, "{")
		for i in 0 ..< count {
			if i > 0 { put(e, ",") }
			put_string(e, n.keys[order[i]])
			put(e, ":")
			if !emit_node(e, n.items[order[i]], depth + 1) { return false }
		}
		put(e, "}")
	}
	return true
}

// Canonical compact JSON with sorted object keys.
canonical :: proc(n: Node, allocator: mem.Allocator) -> (string, Diff_Error) {
	size := Emit{}
	if !emit_node(&size, n, 0) { return "", .Invalid }
	buf, err := make([]u8, size.n, allocator)
	if err != nil { return "", .Out_Of_Memory }
	fill := Emit{dst = buf}
	_ = emit_node(&fill, n, 0)
	return string(buf), .None
}

@(private)
node_equal :: proc(a, b: Node, depth: int) -> bool {
	if depth > MAX_DEPTH || a.kind != b.kind { return false }
	switch a.kind {
	case .String: return a.text == b.text
	case .Int: return a.num == b.num
	case .Array:
		if len(a.items) != len(b.items) { return false }
		for item, i in a.items {
			if !node_equal(item, b.items[i], depth + 1) { return false }
		}
		return true
	case .Object:
		ao, bo: [MAX_KEYS]int
		an, aok := sorted_keys(a, &ao)
		bn, bok := sorted_keys(b, &bo)
		if !aok || !bok || an != bn { return false }
		for i in 0 ..< an {
			if a.keys[ao[i]] != b.keys[bo[i]] || !node_equal(a.items[ao[i]], b.items[bo[i]], depth + 1) { return false }
		}
		return true
	}
	return false
}

@(private)
Walk :: struct {
	allocator: mem.Allocator,
	changes:   []Change,
	count:     int,
	path:      [MAX_PATH]u8,
	len:       int,
}

@(private)
path_push :: proc(w: ^Walk, segment: string) -> bool {
	need := 1
	for i in 0 ..< len(segment) {
		need += 2 if segment[i] == '~' || segment[i] == '/' else 1
	}
	if w.len + need > MAX_PATH { return false }
	w.path[w.len] = '/'
	w.len += 1
	for i in 0 ..< len(segment) {
		c := segment[i]
		if c == '~' || c == '/' {
			w.path[w.len] = '~'
			w.path[w.len + 1] = '0' if c == '~' else '1'
			w.len += 2
		} else {
			w.path[w.len] = c
			w.len += 1
		}
	}
	return true
}

@(private)
emit_change :: proc(w: ^Walk, a, b: ^Node) -> Diff_Error {
	if w.count >= len(w.changes) { return .Limit }
	path, err := make([]u8, w.len, w.allocator)
	if err != nil { return .Out_Of_Memory }
	copy(path, w.path[:w.len])
	change := Change{path = string(path)}
	if a != nil {
		text, e := canonical(a^, w.allocator)
		if e != .None { return e }
		change.before, change.has_before = text, true
	}
	if b != nil {
		text, e := canonical(b^, w.allocator)
		if e != .None { return e }
		change.after, change.has_after = text, true
	}
	w.changes[w.count] = change
	w.count += 1
	return .None
}

@(private)
walk_child :: proc(w: ^Walk, segment: string, a, b: ^Node, depth: int) -> Diff_Error {
	mark := w.len
	if !path_push(w, segment) { return .Limit }
	defer w.len = mark
	return walk_node(w, a, b, depth)
}

@(private)
walk_node :: proc(w: ^Walk, a, b: ^Node, depth: int) -> Diff_Error {
	if depth > MAX_DEPTH { return .Limit }
	if a == nil || b == nil { return emit_change(w, a, b) }
	if node_equal(a^, b^, depth) { return .None }
	if a.kind == .Array && b.kind == .Array {
		for i in 0 ..< max(len(a.items), len(b.items)) {
			digits: [21]u8
			e := Emit{dst = digits[:]}
			put_int(&e, i64(i))
			left := &a.items[i] if i < len(a.items) else nil
			right := &b.items[i] if i < len(b.items) else nil
			if err := walk_child(w, string(digits[:e.n]), left, right, depth + 1); err != .None { return err }
		}
		return .None
	}
	if a.kind == .Object && b.kind == .Object {
		ao, bo: [MAX_KEYS]int
		an, aok := sorted_keys(a^, &ao)
		bn, bok := sorted_keys(b^, &bo)
		if !aok || !bok { return .Invalid }
		i, j := 0, 0
		for i < an || j < bn {
			left, right: ^Node
			key: string
			if j >= bn || (i < an && a.keys[ao[i]] < b.keys[bo[j]]) {
				key, left = a.keys[ao[i]], &a.items[ao[i]]
				i += 1
			} else if i >= an || b.keys[bo[j]] < a.keys[ao[i]] {
				key, right = b.keys[bo[j]], &b.items[bo[j]]
				j += 1
			} else {
				key, left, right = a.keys[ao[i]], &a.items[ao[i]], &b.items[bo[j]]
				i += 1
				j += 1
			}
			if err := walk_child(w, key, left, right, depth + 1); err != .None { return err }
		}
		return .None
	}
	return emit_change(w, a, b)
}

// Compare before to after. Results live in allocator, which the caller owns as
// an arena. A failure returns no prefix.
diff :: proc(before, after: Node, allocator: mem.Allocator) -> ([]Change, Diff_Error) {
	changes, err := make([]Change, MAX_CHANGES, allocator)
	if err != nil { return nil, .Out_Of_Memory }
	w := Walk{allocator = allocator, changes = changes}
	a, b := before, after
	if e := walk_node(&w, &a, &b, 0); e != .None { return nil, e }
	return changes[:w.count], .None
}

// The gate array of a session as a tree. Execution IDs are decimal Strings.
gates_node :: proc(s: ^Session, allocator: mem.Allocator) -> (Node, Diff_Error) {
	if s == nil || s.n_gates < 0 || s.n_gates > MAX_GATES { return {}, .Invalid }
	items, err := make([]Node, s.n_gates, allocator)
	if err != nil { return {}, .Out_Of_Memory }
	for g, i in s.gates[:s.n_gates] {
		keys, kerr := make([]string, 3, allocator)
		values, verr := make([]Node, 3, allocator)
		if kerr != nil || verr != nil { return {}, .Out_Of_Memory }
		execution, derr := canonical(Node{kind = .Int, num = i64(g.execution)}, allocator)
		if derr != .None { return {}, derr }
		keys[0], values[0] = "decision", {kind = .String, text = decision_label(g.decision)}
		keys[1], values[1] = "executionId", {kind = .String, text = execution}
		keys[2], values[2] = "stepId", {kind = .Int, num = i64(g.step)}
		items[i] = {kind = .Object, keys = keys, items = values}
	}
	return {kind = .Array, items = items}, .None
}
