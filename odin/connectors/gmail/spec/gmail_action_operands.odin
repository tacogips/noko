package gmail_action_spec

import "core:encoding/json"
import "core:mem"
import "core:strings"
import "core:unicode/utf8"
import account "../../googleservice/spec"

account_name :: account.account_name

Selection :: struct {
	values: [Option]string,
	first: int, // zero is absent
}

identifier :: proc(s: string, cap := 128) -> bool {
	if len(s) == 0 || len(s) > cap {return false}
	for c in transmute([]u8)s {
		if !(c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || c == '-' || c == '_') {return false}
	}
	return true
}

text :: proc(s: string, cap: int) -> bool {
	if len(s) == 0 || len(s) > cap || !utf8.valid_string(s) {return false}
	for c in transmute([]u8)s {
		if c < 0x20 || c == 0x7f {return false}
	}
	return true
}

hex :: proc(s: string, width: int) -> bool {
	if len(s) != width {return false}
	for c in transmute([]u8)s {
		if !(c >= 'a' && c <= 'f' || c >= '0' && c <= '9') {return false}
	}
	return true
}

save_path :: proc(s: string) -> bool {
	if !text(s, LIMITS[.Save]) || s[0] != '/' {return false}
	rest := s[1:]
	for {
		head, sep, tail := strings.partition(rest, "/")
		if head == "" || head == "." || head == ".." || len(head) > 255 {return false}
		if sep == "" {return true}
		rest = tail
	}
}

system_label :: proc(id: string) -> bool {
	if strings.has_prefix(id, "CATEGORY_") {return true}
	switch id {
	case "INBOX", "SPAM", "TRASH", "UNREAD", "STARRED", "IMPORTANT", "SENT", "DRAFT", "CHAT", "ALL_MAIL":
		return true
	}
	return false
}

@(private)
id_list :: proc(src: string, items: []string) -> (int, bool) {
	if src == "" {return 0, true}
	rest := src
	for n in 0..<len(items) {
		id, sep, tail := strings.partition(rest, ",")
		if !identifier(id) {return 0, false}
		for old in items[:n] {
			if old == id {return 0, false}
		}
		items[n] = id
		if sep == "" {return n + 1, true}
		rest = tail
	}
	return 0, false
}

// The inputs to either JSON parser are already constrained by the source bound.
@(private)
operand_json :: proc(src: string, a: mem.Allocator) -> (json.Value, bool) {
	if src == "" || !utf8.valid_string(src) || strings.index_byte(src, 0) >= 0 ||
	   strings.has_prefix(src, "\ufeff") {return nil, false}
	value, err := json.parse(src, .JSON, false, a)
	return value, err == .None
}

// The label object's decoded name is borrowed from the given allocator.
label_target :: proc(id: ID, label, target_id: string, a: mem.Allocator) -> (string, bool) {
	value, valid := operand_json(label, a)
	object, ok := value.(json.Object)
	if !valid || !ok {return "", false}
	if member, present := object["id"]; present {
		spelling, is_text := member.(json.String)
		if !is_text || id == .Create_Label || string(spelling) != target_id {return "", false}
	}
	if id == .Create_Label {
		name, is_text := object["name"].(json.String)
		if !is_text || !utf8.valid_string(string(name)) || len(name) == 0 || strings.index_byte(string(name), 0) >= 0 {return "", false}
		return string(name), true
	}
	return target_id, true
}

label_ids :: proc(src: string, a: mem.Allocator) -> (json.Array, bool) {
	value, valid := operand_json(src, a)
	items, ok := value.(json.Array)
	if !valid || !ok {return nil, false}
	for item in items {
		id, is_text := item.(json.String)
		if !is_text || !identifier(string(id)) {return nil, false}
	}
	return items, true
}

target_matches :: proc(id: ID, s: Selection, target: string, a: mem.Allocator) -> bool {
	switch get(id).allowance {
	case .Modify, .Delete, .Labels:
		if s.values[.Ids] != "" {return s.values[.Ids] == target}
		if id == .Create_Label {
			actual, ok := label_target(id, s.values[.Label], "", a)
			return ok && actual == target
		}
		return s.values[.Id] != "" && s.values[.Id] == target
	case .None, .Send, .Import, .Insert:
		return target == ""
	}
	return false
}

selection_valid :: proc(id: ID, s: Selection, a: mem.Allocator) -> bool {
	row := get(id)
	if row.id == .Invalid || s.first < 0 || s.first > 100 || s.values[.First] != "" {return false}
	seen: Options
	if s.first != 0 {seen += {.First}}
	for value, opt in s.values {
		if value == "" {continue}
		seen += {opt}
		bound := LIMITS[opt]
		if opt == .Id && id == .Attachment_Get {bound = 2048}
		if len(value) > bound || !utf8.valid_string(value) || strings.index_byte(value, 0) >= 0 {return false}
		switch opt {
		case .Id, .Message, .Thread, .Thread_Id:
			if !identifier(value, bound) {return false}
		case .Q, .After:
			if !text(value, bound) {return false}
		case .Save:
			if !save_path(value) {return false}
		case .Mail_Hash, .Raw_Hash:
			if !hex(value, 64) {return false}
		case .As_Attachment:
			if value != "true" {return false}
		case .Deleted, .Never_Mark_Spam, .Process_For_Calendar:
			if value != "true" && value != "false" {return false}
		case .Internal_Date_Source:
			if value != "dateHeader" && value != "receivedTime" {return false}
		case .Ids, .Add, .Remove, .Label, .Label_Ids, .First:
		}
	}
	if seen & row.required != row.required || seen - (row.required | row.optional) != {} {return false}
	if (id == .Update_Label || id == .Delete_Label) && system_label(s.values[.Id]) {return false}
	if .Label in seen {
		if _, ok := label_target(id, s.values[.Label], s.values[.Id], a); !ok {return false}
	}
	if .Label_Ids in seen {
		if _, ok := label_ids(s.values[.Label_Ids], a); !ok {return false}
	}
	if .Ids in seen {
		ids: [1000]string
		if _, ok := id_list(s.values[.Ids], ids[:]); !ok {return false}
	}
	if seen & {.Add, .Remove} != {} {
		add, remove: [100]string
		na, ok_a := id_list(s.values[.Add], add[:])
		nr, ok_r := id_list(s.values[.Remove], remove[:])
		if !ok_a || !ok_r {return false}
		for lhs in add[:na] {
			for rhs in remove[:nr] {
				if lhs == rhs {return false}
			}
		}
	}
	return true
}
