package servicemanifest

import catalog "../connectors/catalog"
import "core:unicode/utf8"

EFFECTS_SCHEMA :: "noko.service.effects/1"
EFFECT_ID_BYTES :: 256
EFFECT_OPERATIONS_MAX :: 16

Connector_Effect :: enum u8 {
	Invalid, Read_Private, Read_Public, Read_Local, Write_Local, Read_Public_Write_Local,
	Write_Remote, Delete_Remote, Send_Model,
}

Effect_Condition :: enum u8 { Cli_Only, Activation_Required, Separate_Approval_Required }

Effect_Reason :: enum u8 {
	Cli_Only, Activation_Required, Separate_Approval_Required, Missing_Route,
	Unsupported_Platform, Deferred, Varies_By_Operation,
}

// Numeric fields are GraphQL Ints. An absent bit omits the field in CLI JSON
// and produces null when explicitly selected in GraphQL.
Effect_Limit :: enum u8 {
	Files_Min, Files_Max, Leaf_Bytes, Directory_Bytes, Catalog_Files_Max,
	Input_Default_Bytes, Input_Bytes, Markdown_Default_Bytes, Markdown_Bytes,
	Batch_Input_Default_Bytes, Batch_Input_Bytes, Batch_Output_Default_Bytes, Batch_Output_Bytes,
	Work_Default, Work_Max, Reads_Default, Reads_Max,
	Release, Input_Release_1_Bytes, Input_Release_2_Bytes, Output_Bytes, Encoded_Bytes,
	Url_Bytes, Key_Bytes, Response_Default_Bytes, Response_Bytes, Body_Bytes,
	Chars_Default, Chars_Max, Redirects_Default, Redirects_Max, Timeout_Default_Seconds, Timeout_Seconds,
	Feed_Default_Items, Feed_Items, Feed_Scan_Entries, Feed_Markup_Angles, Markup_Depth, Field_Bytes,
	Collection_Pages, Collection_Depth, Collection_Queue, Collection_Links, Collection_Items,
	Collection_Requests, Collection_Decoded_Bytes, Request_Timeout_Seconds, Link_Url_Bytes,
	Strategy_Items, Strategy_Bytes, Model_Input_Bytes, Model_Answer_Bytes,
}

Effect_Limits :: struct {
	present: bit_set[Effect_Limit; u64],
	values: [Effect_Limit]u32,
}

effect_limit_set :: proc(l: ^Effect_Limits, field: Effect_Limit, value: u32) {
	l.present += {field}
	l.values[field] = value
}

Effect_Operation :: struct {
	id, cli, input, output: string,
	effect: Connector_Effect,
	grants: []string,
	persistence, requirements: string,
	platforms: catalog.Platforms,
	linked: bool,
	condition: Effect_Condition,
	limits: Effect_Limits,
}

Effect_Row :: struct {
	id, family: string,
	version: u32,
	private_read: bool,
	deferred: bool,
	operations: []Effect_Operation,
}

// Immutable metadata borrowed from the host. No grant, authority handle or
// executable callback can be stored here. Keep the operation backing storage
// alive and unmodified for the lifetime of the snapshot and its consumers.
Effects :: struct {
	rows: [MAX_OPERATIONS]Effect_Row,
	count: int,
	platform: catalog.Platform,
	valid: bool,
}

effect_reason :: proc(o: Effect_Operation, platform: catalog.Platform) -> Effect_Reason {
	if !o.linked {return .Missing_Route}
	if platform not_in o.platforms {return .Unsupported_Platform}
	switch o.condition {
	case .Cli_Only: return .Cli_Only
	case .Activation_Required: return .Activation_Required
	case .Separate_Approval_Required: return .Separate_Approval_Required
	}
	return .Missing_Route
}

