package instancepatch

// The splice of agentSandbox into a definition that flowplan already accepted:
// valid JSON, known members and no duplicate keys. Only the node records of the
// root and of every base are edited, so every layer states the patched level and
// the nearest layer rule of flowplan yields it.

import "core:mem"
import "../agentaccess"
import fp "../flowplan"

@(private)
Splice :: struct {
	src:    []u8,
	out:    []u8, // nil while measuring
	at:     int, // cursor into src
	copied: int, // source bytes already emitted
	n:      int, // output length so far
	s:      ^Settings, // lifetime: the caller of apply_access
}

@(private)
space :: proc(w: ^Splice) {
	for w.at < len(w.src) {
		switch w.src[w.at] {
		case ' ', '\t', '\r', '\n': w.at += 1
		case: return
		}
	}
}

@(private)
expect :: proc(w: ^Splice, c: u8) -> bool {
	space(w)
	if w.at >= len(w.src) || w.src[w.at] != c { return false }
	w.at += 1
	return true
}

// A string token at the cursor. raw is its content without the quotes.
@(private)
string_token :: proc(w: ^Splice) -> (raw: string, escaped, ok: bool) {
	if !expect(w, '"') { return }
	start := w.at
	for w.at < len(w.src) {
		switch w.src[w.at] {
		case '\\':
			escaped = true
			w.at += 2
		case '"':
			raw = string(w.src[start:w.at])
			w.at += 1
			return raw, escaped, true
		case:
			w.at += 1
		}
	}
	return "", escaped, false
}

// Skip one complete value of any kind.
@(private)
skip_value :: proc(w: ^Splice) -> bool {
	space(w)
	if w.at >= len(w.src) { return false }
	switch w.src[w.at] {
	case '"':
		_, _, ok := string_token(w)
		return ok
	case '{', '[':
		depth := 0
		for w.at < len(w.src) {
			switch w.src[w.at] {
			case '"':
				if _, _, ok := string_token(w); !ok { return false }
				continue
			case '{', '[':
				depth += 1
			case '}', ']':
				depth -= 1
				if depth == 0 {
					w.at += 1
					return true
				}
			}
			w.at += 1
		}
		return false
	}
	start := w.at
	for w.at < len(w.src) {
		switch w.src[w.at] {
		case ',', '}', ']', ' ', '\t', '\r', '\n': return w.at > start
		}
		w.at += 1
	}
	return false
}

// Append to the output, or only count it while measuring.
@(private)
emit :: proc(w: ^Splice, part: string) -> bool {
	if w.out != nil {
		if len(part) > len(w.out) - w.n { return false }
		copy(w.out[w.n:], part)
	}
	w.n += len(part)
	return true
}

// Replace src[start:end] with the parts, keeping everything before it.
@(private)
edit :: proc(w: ^Splice, start, end: int, parts: []string) -> bool {
	if start < w.copied || end < start || end > len(w.src) { return false }
	if !emit(w, string(w.src[w.copied:start])) { return false }
	for part in parts {
		if !emit(w, part) { return false }
	}
	w.copied = end
	return true
}

// One member name of an object, with the colon. done when the object closes.
@(private)
member :: proc(w: ^Splice, first: bool) -> (key: string, done: bool, fault: Fault) {
	space(w)
	if w.at >= len(w.src) { return "", false, .Corrupt }
	if w.src[w.at] == '}' {
		w.at += 1
		return "", true, .None
	}
	if !first && !expect(w, ',') { return "", false, .Corrupt }
	name, escaped, ok := string_token(w)
	if !ok { return "", false, .Corrupt }
	if escaped { return "", false, .Escaped }
	if !expect(w, ':') { return "", false, .Corrupt }
	return name, false, .None
}

// One element of an array follows. done when the array closes.
@(private)
element :: proc(w: ^Splice, first: bool) -> (done: bool, fault: Fault) {
	space(w)
	if w.at >= len(w.src) { return false, .Corrupt }
	if w.src[w.at] == ']' {
		w.at += 1
		return true, .None
	}
	if !first && !expect(w, ',') { return false, .Corrupt }
	return false, .None
}

