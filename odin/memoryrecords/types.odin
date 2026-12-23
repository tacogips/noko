// Workflow-scoped memory records. This package owns typed commands, canonical
// values, authorization, write decisions and query admission. It performs no
// IO and reaches no CLI, SQLite or provider, so an external replay can drive it.
package memoryrecords

import "core:strings"
import "core:unicode"
import "core:unicode/utf8"

// Empty in every shipped build. A seeded defect for replay controls only.
MUTANT :: #config(RECORDS_MUTANT, "")

DEFAULT_LIMIT :: 30
MAX_LIMIT :: 100
MAX_SCAN_ROWS :: 1000
MAX_SCAN_BYTES :: 10_000_000
MAX_ROW_BYTES :: 1_000_000
MAX_PAYLOAD_BYTES :: 1_000_000
MAX_TEXT :: 256
MAX_FILE_BYTES :: 1024
MAX_ITEMS :: 128
MAX_PATTERNS :: 32
MAX_PATTERN_BYTES :: 1024
MAX_ARGV_BYTES :: 2_000_000
MAX_OUTPUT_BYTES :: 16_000_000
MAX_ROOT_BYTES :: 1024
MAX_HISTORY_LIMIT :: 1000

Verb :: enum u8 {
	Save,
	Load,
	Update,
	Search,
	Tags,
	Related_Ids,
	Metadata,
	History,
	Show_Version,
	Restore_Version,
	Undo,
	Redo,
	Retire_History,
}

@(rodata)
VERB_NAMES := [Verb]string {
	.Save        = "save",
	.Load        = "load",
	.Update      = "update",
	.Search      = "search",
	.Tags        = "tags",
	.Related_Ids = "related-ids",
	.Metadata    = "metadata",
	.History         = "history",
	.Show_Version    = "show-version",
	.Restore_Version = "restore-version",
	.Undo            = "undo",
	.Redo            = "redo",
	.Retire_History  = "retire-history",
}

// Keep preserves the stored files of an update. Clear and an empty Replace
// store no files.
Files_Mode :: enum u8 {
	Keep,
	Replace,
	Clear,
}

// One typed request. Every string and slice is borrowed through the call.
// record_id is zero when absent. node is the saved node of a save and an
// optional caller constraint of an update. payload is canonical JSON.
Command :: struct {
	verb:        Verb,
	memory_id:   string,
	root:        string,
	workflow:    string,
	node:        string,
	has_node:    bool,
	record_id:   i64,
	tags:        []string,
	related:     []i64,
	files:       []string,
	files_mode:  Files_Mode,
	payload:     string,
	patterns:    []string,
	limit:       int,
	max_payload: int,
	// Version commands only. Zero means absent.
	version:         i64,
	before_version:  i64,
	expected_head:   i64,
	through_version: i64,
	dry_run:         bool,
}

// One visible record. payload is canonical JSON text.
Record :: struct {
	id:            i64,
	memory_id:     string,
	workflow:      string,
	node:          string,
	has_node:      bool,
	registered_at: string,
	tags:          []string,
	related:       []i64,
	files:         []string,
	payload:       string,
}

valid_memory_id :: proc(s: string) -> bool {
	if len(s) < 1 || len(s) > 128 {
		return false
	}
	for c in transmute([]u8)s {
		switch c {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '_', '-':
		case:
			return false
		}
	}
	return true
}

clean_bytes :: proc(s: string, max_len: int) -> bool {
	return len(s) >= 1 && len(s) <= max_len && utf8.valid_string(s) && strings.index_byte(s, 0) < 0
}

// Workflow, node and tag values.
valid_text :: proc(s: string) -> bool {
	return clean_bytes(s, MAX_TEXT) && strings.trim_space(s) != ""
}

valid_file :: proc(s: string) -> bool {
	return clean_bytes(s, MAX_FILE_BYTES)
}

// The admitted literal subset of the legacy regex. Every accepted pattern is
// an ordinary substring, so matching never interprets syntax.
valid_pattern :: proc(s: string) -> bool {
	if !clean_bytes(s, MAX_PATTERN_BYTES) {
		return false
	}
	for r in s {
		if r != ' ' && r != '_' && r != '-' && !unicode.is_letter(r) && !unicode.is_digit(r) {
			return false
		}
	}
	return true
}