effect_row_reason :: proc(row: Effect_Row, platform: catalog.Platform) -> Effect_Reason {
	if row.deferred {return .Deferred}
	reason := effect_reason(row.operations[0], platform)
	for o in row.operations[1:] {
		if effect_reason(o, platform) != reason {return .Varies_By_Operation}
	}
	return reason
}

@(private)
effect_row_ok :: proc(row: Effect_Row) -> bool {
	if !effect_text_ok(row.id, EFFECT_ID_BYTES) || !effect_text_ok(row.family, 64) ||
	   row.version == 0 || row.version > u32(max(i32)) || len(row.operations) > EFFECT_OPERATIONS_MAX {
		return false
	}
	if row.deferred {return len(row.operations) == 0 && !row.private_read}
	if len(row.operations) == 0 {return false}
	for o, i in row.operations {
		if !effect_text_ok(o.id, 64) || !effect_text_ok(o.cli, 512) ||
		   !effect_text_ok(o.input, 64) || !effect_text_ok(o.output, 64) ||
		   !effect_text_ok(o.persistence, 512) || !effect_text_ok(o.requirements, 512) ||
		   o.effect <= .Invalid || o.effect > .Send_Model ||
		   o.condition > .Separate_Approval_Required ||
		   o.platforms == {} || o.platforms - {.Darwin, .Linux, .Windows} != {} ||
		   len(o.grants) > EFFECT_OPERATIONS_MAX {return false}
		for prior in row.operations[:i] {
			if prior.id == o.id {return false}
		}
		for grant, j in o.grants {
			if !effect_text_ok(grant, 64) {return false}
			for prior in o.grants[:j] {
				if prior == grant {return false}
			}
		}
		for field in Effect_Limit {
			if field in o.limits.present && o.limits.values[field] > u32(max(i32)) {return false}
		}
	}
	return true
}

@(private)
effect_text_ok :: proc(text: string, max_bytes: int) -> bool {
	return len(text) > 0 && len(text) <= max_bytes && utf8.valid_string(text)
}

// Validate and sort the entire comparison before publishing any rows. Duplicate
// IDs fail even if the current profile could not see either copy.
effects_compile :: proc(rows: []Effect_Row, platform: catalog.Platform) -> (Effects, Error) {
	if len(rows) > MAX_OPERATIONS {return {}, .Budget}
	if platform > .Windows {return {}, .Bad_Input}
	snapshot := Effects{platform = platform}
	for row in rows {
		if !effect_row_ok(row) {return {}, .Bad_Input}
		at := snapshot.count
		for at > 0 && snapshot.rows[at-1].id > row.id {
			snapshot.rows[at] = snapshot.rows[at-1]
			at -= 1
		}
		if at > 0 && snapshot.rows[at-1].id == row.id {return {}, .Duplicate_Key}
		snapshot.rows[at] = row
		snapshot.count += 1
	}
	snapshot.valid = true
	return snapshot, .None
}

Effect_Selection :: struct {
	indices: [MAX_OPERATIONS]int,
	count: int,
	scopes: Scopes,
}

effects_select :: proc(snapshot: ^Effects, ceiling: Scopes, req: Request) -> (Effect_Selection, Error) {
	if snapshot == nil || !snapshot.valid {return {}, .Bad_Input}
	if .Discover not_in ceiling {return {}, .Denied}
	if req.has_requested && req.requested - ceiling != {} {return {}, .Not_Granted}
	if req.executable_only {return {}, .Denied}
	selected := Effect_Selection{scopes = req.requested if req.has_requested else ceiling}
	for row, i in snapshot.rows[:snapshot.count] {
		if req.id != "" && row.id != req.id {continue}
		if .Discover not_in selected.scopes || (row.private_read && .Read not_in selected.scopes) {
			if req.id != "" {return {}, .Denied}
			continue
		}
		selected.indices[selected.count] = i
		selected.count += 1
	}
	if req.id != "" && selected.count == 0 {return {}, .Unknown_Id}
	return selected, .None
}
