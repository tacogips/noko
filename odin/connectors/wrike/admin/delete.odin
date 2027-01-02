package wrike_admin

import "core:encoding/json"
import "core:mem"
import "core:strings"
import spec "../spec"
import wire "../wire"

Group_Removal :: struct {group, confirmed: string}

build :: proc(r: Group_Removal, allocator: mem.Allocator) -> (string, bool) {
	if !spec.identifier(r.group) || r.group != r.confirmed {return "", false}
	path, err := strings.concatenate({"/groups/", r.group}, allocator)
	return path, err == nil
}

confirmed_id :: proc(r: Group_Removal, value: json.Value, tenant: string) -> (string, bool) {
	if text, scalar := value.(json.String); scalar {
		return text, spec.identifier(r.group) && text == r.group && r.confirmed == r.group
	}
	row, object := value.(json.Object)
	if !object {return "", false}
	got := wire.member(row, "id")
	if !spec.identifier(r.group) || got != r.group || r.confirmed != r.group {return "", false}
	if _, present := row["accountId"]; present && wire.member(row, "accountId") != tenant {
		return "", false
	}
	return got, true
}
