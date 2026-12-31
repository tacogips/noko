package wrike_reader

import "core:encoding/json"
import "core:mem"
import "core:strings"
import gql "../../../../vendor/odin-graphql/graphql"
import "../spec"
import "../wire"

// Scope identities are checked even when the caller did not select them.
matches :: proc(r: Request, obj: json.Object, tenant: string) -> bool {
	id := wire.member(obj, "id")
	if !spec.identifier(id) {return false}
	if _, present := obj["accountId"]; present && wire.member(obj, "accountId") != tenant {return false}
	if !spec.listing(r.op) {return id == r.target.id}
	switch r.target.kind {
	case .Account: return r.target.id == tenant
	case .Task: return wire.member(obj, "taskId") == r.target.id
	case .Space: return wire.member(obj, "spaceId") == r.target.id
	case .Folder, .Project:
		if r.op == .Attachments_List {return wire.member(obj, "folderId") == r.target.id}
		if wire.has_id(obj["parentIds"], r.target.id) {return true}
		descendants, _ := r.filters.descendants.?
		return descendants && wire.has_id(obj["superParentIds"], r.target.id)
	case .Invalid, .Attachment, .Group: return false
	}
	return false
}

row_value :: proc(op: spec.ID, obj: json.Object, hidden: string, allocator: mem.Allocator) -> (gql.Value, bool) {
	fields := Task_fields[:]
	#partial switch op {
	case .Folders_Get, .Folders_List: fields = Folder_fields[:]
	case .Attachments_Get, .Attachments_List: fields = Attachment_fields[:]
	case .Tasks_Get, .Tasks_List:
	case: return {}, false
	}
	return shape(obj, fields, hidden, allocator)
}

@(private)
shape :: proc(obj: json.Object, schema: []gql.Field_Def, hidden: string, a: mem.Allocator) -> (gql.Value, bool) {
	out, err := make([]gql.Field_Value, len(schema), a)
	if err != nil {return {}, false}
	n := 0
	for field in schema {
		raw, present := obj[field.name]
		if !present {continue}
		value, ok := shape_value(raw, field.type, hidden, a)
		if !ok {return {}, false}
		out[n] = {field.name, value}
		n += 1
	}
	return gql.v_obj(out[:n]), true
}

@(private)
shape_value :: proc(v: json.Value, typ: gql.Type_Ref, hidden: string, a: mem.Allocator) -> (gql.Value, bool) {
	if wire.null(v) {return gql.v_null(), true}
	wrap := typ.wrap
	if len(wrap) > 0 && wrap[0] == .Non_Null {wrap = wrap[1:]}
	if len(wrap) > 0 && wrap[0] == .List {
		list, ok := v.(json.Array)
		if !ok {return {}, false}
		items, err := make([]gql.Value, len(list), a)
		if err != nil {return {}, false}
		for entry, i in list {
			item, valid := shape_value(entry, {typ.name, wrap[1:]}, hidden, a)
			if !valid {return {}, false}
			items[i] = item
		}
		return gql.v_list(items), true
	}
	switch typ.name {
	case "ID", "String":
		text, ok := v.(json.String)
		if !ok || typ.name == "ID" && !spec.identifier(text) ||
		   hidden != "" && strings.contains(text, hidden) {return {}, false}
		cloned, err := strings.clone(text, a)
		return gql.v_str(cloned), err == nil
	case "Int":
		value, ok := v.(json.Integer)
		return gql.v_int(i64(value)), ok && value >= i64(min(i32)) && value <= i64(max(i32))
	case "Boolean":
		value, ok := v.(json.Boolean)
		return gql.v_bool(bool(value)), ok
	}
	obj, ok := v.(json.Object)
	if !ok {return {}, false}
	for t in types {
		if t.name == typ.name && t.kind == .Object {return shape(obj, t.fields, hidden, a)}
	}
	return {}, false
}

connection :: proc(items: []gql.Value, cursor: string, a: mem.Allocator) -> (gql.Value, bool) {
	fields, fe := make([]gql.Field_Value, 2, a)
	page, pe := make([]gql.Field_Value, 2, a)
	cursor_copy, ce := strings.clone(cursor, a)
	if fe != nil || pe != nil || ce != nil {return {}, false}
	page[0] = {"resultCount", gql.v_int(i64(len(items)))}
	page[1] = {"nextPageToken", gql.v_str(cursor_copy) if cursor_copy != "" else gql.v_null()}
	fields[0], fields[1] = {"nodes", gql.v_list(items)}, {"pageInfo", gql.v_obj(page)}
	return gql.v_obj(fields), true
}

download_value :: proc(path: string, count: u64, content_type: string, a: mem.Allocator) -> (gql.Value, bool) {
	if count > spec.MAX_BODY {return {}, false}
	fields, e := make([]gql.Field_Value, 3, a)
	saved, se := strings.clone(path, a)
	media, me := strings.clone(content_type, a)
	if e != nil || se != nil || me != nil {return {}, false}
	fields[0] = {"path", gql.v_str(saved)}
	fields[1] = {"byteCount", gql.v_int(i64(count))}
	fields[2] = {"contentType", gql.v_str(media) if media != "" else gql.v_null()}
	return gql.v_obj(fields), true
}
