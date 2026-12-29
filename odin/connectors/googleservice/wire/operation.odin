package google_service_wire

import "core:encoding/json"
import "core:strings"
import "../spec"

Operation_Status :: enum u8 {Invalid, Pending, Failed, Succeeded}
MAX_OPERATION_NAME_BYTES :: 2 * spec.MAX_ID_BYTES + len("projects//operations/")
MAX_RESOURCE_NAME_BYTES :: MAX_PATH_BYTES

Operation_Reply :: struct {
	status: Operation_Status,
	name: [MAX_OPERATION_NAME_BYTES]u8,
	name_len: int,
	resource: [MAX_RESOURCE_NAME_BYTES]u8,
	resource_len: int,
}

operation_status :: proc(body, expected_name: string) -> Operation_Status {
	if expected_name == "" {return .Invalid}
	return operation_reply(body, expected_name, "").status
}

// Parse only identity and control fields. The caller binds the name to the
// permitted poll path and independently verifies the requested resource.
operation_reply :: proc(body, expected_name, token: string) -> Operation_Reply {
	doc: Document
	root, ok := object_open(&doc, body, spec.MAX_BODY_BYTES)
	defer object_close(&doc)
	if !ok {return {}}
	name, named := root["name"].(json.String)
	if !named || !safe_operation_name(name) || (expected_name != "" && name != expected_name) ||
	   (token != "" && strings.contains(name, token)) {return {}}
	reply := Operation_Reply{status = .Pending}
	reply.name_len = copy(reply.name[:], name)
	done, has_done := root["done"]
	_, has_error := root["error"]
	_, has_response := root["response"]
	terminal := false
	if has_done {
		done_bool, bool_ok := done.(json.Boolean)
		if !bool_ok {return {}}
		terminal = bool(done_bool)
	}
	if !terminal {return reply if !has_error && !has_response else {}}
	if has_error == has_response {return {}}
	if has_error {
		_, error_ok := root["error"].(json.Object)
		if !error_ok {return {}}
		reply.status = .Failed
		return reply
	}
	response, response_ok := root["response"].(json.Object)
	if !response_ok {return {}}
	if raw_resource, present := response["name"]; present {
		resource, typed := raw_resource.(json.String)
		if !typed || len(resource) > len(reply.resource) || !safe_resource(resource) ||
		   (token != "" && strings.contains(resource, token)) {return {}}
		reply.resource_len = copy(reply.resource[:], resource)
	}
	reply.status = .Succeeded
	return reply
}

@(private)
safe_operation_name :: proc(name: string) -> bool {
	return name != "" && len(name) <= MAX_OPERATION_NAME_BYTES && safe_components(name)
}

@(private)
safe_components :: proc(name: string) -> bool {
	start := 0
	for at in 0..<len(name) {
		if name[at] != '/' {continue}
		if !spec.identifier(name[start:at]) {return false}
		start = at + 1
	}
	return spec.identifier(name[start:])
}

@(private)
safe_resource :: proc(name: string) -> bool {
	if !strings.contains(name, "%") {return safe_components(name)}
	// Service Usage encodes slashes inside both the metric and limit.
	// This is a resource identifier only. It can never choose a poll URL.
	if !strings.has_prefix(name, "projects/") || !strings.contains(name, "/consumerQuotaMetrics/") {return false}
	for i := 0; i < len(name); i += 1 {
		c := name[i]
		if c == '%' {
			if !strings.has_prefix(name[i:], "%2F") {return false}
			i += 2
		} else if c != '/' && !spec.identifier(name[i:i+1]) && c != '.' {return false}
	}
	return true
}
