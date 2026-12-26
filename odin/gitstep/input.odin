package gitstep

// What the two operations take from their rendered configuration (section 6.1).
// Templates are those of package datastep: a whole string is one {{ path }}.

import "core:encoding/json"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:unicode/utf8"
import ds "../datastep"

Commit_Input :: struct {message: string, files: []string}

// Renders the whole configuration object against the step input. Everything
// returned borrows `a`, an arena the caller owns.
@(private)
rendered_config :: proc(config, input: string, input_as: ds.Input_As, stop: ds.Stop, a: mem.Allocator) -> (json.Object, Reason) {
	wrapped, werr := strings.concatenate({`{"payload":`, config, `}`}, a)
	if werr != nil {return nil, .Memory}
	out, oerr := make([]u8, MAX_OUTPUT, a)
	if oerr != nil {return nil, .Memory}
	n, reason := ds.evaluate({op = .Compose, config = wrapped, input = input, input_as = input_as, stop = stop}, out, a)
	#partial switch reason {
	case .None:
	case .Limit:         return nil, .Too_Large
	case .Out_Of_Memory: return nil, .Memory
	case .Cancelled:     return nil, .Timeout
	case:                return nil, .Input
	}
	value, err := json.parse_string(string(out[:n]), .JSON, true, a)
	if err == .Out_Of_Memory {return nil, .Memory}
	if err != .None {return nil, .Input}
	object, is_object := value.(json.Object)
	if !is_object {return nil, .Input}
	return object, .None
}

@(private)
ascii_lower :: proc(s: string, a: mem.Allocator) -> (string, bool) {
	out, err := make([]u8, len(s), a)
	if err != nil {return "", false}
	for i in 0 ..< len(s) {
		c := s[i]
		out[i] = c + 32 if c >= 'A' && c <= 'Z' else c
	}
	return string(out), true
}

// One repository relative file name. "." and ".." components and any ".git"
// component are refused.
path_ok :: proc(path: string) -> bool {
	if len(path) < 1 || len(path) > MAX_PATH || !utf8.valid_string(path) {return false}
	if path[0] == '/' || path[0] == ':' {return false}
	start := 0
	for i in 0 ..= len(path) {
		if i < len(path) && path[i] != '/' {
			if path[i] == 0 || path[i] == '\r' || path[i] == '\n' {return false}
			continue
		}
		part := path[start:i]
		if part == "" || part == "." || part == ".." || strings.equal_fold(part, ".git") {return false}
		start = i + 1
	}
	return true
}

// The trimmed commit message; ok is false outside 1 to MAX_MESSAGE bytes.
message_trim :: proc(message: string) -> (string, bool) {
	if !utf8.valid_string(message) || strings.index_byte(message, 0) >= 0 {return "", false}
	text := strings.trim_space(message)
	if len(text) < 1 || len(text) > MAX_MESSAGE {return "", false}
	return text, true
}

// A full local branch name that git accepts as a reference.
branch_ok :: proc(ref: string) -> bool {
	PREFIX :: "refs/heads/"
	if len(ref) <= len(PREFIX) || len(ref) > MAX_PATH || !strings.has_prefix(ref, PREFIX) || !utf8.valid_string(ref) {
		return false
	}
	name := ref[len(PREFIX):]
	if strings.contains(name, "..") || strings.contains(name, "@{") || name[len(name) - 1] == '.' {return false}
	start := 0
	for i in 0 ..= len(name) {
		if i < len(name) && name[i] != '/' {
			switch name[i] {
			case 0 ..= ' ', 127, '~', '^', ':', '?', '*', '[', '\\': return false
			}
			continue
		}
		part := name[start:i]
		if part == "" || part[0] == '.' || strings.has_suffix(part, ".lock") {return false}
		start = i + 1
	}
	return true
}

// The sorted, unique file list. Names that differ only in ASCII case are one
// file on the usual macOS volume and are refused.
@(private)
file_list :: proc(value: json.Value, a: mem.Allocator) -> ([]string, Reason) {
	array, is_array := value.(json.Array)
	if !is_array || len(array) < 1 || len(array) > MAX_FILES {return nil, .Files}
	files, ferr := make([]string, len(array), a)
	lowered, lerr := make([]string, len(array), a)
	if ferr != nil || lerr != nil {return nil, .Memory}
	for item, i in array {
		text, is_text := item.(json.String)
		if !is_text || !path_ok(string(text)) {return nil, .Files}
		files[i] = string(text)
		low, ok := ascii_lower(files[i], a)
		if !ok {return nil, .Memory}
		lowered[i] = low
	}
	slice.sort(lowered)
	for i in 1 ..< len(lowered) {
		if lowered[i] == lowered[i - 1] {return nil, .Files}
	}
	slice.sort(files)
	return files, .None
}

// Everything returned borrows `a`.
commit_input :: proc(config, input: string, input_as: ds.Input_As, stop: ds.Stop, a: mem.Allocator) -> (Commit_Input, Reason) {
	object, reason := rendered_config(config, input, input_as, stop, a)
	if reason != .None {return {}, reason}
	raw, is_text := object["commitMessageTemplate"].(json.String)
	if !is_text {return {}, .Message}
	message, good := message_trim(string(raw))
	if !good {return {}, .Message}
	files, files_reason := file_list(object["committedFilesTemplate"], a)
	if files_reason != .None {return {}, files_reason}
	return {message, files}, .None
}

push_input :: proc(config, input: string, input_as: ds.Input_As, stop: ds.Stop, a: mem.Allocator) -> (Oid, Reason) {
	object, reason := rendered_config(config, input, input_as, stop, a)
	if reason != .None {return {}, reason}
	raw, is_text := object["expectedCommitHashTemplate"].(json.String)
	if !is_text {return {}, .Expected_Commit}
	oid, good := oid_parse(string(raw))
	if !good {return {}, .Expected_Commit}
	return oid, .None
}
