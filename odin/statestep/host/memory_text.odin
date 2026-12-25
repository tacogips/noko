// The text projection of memory records, ported from payload_text and
// record_projection of the Rust memory.rs. Pure.
package statestephost

import policy "../../cachepolicy"
import "core:mem"
import "core:strings"
import "core:unicode/utf8"

MAX_TEXT_DEPTH :: 4
MAX_TEXT_ITEMS :: 5
MAX_TEXT_FILES :: 10

// The first limit runes, with "..." when something was cut. The result may
// borrow text.
@(private)
truncate_runes :: proc(text: string, limit: int, a: mem.Allocator) -> string {
	if utf8.rune_count_in_string(text) <= limit {return text}
	n := 0
	for _, at in text {
		if n == limit {
			out, err := strings.concatenate({text[:at], "..."}, a)
			return out if err == nil else ""
		}
		n += 1
	}
	return text
}

// Looks below the members of path, which are separated by '/'.
@(private)
at_path :: proc(v: policy.Value, path: string) -> (policy.Value, bool) {
	value := v
	rest := path
	for part in strings.split_iterator(&rest, "/") {
		next, found := policy.member(value, part)
		if !found {return {}, false}
		value = next
	}
	return value, true
}

@(private)
TEXT_PATHS := [?]string{"text", "replyText", "message", "input/text", "payload/text", "payload/replyText", "payload/event/input/text", "event/input/text"}

// canonical JSON sorts object keys, as sort_all_objects does in Rust. The
// result may borrow value.
payload_text :: proc(value: policy.Value, depth: int, a: mem.Allocator) -> string {
	if depth >= MAX_TEXT_DEPTH {return truncate_runes(policy.canonical(value, a), 300, a)}
	#partial switch value.kind {
	case .String: return value.text
	case .Array:
		b := strings.builder_make(a)
		for item, i in value.items {
			if i == MAX_TEXT_ITEMS {break}
			if i > 0 {strings.write_string(&b, "; ")}
			strings.write_string(&b, payload_text(item, depth + 1, a))
		}
		return strings.to_string(b)
	case .Object:
		for path in TEXT_PATHS {
			found, ok := at_path(value, path)
			if !ok {continue}
			if text := payload_text(found, depth + 1, a); text != "" {return text}
		}
		return truncate_runes(policy.canonical(value, a), 500, a)
	}
	return policy.canonical(value, a)
}

// One line: `#<id> <time> [<node>] <payload> files: <path>; <path>`.
record_line :: proc(b: ^strings.Builder, record: policy.Value, a: mem.Allocator) {
	id, _ := policy.member(record, "recordId")
	registered, _ := policy.member(record, "registeredAt")
	node, _ := policy.member(record, "nodeId")
	payload, _ := policy.member(record, "payload")
	files, _ := policy.member(record, "files")
	strings.write_byte(b, '#')
	strings.write_string(b, id.text)
	strings.write_byte(b, ' ')
	strings.write_string(b, registered.text)
	if node.kind == .String {
		strings.write_string(b, " [")
		strings.write_string(b, node.text)
		strings.write_byte(b, ']')
	}
	strings.write_byte(b, ' ')
	strings.write_string(b, truncate_runes(payload_text(payload, 0, a), 500, a))
	if len(files.items) == 0 {return}
	strings.write_string(b, " files: ")
	for file, i in files.items {
		if i == MAX_TEXT_FILES {break}
		if i > 0 {strings.write_string(b, "; ")}
		strings.write_string(b, file.text)
	}
}
