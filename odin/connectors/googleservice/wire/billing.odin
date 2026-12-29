package google_service_wire

import "core:crypto/hash"
import "core:encoding/json"
import "core:mem"
import "core:strings"
import "../spec"

Billing_Info :: struct {
	enabled: bool,
	account: [spec.MAX_ID_BYTES]u8,
	account_len: int,
}

billing_info :: proc(body, project: string, secrets: []string) -> (Billing_Info, [32]u8, bool) {
	if !spec.identifier(project) {return {}, {}, false}
	doc: Document
	root, ok := object_open(&doc, body, spec.MAX_STATE_BYTES)
	defer object_close(&doc)
	if !ok {return {}, {}, false}
	project_id, has_project := root["projectId"].(json.String)
	name, has_name := root["name"].(json.String)
	on, has_enabled := root["billingEnabled"].(json.Boolean)
	if !has_project || !has_name || !has_enabled || project_id != project ||
	   !strings.has_prefix(name, "projects/") || !strings.has_suffix(name, "/billingInfo") ||
	   len(name) != len("projects//billingInfo") + len(project_id) ||
	   name[len("projects/"):len(name) - len("/billingInfo")] != project_id {return {}, {}, false}

	info := Billing_Info{enabled = bool(on)}
	if raw_account, given := root["billingAccountName"]; given {
		account, is_text := raw_account.(json.String)
		if !is_text {return {}, {}, false}
		if account != "" {
			if !strings.has_prefix(account, "billingAccounts/") {return {}, {}, false}
			id := account[len("billingAccounts/"):]
			if !spec.identifier(id) {return {}, {}, false}
			for secret in secrets {
				if secret != "" && strings.contains(account, secret) {return {}, {}, false}
			}
			info.account_len = copy(info.account[:], id)
		}
	}
	if info.enabled && info.account_len == 0 {return {}, {}, false}
	canonical, err := json.unparse(root, {sort_maps_by_key = true}, mem.arena_allocator(&doc.arena))
	if err != nil || len(canonical) > spec.MAX_OUTPUT_BYTES {return {}, {}, false}
	fingerprint: [32]u8
	hash.hash_string_to_buffer(.SHA256, canonical, fingerprint[:])
	return info, fingerprint, true
}

billing_result :: proc(body, project: string, secrets: []string, output: []u8) -> (string, bool) {
	info, _, ok := billing_info(body, project, secrets)
	if !ok {return "", false}
	dst := Buffer{data = output[:min(len(output), spec.MAX_OUTPUT_BYTES)]}
	write(&dst, "{\"billingEnabled\":", "true" if info.enabled else "false", ",\"billingAccountName\":\"")
	if info.account_len > 0 {write(&dst, "billingAccounts/", string(info.account[:info.account_len]))}
	write(&dst, "\"}\n")
	if dst.failed {return "", false}
	return string(output[:dst.used]), true
}