// Canonical positive decimal through the signed 64 bit maximum.
parse_positive :: proc(s: string) -> (value: i64, ok: bool) {
	if len(s) < 1 || len(s) > 19 || s[0] == '0' {
		return 0, false
	}
	for c in transmute([]u8)s {
		if c < '0' || c > '9' {
			return 0, false
		}
		d := i64(c - '0')
		if value > (max(i64) - d) / 10 {
			return 0, false
		}
		value = value * 10 + d
	}
	return value, true
}

// Fixed microsecond RFC3339 in UTC, so byte order is time order.
valid_timestamp :: proc(s: string) -> bool {
	shape := "0000-00-00T00:00:00.000000Z"
	if len(s) != len(shape) {
		return false
	}
	for i in 0 ..< len(s) {
		if shape[i] == '0' {
			if s[i] < '0' || s[i] > '9' {
				return false
			}
		} else if s[i] != shape[i] {
			return false
		}
	}
	two :: proc(text: string, at: int) -> int {
		return int(text[at] - '0') * 10 + int(text[at + 1] - '0')
	}
	month, day := two(s, 5), two(s, 8)
	return month >= 1 && month <= 12 && day >= 1 && day <= 31 && two(s, 11) < 24 && two(s, 14) < 60 && two(s, 17) < 60
}

// Full revalidation of one command, including the canonical payload. The
// store calls this so a direct caller gets the same refusals as the CLI.
valid_command :: proc(cmd: ^Command, allocator := context.allocator) -> bool {
	if !valid_memory_id(cmd.memory_id) || len(cmd.root) < 1 || len(cmd.root) > MAX_ROOT_BYTES {
		return false
	}
	if version_verb(cmd.verb) {
		return valid_version_command(cmd)
	}
	if cmd.version != 0 || cmd.before_version != 0 || cmd.expected_head != 0 || cmd.through_version != 0 || cmd.dry_run {
		return false
	}
	writes := cmd.verb == .Save || cmd.verb == .Update
	queries := cmd.verb == .Load || cmd.verb == .Search || cmd.verb == .Tags || cmd.verb == .Related_Ids
	filtered := cmd.verb == .Load || cmd.verb == .Search
	if cmd.verb != .Metadata && !valid_text(cmd.workflow) {
		return false
	}
	if cmd.has_node && (!writes || !valid_text(cmd.node)) {
		return false
	}
	if cmd.record_id < 0 || (cmd.verb == .Update && cmd.record_id == 0) || ((cmd.verb == .Save || cmd.verb == .Metadata) && cmd.record_id != 0) {
		return false
	}
	if len(cmd.tags) > MAX_ITEMS || len(cmd.related) > MAX_ITEMS || len(cmd.files) > MAX_ITEMS || len(cmd.patterns) > MAX_PATTERNS {
		return false
	}
	if (len(cmd.tags) > 0 || len(cmd.related) > 0 || len(cmd.patterns) > 0) && !(writes || filtered) {
		return false
	}
	if len(cmd.patterns) > 0 && !filtered {
		return false
	}
	for t in cmd.tags {
		if !valid_text(t) {
			return false
		}
	}
	for id in cmd.related {
		if id <= 0 {
			return false
		}
	}
	for f in cmd.files {
		if !valid_file(f) {
			return false
		}
	}
	if len(cmd.files) > 0 && (!writes || cmd.files_mode != .Replace) {
		return false
	}
	if cmd.files_mode == .Clear && cmd.verb != .Update {
		return false
	}
	for p in cmd.patterns {
		if !valid_pattern(p) {
			return false
		}
	}
	if queries && (cmd.limit < 1 || cmd.limit > MAX_LIMIT || cmd.max_payload < 1 || cmd.max_payload > MAX_PAYLOAD_BYTES) {
		return false
	}
	if writes {
		canonical, err := canonicalize(cmd.payload, allocator)
		if err != .None {
			return false
		}
		defer delete(canonical, allocator)
		return canonical == cmd.payload
	}
	return cmd.payload == ""
}
