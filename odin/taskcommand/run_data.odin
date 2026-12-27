package taskcommand

import "core:mem"
import "core:strconv"
import "core:strings"
import ds "../datastep"

@(private)
is_selector :: proc(plugin: string) -> bool {
	return plugin == ds.op_id(.Select)
}

@(private)
selector_payload_key :: proc(file: string) -> bool {
	if file == "" {return true} // inline node
	if strings.has_suffix(file, "/") {return false}
	for c in file {
		if c == '\\' || c == ':' || c < 32 {return false}
	}
	rest := file
	for {
		part, found := strings.split_iterator(&rest, "/")
		if !found {return true}
		if part == "" || part == "." || part == ".." {return false}
	}
}

// Only the parser's structural object span reaches here. Drop whitespace
// outside strings and preserve escapes and number spellings byte for byte.
@(private)
selector_config :: proc(config: Json, arena: mem.Allocator) -> (string, bool) {
	source := config.text
	if config.kind != .Object || len(source) == 0 || len(source) > ds.MAX_CONFIG_BYTES {return "", false}
	bytes, err := make([]u8, len(source), arena)
	if err != nil {return "", false}
	quoted, escaped := false, false
	n := 0
	for i in 0 ..< len(source) {
		c := source[i]
		if !quoted && (c == ' ' || c == '\n' || c == '\t' || c == '\r') {continue}
		bytes[n] = c
		n += 1
		if escaped {
			escaped = false
		} else if quoted && c == '\\' {
			escaped = true
		} else if c == '"' {
			quoted = !quoted
		}
	}
	pinned := string(bytes[:n]) // arena owns the full allocation
	if ds.check_config(.Select, pinned, context.allocator) != .None {return "", false}
	return pinned, true
}

@(private = "file")
Input_Encoding :: struct {
	dst: []u8, // nil on the sizing pass
	n, nodes: int,
	stop: ds.Stop,
}

@(private = "file")
input_put :: proc(w: ^Input_Encoding, s: string) -> bool {
	if len(s) > ds.MAX_VALUE_BYTES - w.n {return false}
	if w.dst != nil {
		if len(s) > len(w.dst) - w.n || copy(w.dst[w.n:], s) != len(s) {return false}
	}
	w.n += len(s)
	return true
}

@(private = "file")
input_quote :: proc(w: ^Input_Encoding, s: string) -> bool {
	if len(s) > ds.MAX_VALUE_BYTES - w.n {return false}
	input_put(w, `"`) or_return
	start := 0
	for i in 0 ..< len(s) {
		if i > 0 && i % 65536 == 0 && w.stop.check != nil && w.stop.check(w.stop.ctx) {return false}
		c := s[i]
		if c >= 32 && c != '"' && c != '\\' {continue}
		input_put(w, s[start:i]) or_return
		start = i + 1
		switch c {
		case '"':  input_put(w, `\"`) or_return
		case '\\': input_put(w, `\\`) or_return
		case:
			hex := "0123456789abcdef"
			escape := [6]u8{'\\', 'u', '0', '0', hex[c >> 4], hex[c & 15]}
			input_put(w, string(escape[:])) or_return
		}
	}
	return input_put(w, s[start:]) && input_put(w, `"`)
}

@(private = "file")
input_value :: proc(w: ^Input_Encoding, value: Json, depth: int) -> bool {
	if depth > ds.MAX_PARSE_DEPTH || w.nodes >= ds.MAX_NODES {return false}
	if w.nodes % 1024 == 0 && w.stop.check != nil && w.stop.check(w.stop.ctx) {return false}
	w.nodes += 1
	switch value.kind {
	case .Null: return input_put(w, "null")
	case .Bool: return input_put(w, "true" if value.boolean else "false")
	case .Number: return input_put(w, value.text)
	case .String: return input_quote(w, value.text)
	case .Array, .Object:
		object := value.kind == .Object
		if object && len(value.keys) != len(value.items) {return false}
		input_put(w, "{" if object else "[") or_return
		for item, i in value.items {
			if i > 0 {input_put(w, ",") or_return}
			if object {
				input_quote(w, value.keys[i]) or_return
				input_put(w, ":") or_return
			}
			input_value(w, item, depth + 1) or_return
		}
		return input_put(w, "}" if object else "]")
	}
	return false
}

Selector_Result :: struct {
	value: Json,
	canonical: string,
}

