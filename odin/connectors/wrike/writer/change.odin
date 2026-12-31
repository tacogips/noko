package wrike_writer

import "core:crypto/hash"
import "core:encoding/json"
import "core:mem"
import "core:strings"
import spec "../spec"
import wire "../wire"

MAX_DESCRIPTION :: 8192
MAX_TITLE :: 1024
MAX_LIST :: 100
MARKER_PREFIX :: "[noko-correlation:"

Change :: struct {
	op: spec.ID,
	target: spec.Target,
	title, status, importance, custom_status, correlation: string,
	description: Maybe(string),
	responsibles, followers, add_responsibles, remove_responsibles: []string,
	shares, add_shares, remove_shares: []string,
}

Field :: enum u8 {
	Title, Description, Status, Importance, Custom_Status,
	Responsibles, Followers, Add_Responsibles, Remove_Responsibles, Shares, Add_Shares, Remove_Shares,
}

Fact :: struct #packed {
	present: bool,
	digest: [32]u8,
	count: u8,
	members: [MAX_LIST][32]u8,
}
Facts :: [Field]Fact

Request :: struct {
	change: Change,
	path, body: string,
	facts: Facts,
}

valid_correlation :: proc "contextless" (s: string) -> bool {
	return len(s) <= 64 && spec.identifier(s)
}

valid :: proc(c: Change, tracker := false) -> bool {
	row := spec.get(c.op)
	if row.role != .Writer || !spec.valid_target(c.op, c.target.kind) || !spec.identifier(c.target.id) ||
	   !spec.text(c.title, MAX_TITLE) || row.method == .Post && strings.trim_space(c.title) == "" ||
	   c.title != "" && strings.trim_space(c.title) == "" {return false}
	desc, has_desc := c.description.?
	if has_desc {
		// Permit ordinary multi-line descriptions. Other control bytes remain invalid.
		if len(desc) > (12000 if tracker else MAX_DESCRIPTION) || strings.contains(desc, MARKER_PREFIX) ||
		   tracker && strings.contains(desc, "[riela-correlation:") {return false}
		start := 0
		for byte, index in transmute([]u8)desc {
			if byte == '\n' || byte == '\r' || byte == '\t' {
				if !spec.text(desc[start:index], 12000 if tracker else MAX_DESCRIPTION) {return false}
				start = index + 1
			}
		}
		if !spec.text(desc[start:], 12000 if tracker else MAX_DESCRIPTION) {return false}
	}
	if c.correlation != "" && (!valid_correlation(c.correlation) || row.method == .Put && !has_desc) {return false}
	if c.status != "" && c.status != "Active" && c.status != "Completed" &&
	   c.status != "Deferred" && c.status != "Cancelled" {return false}
	if c.importance != "" && c.importance != "High" && c.importance != "Normal" && c.importance != "Low" {
		return false
	}
	if c.custom_status != "" && !spec.identifier(c.custom_status) {return false}
	if c.custom_status != "" && c.status != "" {return false}
	for ids in ([?][]string{c.responsibles, c.followers, c.add_responsibles, c.remove_responsibles,
	                        c.shares, c.add_shares, c.remove_shares}) {
		if len(ids) > MAX_LIST {return false}
		for id, i in ids {
			if !spec.identifier(id) {return false}
			for prior in ids[:i] {if id == prior {return false}}
		}
	}
	for id in c.add_responsibles {
		for removed in c.remove_responsibles {if id == removed {return false}}
	}
	for id in c.add_shares {
		for removed in c.remove_shares {if id == removed {return false}}
	}
	task_create := len(c.responsibles) != 0 || len(c.followers) != 0
	task_update := len(c.add_responsibles) != 0 || len(c.remove_responsibles) != 0 || c.custom_status != ""
	folder_create := len(c.shares) != 0
	folder_update := len(c.add_shares) != 0 || len(c.remove_shares) != 0
	task_fields := c.status != "" || c.importance != ""
	return (!task_create || c.op == .Tasks_Create) && (!task_update || c.op == .Tasks_Update) &&
	       (!folder_create || c.op == .Folders_Create) && (!folder_update || c.op == .Folders_Update) &&
	       (!task_fields || c.op == .Tasks_Create || c.op == .Tasks_Update) &&
	       (c.title != "" || has_desc || task_create || task_update || folder_create || folder_update || task_fields)
}

marker :: proc(id: string, allocator: mem.Allocator) -> (string, bool) {
	if !valid_correlation(id) {return "", false}
	text, err := strings.concatenate({MARKER_PREFIX, id, "]"}, allocator)
	return text, err == nil
}

