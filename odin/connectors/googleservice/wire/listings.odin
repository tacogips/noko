package google_service_wire

import "core:encoding/json"
import "core:strings"
import "../spec"

MAX_CURSOR_BYTES :: 256

Cursor :: struct {
	bytes: [MAX_CURSOR_BYTES]u8,
	length: int,
}

// Tracks enabled service identities across the complete unpublished result.
Enabled_Services :: struct {
	names: [spec.MAX_ITEMS][spec.MAX_ID_BYTES]u8,
	lengths: [spec.MAX_ITEMS]int,
}

listing_key :: proc(id: spec.ID) -> string {
	#partial switch id {
	case .Projects_List: return "projects"
	case .Services_List: return "services"
	case .Keys_List: return "keys"
	case .Quotas_List: return "metrics"
	case .Overrides_List: return "overrides"
	}
	return ""
}

// Appends validated records to a caller-owned, unpublished aggregate. On
// refusal the offset is restored so that a partial page cannot be published.
append_listing :: proc(id: spec.ID, body, project: string, already: int, secrets: []string, dst: ^Buffer, enabled: ^Enabled_Services = nil, operands: ^spec.Operands = nil) -> (int, Cursor, bool) {
	field := listing_key(id)
	if field == "" || already < 0 || already > spec.MAX_ITEMS || dst.failed {return 0, {}, false}
	doc: Document
	root, ok := object_open(&doc, body, spec.MAX_BODY_BYTES)
	defer object_close(&doc)
	if !ok {return 0, {}, false}
	cursor: Cursor
	if value, present := root["nextPageToken"]; present {
		text, typed := value.(json.String)
		if !typed || len(text) > len(cursor.bytes) {return 0, {}, false}
		for secret in secrets {
			if secret != "" && strings.contains(text, secret) {return 0, {}, false}
		}
		cursor.length = copy(cursor.bytes[:], text)
	}
	raw, present := root[field]
	if !present {return 0, cursor, true}
	items, typed := raw.(json.Array)
	if !typed || len(items) > spec.MAX_ITEMS - already {return 0, {}, false}

	start := dst.used
	for item, index in items {
		record, object := item.(json.Object)
		if already != 0 || index != 0 {write(dst, ",")}
		accepted := false
		if object {
			#partial switch id {
			case .Projects_List: accepted = project_record(record, "", secrets, dst)
			case .Keys_List: accepted = key_record(record, project, "", secrets, dst)
			case .Quotas_List, .Overrides_List: accepted = quota_record(id, record, operands, secrets, dst)
			case .Services_List:
				accepted = service_record(record, project, secrets, dst)
				if accepted && enabled != nil {
					accepted = remember_enabled(record, project, already + index, enabled)
				}
			}
		}
		if !accepted || dst.failed {
			dst.used = start
			return 0, {}, false
		}
	}
	return len(items), cursor, true
}

@(private)
service_record :: proc(root: json.Object, project: string, secrets: []string, dst: ^Buffer) -> bool {
	name, _ := root["name"].(json.String)
	state, _ := root["state"].(json.String)
	if !safe_identifier(project, secrets) || !strings.has_prefix(name, "projects/") ||
	   (state != "ENABLED" && state != "DISABLED") {return false}
	tail := name[len("projects/"):]
	last := strings.index(tail, "/services/")
	if last < 0 || tail[:last] != project ||
	   !safe_identifier(tail[last + len("/services/"):], secrets) {return false}
	write(dst, "{\"name\":\"", name, "\",\"state\":\"", state, "\"}")
	return !dst.failed
}

@(private)
remember_enabled :: proc(root: json.Object, project: string, index: int, seen: ^Enabled_Services) -> bool {
	// The parent and service component have already passed service_record.
	state, _ := root["state"].(json.String)
	if state != "ENABLED" {return false}
	name, _ := root["name"].(json.String)
	service := name[len("projects//services/") + len(project):]
	for at in 0..<index {
		if len(service) == seen.lengths[at] && service == string(seen.names[at][:len(service)]) {
			return false
		}
	}
	seen.lengths[index] = copy(seen.names[index][:], service)
	return true
}

// IAM test responses may return only a subset of the exact requested names.
permissions_result :: proc(body: string, requested, secrets: []string, output: []u8) -> (string, bool) {
	if len(requested) == 0 || len(requested) > spec.MAX_PERMISSIONS {return "", false}
	doc: Document
	root, ok := object_open(&doc, body, spec.MAX_STATE_BYTES)
	defer object_close(&doc)
	if !ok {return "", false}
	dst := Buffer{data = output[:min(len(output), spec.MAX_OUTPUT_BYTES)]}
	write(&dst, "{\"permissions\":[")
	if raw, present := root["permissions"]; present {
		items, array := raw.(json.Array)
		if !array || len(items) > len(requested) {return "", false}
		seen: bit_set[0..<spec.MAX_PERMISSIONS; u32]
		for item, index in items {
			name, typed := item.(json.String)
			if !typed || !safe_identifier(name, secrets) {return "", false}
			found := false
			for permission, at in requested {
				if name != permission {continue}
				if at in seen {return "", false}
				seen += {at}
				found = true
				break
			}
			if !found {return "", false}
			if index > 0 {write(&dst, ",")}
			write(&dst, "\"", name, "\"")
		}
	}
	write(&dst, "]}\n")
	if dst.failed {return "", false}
	return string(output[:dst.used]), true
}