@(private = "file")
selector_count :: proc(value: Json, key: string) -> (count: int, valid: bool) {
	item := json_get(value, key) or_return
	if item.kind != .Number {return 0, false}
	n, ok := strconv.parse_int(item.text, 10)
	return n, ok && n >= 0 && n <= ds.MAX_ROWS
}

// Result allocations belong to result_arena. Input and evaluator allocations
// are released before returning. The stop callback is borrowed synchronously.
select_array :: proc(node: Node, variables: ^Variables, stop: ds.Stop, scratch, result_arena: mem.Allocator) -> (result: Selector_Result, ok: bool) {
	if node.kind != .Select || node.config == "" {return {}, false}
	current := variables_object(variables)
	size := Input_Encoding{stop = stop}
	input_value(&size, current, 0) or_return
	input, input_err := make([]u8, size.n, scratch)
	if input_err != nil {return {}, false}
	defer delete(input, scratch)
	encoding := Input_Encoding{dst = input, stop = stop}
	if !input_value(&encoding, current, 0) || encoding.n != size.n {return {}, false}

	buffer, output_err := make([]u8, ds.MAX_VALUE_BYTES, scratch)
	if output_err != nil {return {}, false}
	defer delete(buffer, scratch)
	n, reason := ds.evaluate({op = .Select, config = node.config, input = string(input), input_as = .Json, stop = stop}, buffer, scratch)
	if reason != .None || n <= 0 || n > len(buffer) {return {}, false}
	canonical, clone_err := strings.clone_from_bytes(buffer[:n], result_arena)
	if clone_err != nil {return {}, false}
	value := json_parse(canonical, result_arena) or_return
	if value.kind != .Object || len(value.keys) != 3 {return {}, false}
	items := json_get(value, "items") or_return
	matched := selector_count(value, "matchedCount") or_return
	total := selector_count(value, "inputCount") or_return
	if items.kind != .Array || len(items.items) > matched || matched > total {return {}, false}
	return {value = value, canonical = canonical}, true
}

// Copy the parallel arrays before applying the selector's three bindings.
// The immutable JSON leaves already belong to the command arena.
stage_selection :: proc(variables: ^Variables, result: Selector_Result, arena: mem.Allocator) -> (Variables, bool) {
	count := len(variables.keys)
	if len(variables.items) != count || result.value.kind != .Object ||
	   len(result.value.keys) != 3 || len(result.value.items) != 3 || count > max(int) - 3 {return {}, false}
	keys, keys_err := make([dynamic]string, count, count + 3, arena)
	if keys_err != nil {return {}, false}
	items, items_err := make([dynamic]Json, count, count + 3, arena)
	if items_err != nil {return {}, false}
	if copy(keys[:], variables.keys[:]) != count || copy(items[:], variables.items[:]) != count {return {}, false}
	for key, i in result.value.keys {
		index := -1
		for name, j in keys {
			if name == key {index = j; break}
		}
		value := result.value.items[i]
		if index >= 0 {
			items[index] = value
		} else {
			if added, err := append(&keys, key); added != 1 || err != nil {return {}, false}
			if added, err := append(&items, value); added != 1 || err != nil {return {}, false}
		}
	}
	return {keys = keys, items = items}, true
}

// The caller supplies the stop observed before recording and whether the
// guarded record committed. A committed record has verified the live owner.
publish_selection :: proc(variables, staged: ^Variables, running: bool, stop: Run_Refusal, recorded: bool) -> bool {
	if !running || stop != .None || !recorded || staged == nil {return false}
	if staged == variables || len(staged.keys) < 3 || len(staged.keys) != len(staged.items) {return false}
	variables^ = staged^
	staged^ = {}
	return true
}

// Compare the same canonical values as converged, without allocating a
// serialization of a potentially large staged array. Number spellings matter.
selection_converged :: proc(loop: Loop, staged: ^Variables) -> bool {
	if !loop.has_until {return false}
	value, found := json_get(variables_object(staged), loop.until_variable)
	return found && same_selection_value(value, loop.until_equals)
}

@(private = "file")
same_selection_value :: proc(a, b: Json) -> bool {
	if a.kind != b.kind {return false}
	switch a.kind {
	case .Null: return true
	case .Bool: return a.boolean == b.boolean
	case .Number, .String: return a.text == b.text
	case .Array, .Object:
		if len(a.items) != len(b.items) {return false}
		for item, i in a.items {
			other: Json
			if a.kind == .Object {
				other = json_get(b, a.keys[i]) or_return
			} else {
				other = b.items[i]
			}
			same_selection_value(item, other) or_return
		}
	}
	return true
}