@(private)
node_record :: proc(w: ^Splice) -> Fault {
	if !expect(w, '{') { return .Corrupt }
	insert := w.at
	id, kind: string
	level_start, level_end := 0, 0
	for first := true;; first = false {
		key, done, fault := member(w, first)
		if fault != .None { return fault }
		if done { break }
		space(w)
		switch key {
		case "id", "kind":
			raw, escaped, ok := string_token(w)
			if !ok { return .Corrupt }
			if escaped { return .Escaped }
			if key == "id" { id = raw } else { kind = raw }
		case "agentSandbox":
			start := w.at
			if !skip_value(w) { return .Corrupt }
			level_start, level_end = start, w.at
		case:
			if !skip_value(w) { return .Corrupt }
		}
	}
	if kind != "agent" { return .None }
	setting, found := setting_of(w.s, id)
	if !found || setting.sandbox == "" { return .None }
	level, known := agentaccess.parse(setting.sandbox)
	if !known { return .Corrupt }
	name := agentaccess.name(level)
	// A record has at least id and kind, so the inserted comma is always valid.
	ok: bool
	if level_end > 0 {
		ok = edit(w, level_start, level_end, {`"`, name, `"`})
	} else {
		ok = edit(w, insert, insert, {`"agentSandbox":"`, name, `",`})
	}
	return .None if ok else .Corrupt
}

@(private)
node_list :: proc(w: ^Splice) -> Fault {
	if !expect(w, '[') { return .Corrupt }
	for first := true;; first = false {
		done, fault := element(w, first)
		if fault != .None { return fault }
		if done { return .None }
		if problem := node_record(w); problem != .None { return problem }
	}
}

// One definition object. bases is only read at the root.
@(private)
definition :: proc(w: ^Splice, root: bool) -> Fault {
	if !expect(w, '{') { return .Corrupt }
	for first := true;; first = false {
		key, done, fault := member(w, first)
		if fault != .None { return fault }
		if done { return .None }
		switch {
		case key == "nodes":
			if problem := node_list(w); problem != .None { return problem }
		case key == "bases" && root:
			if !expect(w, '[') { return .Corrupt }
			for head := true;; head = false {
				ended, problem := element(w, head)
				if problem != .None { return problem }
				if ended { break }
				if inner := definition(w, false); inner != .None { return inner }
			}
		case:
			if !skip_value(w) { return .Corrupt }
		}
	}
}

@(private)
walk :: proc(source: []u8, s: ^Settings, out: []u8) -> (length: int, fault: Fault) {
	w := Splice{src = source, out = out, s = s}
	if problem := definition(&w, true); problem != .None { return 0, problem }
	space(&w)
	if w.at != len(source) { return 0, .Corrupt }
	if !emit(&w, string(source[w.copied:])) { return 0, .Corrupt }
	return w.n, .None
}

// Always returns a new buffer owned by the caller, also when nothing changes.
apply_access :: proc(source: []u8, s: ^Settings, allocator: mem.Allocator) -> (applied: []u8, fault: Fault) {
	if len(source) > MAX_SOURCE { return nil, .Too_Large }
	patched := false
	for item in s.nodes[:s.count] { patched = patched || item.sandbox != "" }
	length := len(source)
	if patched {
		measured, problem := walk(source, s, nil)
		if problem != .None { return nil, problem }
		if measured > MAX_SOURCE { return nil, .Too_Large }
		length = measured
	}
	buffer, err := make([]u8, length, allocator)
	if err != nil { return nil, .Out_Of_Memory }
	if !patched {
		copy(buffer, source)
		return buffer, .None
	}
	written, problem := walk(source, s, buffer)
	if problem != .None || written != length {
		delete(buffer, allocator)
		return nil, .Corrupt
	}
	return buffer, .None
}

// Compare the authored plan with the plan compiled from apply_access: each node
// with an agentSandbox patch has exactly the stated level, every other node keeps
// its access, and the graph has the same size.
check_applied :: proc(before, after: ^fp.Plan, s: ^Settings) -> Fault {
	prior, prior_ok := fp.summary(before)
	next, next_ok := fp.summary(after)
	if !prior_ok || !next_ok || prior.id != next.id || prior.nodes != next.nodes || prior.steps != next.steps ||
	   prior.edges != next.edges || prior.agents != next.agents {
		return .Not_Applied
	}
	for i in 0 ..< prior.nodes {
		a, a_ok := fp.node(before, fp.Node_Index(i))
		b, b_ok := fp.node(after, fp.Node_Index(i))
		if !a_ok || !b_ok || a.id != b.id || a.kind != b.kind { return .Not_Applied }
		want := a.access
		if setting, found := setting_of(s, a.id); found && setting.sandbox != "" {
			level, known := agentaccess.parse(setting.sandbox)
			if !known { return .Not_Applied }
			want = {level, .Stated}
		}
		if b.access != want { return .Not_Applied }
	}
	return .None
}
