package documentocr_codec

import "core:mem"
import "core:strings"
import "core:time"
import "../spec"
import "../../secret"
import "../../transport"

Connection :: struct {
	client: ^transport.Client,
	host: string,
	token: secret.Secret,
	deadline: time.Tick,
	cancel: ^transport.Cancel,
	admission: transport.Live_Admission,
}

live :: proc(c: ^Connection) -> bool {
	return c != nil && c.client != nil && c.token != nil && !transport.cancelled(c.cancel) &&
	       time.tick_diff(time.tick_now(), c.deadline) > 0 &&
	       c.admission.allowed != nil && c.admission.allowed(c.admission.ctx)
}

// The operation packages construct the path from typed operands. The caller
// owns the response, even on rejection. This function makes one attempt.
send :: proc(c: ^Connection, path, body: string, post: bool, cap: u64, allocator: mem.Allocator) -> (transport.Response, transport.Failure) {
	if cap == 0 || !live(c) {return {}, {code = .Cancelled}}
	url, err := strings.concatenate({"https://", c.host, path}, allocator)
	if err != nil {return {}, {code = .Invalid_Request}}
	return transport.perform(c.client, {
		method = .POST if post else .GET,
		url = url,
		body = transmute([]u8)body,
		headers = {{"Content-Type", "application/json"}} if post else nil,
		credential = transport.Credential{c.host, "Authorization", "Bearer ", c.token},
		limits = {body = cap, total = min(120*time.Second, time.tick_diff(time.tick_now(), c.deadline)), attempts = 1},
		cancel = c.cancel,
		admission = c.admission,
	})
}

host_matches :: proc(c: ^Connection, location: string) -> bool {
	buf: [96]u8
	host, ok := spec.host_for(location, buf[:])
	return ok && c != nil && c.host == host
}

path :: proc(s: spec.Selection, allocator: mem.Allocator) -> (string, bool) {
	if spec.version_text(s.version) == "" || !spec.segment(s.project) || !spec.location_valid(s.location) {return "", false}
	b := open(4096, allocator)
	write(&b, "/", spec.version_text(s.version), "/projects/", s.project, "/locations/", s.location)
	#partial switch s.id {
	case .Processors_List: write(&b, "/processors")
	case .Operation_Get:
		if !spec.segment(s.operation_id) {return "", false}
		write(&b, "/operations/", s.operation_id)
	case .Invalid: return "", false
	case:
		if !spec.segment(s.processor) {return "", false}
		write(&b, "/processors/", s.processor)
		if s.id == .Version_Process || s.id == .Version_Batch {
			if !spec.segment(s.processor_version) {return "", false}
			write(&b, "/processorVersions/", s.processor_version)
		}
		switch s.id {
		case .Documents_List, .Documents_Delete:
			if s.version != .V1beta3 {return "", false}
			write(&b, "/dataset:listDocuments" if s.id == .Documents_List else "/dataset:batchDeleteDocuments")
		case .Process, .Version_Process: write(&b, ":process")
		case .Batch, .Version_Batch: write(&b, ":batchProcess")
		case .Invalid, .Processors_List, .Operation_Get: return "", false
		}
	}
	return value(&b)
}

// Bounded output never contains the access token in either literal or
// percent-escaped spelling. Run this on normalized output after decoding.
clean :: proc(c: ^Connection, data: string, allocator: mem.Allocator) -> bool {
	token := secret.expose(c.token)
	if token == "" || strings.contains(data, token) {return false}
	b := open(3 * len(token), allocator)
	encoded(&b, token)
	s, ok := value(&b)
	return ok && !strings.contains(data, s)
}
