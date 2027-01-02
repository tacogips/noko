// Pure CLI grammar, admission rules and transitions of `noko workflow register`
// and `noko workflow self-improve`. No IO and no catalog or session store.
// Parsed strings borrow argv.
package workflowregister

import "core:strings"
import "core:unicode/utf8"

// Mirrors the catalog, flow plan and session run ID limits. Host tests pin the
// agreement with the production values.
ID_MAX_BYTES :: 128
DIGEST_HEX_BYTES :: 64
TEXT_MAX_BYTES :: 4096
REASON_BUDGET_BYTES :: 256
SESSION_TAG_PREFIX :: "session:"

REGISTER_USAGE :: "usage: noko workflow register <SOURCE> [--id ID] [--overwrite] [--output text|json]\n"
SELF_IMPROVE_USAGE :: "usage: noko workflow self-improve <WORKFLOW> --source-session-id ID (--dry-run | --yes) [--change-set-id ID] [--expected-digest HEX64] [--proposal-id ID] [--reason TEXT]\n"

Output :: enum u8 {Text, Json}

Register_Args :: struct {
	source, id:        string,
	has_id, overwrite: bool,
	output:            Output,
}

Self_Improve_Args :: struct {
	workflow, session_text:                      string,
	session:                                     u64,
	change_set_id, expected_digest, proposal_id: string,
	reason:                                      string,
	has_reason, dry_run, yes:                    bool,
}

Parse_Error :: enum u8 {
	None,
	Removed_Flag,
	Review_Session,
	Unknown_Flag,
	Duplicate_Flag,
	Missing_Value,
	Extra_Argument,
	Missing_Operand,
	Invalid_Output,
	Invalid_Id,
	Invalid_Session,
	Invalid_Digest,
	Invalid_Reason,
	Mode_Required,
	Apply_Arguments_Required,
}

parse_message :: proc(e: Parse_Error) -> string {
	switch e {
	case .None:
		return ""
	case .Removed_Flag:
		return "this flag has been removed"
	case .Review_Session:
		return "--review-session-id is not accepted; admitted source session evidence replaces it"
	case .Unknown_Flag:
		return "unknown flag"
	case .Duplicate_Flag:
		return "duplicate flag"
	case .Missing_Value:
		return "a flag requires a value"
	case .Extra_Argument:
		return "unexpected extra argument"
	case .Missing_Operand:
		return "a required argument is missing"
	case .Invalid_Output:
		return "--output must be text or json"
	case .Invalid_Id:
		return "invalid workflow ID"
	case .Invalid_Session:
		return "invalid source session ID"
	case .Invalid_Digest:
		return "--expected-digest must be 64 lowercase hex characters"
	case .Invalid_Reason:
		return "invalid --reason"
	case .Mode_Required:
		return "exactly one of --dry-run or --yes is required"
	case .Apply_Arguments_Required:
		return "--yes requires --change-set-id, --expected-digest and --reason"
	}
	return "invalid arguments"
}

