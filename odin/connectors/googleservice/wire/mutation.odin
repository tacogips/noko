package google_service_wire

import "core:crypto/hash"
import "core:encoding/json"
import "core:mem"
import "core:strings"
import "../spec"

// The probe is already tied to the authorized origin and target. This decoder
// additionally requires the provider's typed resource identity and state.
mutation_evidence :: proc(id: spec.ID, target, probe: ^spec.Operands, body, token,
                          resource: string, after: bool) -> ([32]u8, bool) {
	secrets := [1]string{token}
	if id == .Billing_Link || id == .Billing_Unlink {
		info, fingerprint, ok := billing_info(body, target.project, secrets[:])
		if !ok {return {}, false}
		account := string(info.account[:info.account_len])
		matches := info.enabled && account == target.billing_account if id == .Billing_Link else
		           !info.enabled && account == ""
		return fingerprint, matches == after
	}
	doc: Document
	root, opened := object_open(&doc, body, spec.MAX_BODY_BYTES)
	defer object_close(&doc)
	if !opened {return {}, false}
	accepted := false
	#partial switch id {
	case .Projects_Delete, .Projects_Restore:
		tmp: [1024]u8
		out := Buffer{data = tmp[:]}
		if !project_record(root, probe.project, secrets[:], &out) {return {}, false}
		name, _ := root["name"].(json.String)
		if after && (resource != "" && resource != name ||
		   resource == "" && !spec.project_operand_valid(.Services_List, target.project)) {return {}, false}
		state, _ := root["state"].(json.String)
		want_deleted := (id == .Projects_Delete) == after
		accepted = state == ("DELETE_REQUESTED" if want_deleted else "ACTIVE")
	case .Keys_Restrict, .Keys_Delete, .Keys_Restore:
		tmp: [spec.MAX_OUTPUT_BYTES]u8
		out := Buffer{data = tmp[:]}
		if !key_record(root, probe.project, probe.key, secrets[:], &out) {return {}, false}
		deleted := false
		if raw, present := root["deleteTime"]; present {
			stamp, typed := raw.(json.String)
			if !typed || len(stamp) > 64 {return {}, false}
			deleted = stamp != ""
		}
		if id == .Keys_Restrict {
			name, _ := root["name"].(json.String)
			accepted = !deleted && (!after || key_restriction_matches(body, name, target.service))
		} else {
			accepted = deleted == ((id == .Keys_Delete) == after)
		}
	case .Overrides_Create, .Overrides_Update, .Overrides_Delete:
		accepted = override_evidence(id, target, probe, root, resource, after, secrets[:])
	}
	if !accepted {return {}, false}
	canonical, err := json.unparse(root, {sort_maps_by_key = true}, mem.arena_allocator(&doc.arena))
	if err != nil || len(canonical) > spec.MAX_OUTPUT_BYTES {return {}, false}
	fingerprint: [32]u8
	hash.hash_string_to_buffer(.SHA256, canonical, fingerprint[:])
	return fingerprint, true
}

@(private)
override_evidence :: proc(id: spec.ID, target, probe: ^spec.Operands, root: json.Object,
                          resource: string, after: bool, secrets: []string) -> bool {
	if _, present := root["nextPageToken"]; present {return false}
	raw, present := root["overrides"]
	if !present {return id == .Overrides_Create && !after || id == .Overrides_Delete && after}
	items, typed := raw.(json.Array)
	if !typed || len(items) > spec.MAX_ITEMS {return false}
	path: [MAX_PATH_BYTES]u8
	collection := Buffer{data = path[:]}
	quota_path(&collection, probe)
	write(&collection, "/")
	if collection.failed {return false}
	prefix := string(path[len("/v1beta1/"):collection.used])
	if id == .Overrides_Create && !after {return len(items) == 0}
	leaf := target.override
	if id == .Overrides_Create {
		if !strings.has_prefix(resource, prefix) {return false}
		leaf = resource[len(prefix):]
		if !spec.identifier(leaf) {return false}
	}
	found := false
	matches := false
	for item in items {
		entry, object := item.(json.Object)
		temp: [MAX_PATH_BYTES + 128]u8
		check := Buffer{data = temp[:]}
		if !object || !quota_record(.Overrides_List, entry, probe, secrets, &check) {return false}
		name, _ := entry["name"].(json.String)
		if name[len(prefix):] != leaf {continue}
		if found {return false}
		found = true
		text, _ := entry["overrideValue"].(json.String)
		value: spec.Operands
		if !spec.set_field(&value, .Value, text) {return false}
		matches = value.value == target.value
	}
	if id == .Overrides_Delete && after {return !found}
	return found && (!after || matches)
}
