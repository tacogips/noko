package google_service_wire

import "core:encoding/json"
import "core:strings"
import "../spec"

@(private)
safe_identifier :: proc(id: string, secrets: []string) -> bool {
	if !spec.identifier(id) {return false}
	for secret in secrets {
		if secret != "" && strings.contains(id, secret) {return false}
	}
	return true
}

project_result :: proc(body, project: string, secrets: []string, output: []u8) -> (string, bool) {
	doc: Document
	root, ok := object_open(&doc, body, spec.MAX_BODY_BYTES)
	defer object_close(&doc)
	if !ok {return "", false}
	dst := Buffer{data = output[:min(len(output), spec.MAX_OUTPUT_BYTES)]}
	if !project_record(root, project, secrets, &dst) {return "", false}
	write(&dst, "\n")
	if dst.failed {return "", false}
	return string(output[:dst.used]), true
}

@(private)
project_record :: proc(root: json.Object, project: string, secrets: []string, dst: ^Buffer) -> bool {
	name, _ := root["name"].(json.String)
	id, _ := root["projectId"].(json.String)
	state, _ := root["state"].(json.String)
	if !strings.has_prefix(name, "projects/") {return false}
	number := name[len("projects/"):]
	if !safe_identifier(number, secrets) || !safe_identifier(id, secrets) ||
	   (project != "" && (number != project &&
	    (spec.project_operand_valid(.Services_List, project) || id != project))) {return false}
	for i in 0..<len(number) {
		if number[i] < '0' || number[i] > '9' {return false}
	}
	if state != "ACTIVE" && state != "DELETE_REQUESTED" {return false}
	write(dst, "{\"name\":\"", name, "\",\"projectId\":\"", id, "\",\"state\":\"", state, "\"}")
	return !dst.failed
}

key_result :: proc(body, project, key: string, secrets: []string, output: []u8) -> (string, bool) {
	doc: Document
	root, ok := object_open(&doc, body, spec.MAX_BODY_BYTES)
	defer object_close(&doc)
	if !ok {return "", false}
	dst := Buffer{data = output[:min(len(output), spec.MAX_OUTPUT_BYTES)]}
	if !key_record(root, project, key, secrets, &dst) {return "", false}
	write(&dst, "\n")
	if dst.failed {return "", false}
	return string(output[:dst.used]), true
}

@(private)
key_record :: proc(root: json.Object, project, key: string, secrets: []string, dst: ^Buffer) -> bool {
	if !safe_identifier(project, secrets) {return false}
	name, _ := root["name"].(json.String)
	name_bytes: [2 * spec.MAX_ID_BYTES + len("projects//locations/global/keys/")]u8
	expected := Buffer{data = name_bytes[:]}
	write(&expected, "projects/", project, "/locations/global/keys/")
	if expected.failed || !strings.has_prefix(name, string(name_bytes[:expected.used])) {return false}
	id := name[expected.used:]
	if !safe_identifier(id, secrets) || (key != "" && key != id) {return false}

	write(dst, "{\"name\":\"", name, "\",\"apiTargets\":[")
	if raw, present := root["restrictions"]; present {
		restrictions, valid := raw.(json.Object)
		if !valid {return false}
		if targets, has_targets := restrictions["apiTargets"]; has_targets {
			items, valid_items := targets.(json.Array)
			if !valid_items || len(items) > spec.MAX_PERMISSIONS {return false}
			seen: [spec.MAX_PERMISSIONS]string
			for item, i in items {
				target, valid_target := item.(json.Object)
				if !valid_target {return false}
				service, _ := target["service"].(json.String)
				if !safe_identifier(service, secrets) {return false}
				for prior in seen[:i] {
					if prior == service {return false}
				}
				seen[i] = service
				if i > 0 {write(dst, ",")}
				write(dst, "{\"service\":\"", service, "\"}")
			}
		}
	}
	write(dst, "]}")
	return !dst.failed
}

// The verification read must identify the new key and contain exactly the
// approved restrictions. Any other restriction shape is conservatively unknown.
key_restriction_matches :: proc(body, name, service: string) -> bool {
	doc: Document
	root, ok := object_open(&doc, body, spec.MAX_BODY_BYTES)
	defer object_close(&doc)
	if !ok {return false}
	actual, named := root["name"].(json.String)
	restrictions, restricted := root["restrictions"].(json.Object)
	if !named || actual != name || !restricted || len(restrictions) != 1 {return false}
	targets, typed := restrictions["apiTargets"].(json.Array)
	if !typed || len(targets) != 1 {return false}
	target, object := targets[0].(json.Object)
	if !object || len(target) != 1 {return false}
	allowed, valid := target["service"].(json.String)
	return valid && allowed == service
}