// The catalog identifier grammar.
valid_id :: proc(id: string) -> bool {
	if len(id) == 0 || len(id) > ID_MAX_BYTES {return false}
	for i in 0 ..< len(id) {
		c := id[i]
		alnum := (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9')
		if !alnum && (i == 0 || (c != '.' && c != '_' && c != '-')) {return false}
		if c == '.' && i > 0 && id[i - 1] == '.' {return false}
	}
	return true
}

valid_hex_digest :: proc(text: string) -> bool {
	if len(text) != DIGEST_HEX_BYTES {return false}
	for i in 0 ..< len(text) {
		c := text[i]
		if !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')) {return false}
	}
	return true
}

// Canonical positive u64 decimal, no sign and no leading zero.
session_number :: proc(text: string) -> (u64, bool) {
	if len(text) == 0 || text[0] == '0' {return 0, false}
	v: u64
	for i in 0 ..< len(text) {
		c := text[i]
		if c < '0' || c > '9' {return 0, false}
		d := u64(c - '0')
		if v > (max(u64) - d) / 10 {return 0, false}
		v = v * 10 + d
	}
	return v, true
}

// The audit reason shares one byte budget with the session tag.
valid_reason :: proc(reason: string, session_text: string) -> bool {
	if len(strings.trim_space(reason)) == 0 || !utf8.valid_string(reason) {return false}
	for c in reason {
		if c < 32 || (c >= 127 && c <= 159) {return false}
	}
	return len(reason) + len(SESSION_TAG_PREFIX) + len(session_text) <= REASON_BUDGET_BYTES
}

@(private)
Flag :: struct {
	name, value: string,
	inline:      bool,
}

@(private)
split_flag :: proc(arg: string) -> Flag {
	at := strings.index_byte(arg, '=')
	if at < 0 {return {name = arg}}
	return {name = arg[:at], value = arg[at + 1:], inline = true}
}

@(private)
REMOVED_FLAGS := [4]string{"--mutable", "--workflow-definition-dir", "--session-store", "--exclude-mutable"}

// Removed flags are refused before any other diagnosis.
@(private)
removed :: proc(args: []string, review: bool) -> Parse_Error {
	for arg in args {
		name := split_flag(arg).name
		for gone in REMOVED_FLAGS {
			if name == gone {return .Removed_Flag}
		}
		if review && name == "--review-session-id" {return .Review_Session}
	}
	return .None
}

// The value of a value flag, from `=value` or the following argument.
@(private)
flag_value :: proc(args: []string, i: ^int, flag: Flag) -> (string, bool) {
	if flag.inline {return flag.value, true}
	if i^ + 1 >= len(args) || strings.has_prefix(args[i^ + 1], "--") {return "", false}
	i^ += 1
	return args[i^], true
}

parse_register :: proc(args: []string) -> (out: Register_Args, err: Parse_Error) {
	if e := removed(args, false); e != .None {return {}, e}
	seen_id, seen_overwrite, seen_output, seen_source: bool
	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if arg == "-" || !strings.has_prefix(arg, "-") {
			if seen_source {return {}, .Extra_Argument}
			seen_source = true
			out.source = arg
			continue
		}
		flag := split_flag(arg)
		switch flag.name {
		case "--overwrite":
			if flag.inline {return {}, .Unknown_Flag}
			if seen_overwrite {return {}, .Duplicate_Flag}
			seen_overwrite, out.overwrite = true, true
		case "--id":
			if seen_id {return {}, .Duplicate_Flag}
			value, ok := flag_value(args, &i, flag)
			if !ok {return {}, .Missing_Value}
			if !valid_id(value) {return {}, .Invalid_Id}
			seen_id, out.has_id, out.id = true, true, value
		case "--output":
			if seen_output {return {}, .Duplicate_Flag}
			value, ok := flag_value(args, &i, flag)
			if !ok {return {}, .Missing_Value}
			switch value {
			case "text":
				out.output = .Text
			case "json":
				out.output = .Json
			case:
				return {}, .Invalid_Output
			}
			seen_output = true
		case:
			return {}, .Unknown_Flag
		}
	}
	if !seen_source || len(out.source) == 0 {return {}, .Missing_Operand}
	return out, .None
}

parse_self_improve :: proc(args: []string) -> (out: Self_Improve_Args, err: Parse_Error) {
	if e := removed(args, true); e != .None {return {}, e}
	names := [7]string{"--source-session-id", "--change-set-id", "--expected-digest", "--proposal-id", "--reason", "--dry-run", "--yes"}
	seen: [7]bool
	has_workflow := false
	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if !strings.has_prefix(arg, "-") {
			if has_workflow {return {}, .Extra_Argument}
			has_workflow, out.workflow = true, arg
			continue
		}
		flag := split_flag(arg)
		index := -1
		for name, k in names {
			if flag.name == name {index = k}
		}
		if index < 0 {return {}, .Unknown_Flag}
		if seen[index] {return {}, .Duplicate_Flag}
		seen[index] = true
		if index >= 5 {
			if flag.inline {return {}, .Unknown_Flag}
			if index == 5 {out.dry_run = true} else {out.yes = true}
			continue
		}
		value, ok := flag_value(args, &i, flag)
		if !ok {return {}, .Missing_Value}
		switch index {
		case 0:
			out.session_text = value
		case 1:
			if !valid_id(value) {return {}, .Invalid_Id}
			out.change_set_id = value
		case 2:
			if !valid_hex_digest(value) {return {}, .Invalid_Digest}
			out.expected_digest = value
		case 3:
			if !valid_id(value) {return {}, .Invalid_Id}
			out.proposal_id = value
		case 4:
			out.reason, out.has_reason = value, true
		}
	}
	if !has_workflow || !seen[0] {return {}, .Missing_Operand}
	if !valid_id(out.workflow) {return {}, .Invalid_Id}
	number, number_ok := session_number(out.session_text)
	if !number_ok {return {}, .Invalid_Session}
	out.session = number
	if out.dry_run == out.yes {return {}, .Mode_Required}
	if out.yes && (!seen[1] || !seen[2] || !seen[4]) {return {}, .Apply_Arguments_Required}
	if out.has_reason && !valid_reason(out.reason, out.session_text) {return {}, .Invalid_Reason}
	return out, .None
}
