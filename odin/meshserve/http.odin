// Bounded HTTP/1.1 request heads and the sub task body. Pure and portable.
package meshserve

import "core:encoding/json"
import "core:strings"
import "core:unicode/utf8"

MAX_REQUEST :: 64 * 1024
MAX_HEAD :: 8 * 1024
MAX_TASK_ID :: 128
MAX_TOPIC :: 128
MAX_PAYLOAD :: 16 * 1024

Head_State :: enum u8 {
	Incomplete,
	Ready,
	Bad,
	Too_Large,
}

// The strings borrow from the request buffer.
Head :: struct {
	method, path:  string,
	authorization: string, // "" when the header is absent
	head_len:      int,
	content_length: int,
}

// Parse what has arrived so far. Transfer codings and repeated lengths are
// refused, so the body boundary is never ambiguous.
parse_head :: proc(data: []u8) -> (head: Head, state: Head_State) {
	text := string(data)
	end := strings.index(text, "\r\n\r\n")
	if end < 0 {
		return {}, len(data) > MAX_HEAD ? .Too_Large : .Incomplete
	}
	if end + 4 > MAX_HEAD {
		return {}, .Too_Large
	}
	head.head_len = end + 4
	rest := text[:end]
	line_end := strings.index(rest, "\r\n")
	line := line_end < 0 ? rest : rest[:line_end]
	rest = line_end < 0 ? "" : rest[line_end + 2:]
	first := strings.index_byte(line, ' ')
	last := strings.last_index_byte(line, ' ')
	if first <= 0 || last <= first + 1 || line[last + 1:] != "HTTP/1.1" {
		return {}, .Bad
	}
	head.method, head.path = line[:first], line[first + 1:last]
	if head.path[0] != '/' || strings.index_byte(head.path, ' ') >= 0 {
		return {}, .Bad
	}
	seen_length, seen_authorization := false, false
	for len(rest) > 0 {
		next_end := strings.index(rest, "\r\n")
		field := next_end < 0 ? rest : rest[:next_end]
		rest = next_end < 0 ? "" : rest[next_end + 2:]
		colon := strings.index_byte(field, ':')
		if colon <= 0 {
			return {}, .Bad
		}
		name, value := field[:colon], strings.trim(field[colon + 1:], " \t")
		if strings.equal_fold(name, "Transfer-Encoding") {
			return {}, .Bad
		}
		if strings.equal_fold(name, "Authorization") {
			if seen_authorization {
				return {}, .Bad
			}
			seen_authorization = true
			head.authorization = value
			continue
		}
		if !strings.equal_fold(name, "Content-Length") {
			continue
		}
		if seen_length || len(value) == 0 {
			return {}, .Bad
		}
		seen_length = true
		n := 0
		for c in transmute([]u8)value {
			if c < '0' || c > '9' {
				return {}, .Bad
			}
			// Saturate just past the limit so long digit strings cannot wrap.
			n = min(n * 10 + int(c - '0'), MAX_REQUEST + 1)
		}
		head.content_length = n
	}
	if head.content_length > MAX_REQUEST - head.head_len {
		return head, .Too_Large
	}
	return head, .Ready
}

Sub_Task :: struct {
	task_id, topic, payload: string,
}

@(private)
task_id_valid :: proc(id: string) -> bool {
	if len(id) < 1 || len(id) > MAX_TASK_ID {
		return false
	}
	for c in transmute([]u8)id {
		switch c {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '-', '_', '.', ':':
		case:
			return false
		}
	}
	return true
}

@(private)
text_valid :: proc(text: string, limit: int) -> bool {
	if len(text) < 1 || len(text) > limit || !utf8.valid_string(text) {
		return false
	}
	return strings.index_byte(text, 0) < 0
}

// One flat object only. The check bounds parser recursion before parsing.
@(private)
flat_object :: proc(data: []u8) -> bool {
	depth, opened := 0, 0
	quoted, escaped := false, false
	for c in data {
		switch {
		case escaped:
			escaped = false
		case quoted:
			escaped = c == '\\'
			quoted = c != '"'
		case c == '"':
			quoted = true
		case c == '{' || c == '[':
			depth += 1
			opened += 1
		case c == '}' || c == ']':
			depth -= 1
		}
		if depth > 1 || opened > 1 {
			return false
		}
	}
	return depth == 0 && opened == 1 && !quoted
}

// Exactly the three string fields. The result is owned by the temp allocator.
parse_sub_task :: proc(body: []u8) -> (task: Sub_Task, ok: bool) {
	trimmed := strings.trim(string(body), " \t\r\n")
	if !strings.has_prefix(trimmed, "{") || !strings.has_suffix(trimmed, "}") || !utf8.valid_string(trimmed) || !flat_object(body) {
		return {}, false
	}
	value, err := json.parse(body, .JSON, false, context.temp_allocator)
	if err != .None {
		return {}, false
	}
	object := value.(json.Object) or_return
	if len(object) != 3 {
		return {}, false
	}
	id := object["task_id"].(json.String) or_return
	topic := object["topic"].(json.String) or_return
	payload := object["payload"].(json.String) or_return
	task = Sub_Task{string(id), string(topic), string(payload)}
	return task, task_id_valid(task.task_id) && text_valid(task.topic, MAX_TOPIC) && text_valid(task.payload, MAX_PAYLOAD)
}

// Exactly {"task_id":ID}. The result is owned by the temp allocator.
parse_cancel :: proc(body: []u8) -> (id: string, ok: bool) {
	trimmed := strings.trim(string(body), " \t\r\n")
	if !strings.has_prefix(trimmed, "{") || !strings.has_suffix(trimmed, "}") || !utf8.valid_string(trimmed) || !flat_object(body) {
		return "", false
	}
	value, err := json.parse(body, .JSON, false, context.temp_allocator)
	if err != .None {
		return "", false
	}
	object := value.(json.Object) or_return
	if len(object) != 1 {
		return "", false
	}
	task_id := object["task_id"].(json.String) or_return
	return string(task_id), task_id_valid(string(task_id))
}
