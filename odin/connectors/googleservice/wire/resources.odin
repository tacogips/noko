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
	name, _ := root["name"].(json.String)
	id, _ := root["projectId"].(json.String)
	state, _ := root["state"].(json.String)
	if !strings.has_prefix(name, "projects/") {return "", false}
	number := name[len("projects/"):]
	if !safe_identifier(number, secrets) || !safe_identifier(id, secrets) ||
	   (number != project && id != project) {return "", false}
	for i in 0..<len(number) {
		if number[i] < '0' || number[i] > '9' {return "", false}
	}
	if state != "ACTIVE" && state != "DELETE_REQUESTED" {return "", false}
	dst := Buffer{data = output[:min(len(output), spec.MAX_OUTPUT_BYTES)]}
	write(&dst, "{\"name\":\"", name, "\",\"projectId\":\"", id, "\",\"state\":\"", state, "\"}\n")
	if dst.failed {return "", false}
	return string(output[:dst.used]), true
}

key_result :: proc(body, project, key: string, secrets: []string, output: []u8) -> (string, bool) {
	doc: Document
	root, ok := object_open(&doc, body, spec.MAX_BODY_BYTES)
	defer object_close(&doc)
	if !ok || !safe_identifier(project, secrets) || !safe_identifier(key, secrets) {return "", false}
	name, _ := root["name"].(json.String)
	name_bytes: [2 * spec.MAX_ID_BYTES + len("projects//locations/global/keys/")]u8
	expected := Buffer{data = name_bytes[:]}
	write(&expected, "projects/", project, "/locations/global/keys/", key)
	if expected.failed || name != string(name_bytes[:expected.used]) {return "", false}

	dst := Buffer{data = output[:min(len(output), spec.MAX_OUTPUT_BYTES)]}
	write(&dst, "{\"name\":\"", name, "\",\"apiTargets\":[")
	if raw, present := root["restrictions"]; present {
		restrictions, valid := raw.(json.Object)
		if !valid {return "", false}
		if targets, has_targets := restrictions["apiTargets"]; has_targets {
			items, valid_items := targets.(json.Array)
			if !valid_items || len(items) > spec.MAX_PERMISSIONS {return "", false}
			seen: [spec.MAX_PERMISSIONS]string
			for item, i in items {
				target, valid_target := item.(json.Object)
				if !valid_target {return "", false}
				service, _ := target["service"].(json.String)
				if !safe_identifier(service, secrets) {return "", false}
				for prior in seen[:i] {
					if prior == service {return "", false}
				}
				seen[i] = service
				if i > 0 {write(&dst, ",")}
				write(&dst, "{\"service\":\"", service, "\"}")
			}
		}
	}
	write(&dst, "]}\n")
	if dst.failed {return "", false}
	return string(output[:dst.used]), true
}
