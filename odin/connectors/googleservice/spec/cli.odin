// Parse only the tail after "connector google-service". The grant flag is
// a requested operation, which must still be authorized against live policy.
package google_service_spec

import "core:strings"

Mode :: enum u8 {Invalid, Help, Read, Plan, Apply, Status}

Selection :: struct {
	mode: Mode,
	id: ID,
	account, grant, intent, confirmation, snapshot, step: string,
	operands: Operands,
}

parse :: proc(args: []string) -> (Selection, bool) {
	if len(args) == 0 || len(args) == 1 && args[0] == "--help" {
		return {mode = .Help}, true
	}
	row := select(VERSION, args[0])
	if row.id == .Invalid {return {}, false}
	if len(args) == 2 && args[1] == "--help" {return {mode = .Help, id = row.id}, true}

	next := Selection{id = row.id}
	for index := 1; index < len(args); index += 1 {
		flag := args[index]
		if flag == "--plan" {
			if next.mode != .Invalid {return {}, false}
			next.mode = .Plan
			continue
		}
		index += 1
		if index == len(args) || args[index] == "" || strings.has_prefix(args[index], "--") {return {}, false}
		value := args[index]
		switch flag {
		case "--account":
			if next.account != "" || !account_name(value) {return {}, false}
			next.account = value
		case "--grant":
			if next.grant != "" || value != row.grant {return {}, false}
			next.grant = value
		case "--apply", "--status":
			if next.mode != .Invalid || !identifier(value) {return {}, false}
			next.intent = value
			next.mode = .Apply if flag == "--apply" else .Status
		case "--confirm":
			if next.confirmation != "" || !hex_digest(value) {return {}, false}
			next.confirmation = value
		case "--snapshot":
			if next.snapshot != "" || len(value) > MAX_ID_BYTES {return {}, false}
			next.snapshot = value
		case "--step":
			if next.step != "" || !identifier(value) {return {}, false}
			next.step = value
		case:
			if !strings.has_prefix(flag, "--") {return {}, false}
			found := false
			for field in Field {
				if field_name(field) != flag[2:] {continue}
				found = field in row.fields && set_field(&next.operands, field, value)
				break
			}
			if !found {return {}, false}
		}
	}
	if next.account == "" || next.grant == "" {return {}, false}
	if (next.confirmation != "") != (next.mode == .Apply) {return {}, false}
	if (next.snapshot != "") != (next.step != "") {return {}, false}
	if next.snapshot != "" && next.mode != .Plan {return {}, false}
	if !row.mutation {
		if next.mode != .Invalid {return {}, false}
		next.mode = .Read
	} else if next.mode == .Invalid {return {}, false}
	if next.mode == .Status || next.snapshot != "" {
		if next.operands.fields != {} {return {}, false}
	} else {
		if !valid(row.id, &next.operands) {return {}, false}
		if !project_operand_valid(row.id, next.operands.project) {return next, false}
	}
	return next, true
}

@(private)
hex_digest :: proc(text: string) -> bool {
	if len(text) != 64 {return false}
	for index in 0..<len(text) {
		c := text[index]
		if !(c >= '0' && c <= '9' || c >= 'a' && c <= 'f') {return false}
	}
	return true
}

// Same accepted spelling as the Google account store. Kept here because the
// spec is imported by pure consumers without the credential store.
account_name :: proc(text: string) -> bool {
	if len(text) == 0 || len(text) > 64 {return false}
	for index in 0..<len(text) {
		c := text[index]
		if c >= 'a' && c <= 'z' || c >= '0' && c <= '9' {continue}
		if index == 0 || !(c == '-' || c == '_') {return false}
	}
	return true
}

// Public entry points require the canonical numeric parent on routes whose
// remote results or poll names echo a project number.
project_operand_valid :: proc(id: ID, project: string) -> bool {
	#partial switch id {
	case .Services_List, .Services_Enable, .Keys_List, .Keys_Get, .Keys_Create,
	     .Keys_Restrict, .Keys_Delete, .Keys_Restore, .Quotas_List, .Overrides_List,
	     .Overrides_Create, .Overrides_Update, .Overrides_Delete:
		if project == "" || len(project) > 19 || project[0] == '0' {return false}
		value: i64
		for at in 0..<len(project) {
			ch := project[at]
			if ch < '0' || ch > '9' {return false}
			digit := i64(ch - '0')
			if value > (max(i64) - digit) / 10 {return false}
			value = value * 10 + digit
		}
	}
	return true
}