@(private)
BINDINGS := [Field]string{
	.Title = "title", .Description = "description", .Status = "status", .Importance = "importance",
	.Custom_Status = "customStatus", .Responsibles = "responsibles", .Followers = "followers",
	.Add_Responsibles = "addResponsibles", .Remove_Responsibles = "removeResponsibles",
	.Shares = "shareds", .Add_Shares = "addShareds", .Remove_Shares = "removeShareds",
}

build :: proc(c: Change, a: mem.Allocator, tracker := false) -> (Request, bool) {
	if !valid(c, tracker) {return {}, false}
	row := spec.get(c.op)
	path, err := strings.concatenate({
		"/folders/" if row.method == .Post else "/",
		"" if row.method == .Post else row.resource,
		"" if row.method == .Post else "/",
		c.target.id,
		"/" if row.method == .Post else "",
		row.resource if row.method == .Post else "",
	}, a)
	if err != nil {return {}, false}
	body := wire.Buffer{}
	body.data.allocator = a
	out := Request{change = c, path = path}
	desc, has_desc := c.description.?
	if c.correlation != "" {
		token, valid_marker := marker(c.correlation, a)
		if !valid_marker {return {}, false}
		parts := [3]string{desc, "\n" if desc != "" else "", token}
		if tracker {parts = {token, " ", desc}}
		tagged, status := strings.concatenate(parts[:], a)
		if status != nil {return {}, false}
		desc, has_desc = tagged, true
	}
	values := #partial [Field]string{
		.Title = c.title, .Description = desc, .Status = c.status, .Importance = c.importance,
		.Custom_Status = c.custom_status,
	}
	lists := #partial [Field][]string{
		.Responsibles = c.responsibles, .Followers = c.followers,
		.Add_Responsibles = c.add_responsibles, .Remove_Responsibles = c.remove_responsibles,
		.Shares = c.shares, .Add_Shares = c.add_shares, .Remove_Shares = c.remove_shares,
	}
	for binding, field in BINDINGS {
		if list := lists[field]; len(list) != 0 {
			data, encoded := json.marshal(list, {}, a)
			if encoded != nil {return {}, false}
			values[field] = string(data)
			out.facts[field].count = u8(len(list))
			for id, index in list {
				hash.hash_string_to_buffer(.SHA256, id, out.facts[field].members[index][:])
			}
		}
		if values[field] == "" && !(field == .Description && has_desc) {continue}
		wire.pair(&body, binding, values[field])
		out.facts[field].present = true
		hash.hash_string_to_buffer(.SHA256, values[field], out.facts[field].digest[:])
	}
	if body.failed || len(body.data) == 0 || len(body.data) > spec.MAX_DOCUMENT {return {}, false}
	out.body = string(body.data[:])
	return out, true
}

receipt_id :: proc(c: Change, row: json.Object, subject: string) -> (string, bool) {
	id := wire.member(row, "id")
	if !spec.identifier(id) {return "", false}
	if _, present := row["accountId"]; present && wire.member(row, "accountId") != subject {return "", false}
	if spec.get(c.op).method == .Put && id != c.target.id {return "", false}
	if spec.get(c.op).method == .Post && !wire.has_id(row["parentIds"], c.target.id) {return "", false}
	return id, true
}

// Correlation uses positive field evidence. For list changes the intent
// carries only hashes of the explicitly approved member identifiers.
facts_match :: proc(expected: ^Facts, row: json.Object, _: mem.Allocator) -> bool {
	field_names := [Field]string{
		.Title = "title", .Description = "description", .Status = "status", .Importance = "importance",
		.Custom_Status = "customStatusId", .Responsibles = "responsibleIds", .Followers = "followerIds",
		.Add_Responsibles = "responsibleIds", .Remove_Responsibles = "responsibleIds",
		.Shares = "sharedIds", .Add_Shares = "sharedIds", .Remove_Shares = "sharedIds",
	}
	for name, field in field_names {
		fact := &expected[field]
		if !fact.present {continue}
		if fact.count == 0 {
			text, exists := row[name].(json.String)
			if !exists {return false}
			got: [32]u8
			hash.hash_string_to_buffer(.SHA256, text, got[:])
			if got != fact.digest {return false}
			continue
		}
		list, exists := row[name].(json.Array)
		if !exists || len(list) > spec.MAX_PAGE_SIZE || int(fact.count) > MAX_LIST {return false}
		matched: [MAX_LIST]bool
		for item in list {
			text, string_value := item.(json.String)
			if !string_value || !spec.identifier(text) {return false}
			got: [32]u8
			hash.hash_string_to_buffer(.SHA256, text, got[:])
			for i in 0..<int(fact.count) {
				if got == fact.members[i] {matched[i] = true}
			}
		}
		present := field != .Remove_Responsibles && field != .Remove_Shares
		for m in matched[:int(fact.count)] {if m != present {return false}}
	}
	return true
}

field_name :: proc "contextless" (field: Field) -> string {return BINDINGS[field]}
