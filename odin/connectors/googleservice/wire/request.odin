// Allocation-free wire construction. A request is data and does not confer
// permission to acquire credentials or send to its fixed origin.
package google_service_wire

import "core:strconv"
import "../spec"

MAX_PATH_BYTES :: 8192
MAX_QUERY_BYTES :: 1024
MAX_REQUEST_BYTES :: 8192

Request :: struct {
	host, path, query, body: string,
	method: spec.Method,
}

// The returned request borrows this storage until the next build into it.
Storage :: struct {
	path: [MAX_PATH_BYTES]u8,
	body: [MAX_REQUEST_BYTES]u8,
}

Buffer :: struct {
	data: []u8,
	used: int,
	failed: bool,
}

write :: proc(b: ^Buffer, parts: ..string) {
	if b.failed {return}
	for part in parts {
		if len(part) > len(b.data) - b.used {
			b.failed = true
			return
		}
		b.used += copy(b.data[b.used:], part)
	}
}

// Quota components are validated by spec before construction. Each slash
// becomes part of the component rather than another path separator.
quota_segment :: proc(b: ^Buffer, value: string) {
	start := 0
	for index in 0..<len(value) {
		if value[index] != '/' {continue}
		write(b, value[start:index], "%2F")
		start = index + 1
	}
	write(b, value[start:])
}

quota_path :: proc(b: ^Buffer, args: ^spec.Operands) {
	write(b, "/v1beta1/projects/", args.project, "/services/", args.service, "/consumerQuotaMetrics")
	if .Metric not_in args.fields {return}
	write(b, "/")
	quota_segment(b, args.metric)
	write(b, "/limits/")
	quota_segment(b, args.limit)
	write(b, "/consumerOverrides")
	if .Override in args.fields {write(b, "/", args.override)}
}

keys_path :: proc(b: ^Buffer, args: ^spec.Operands) {
	write(b, "/v2/projects/", args.project, "/locations/global/keys")
	if .Key in args.fields {write(b, "/", args.key)}
}

quota_body :: proc(b: ^Buffer, value: i64) {
	digits: [32]u8
	text, ok := strconv.write_int(digits[:], value, 10)
	if !ok {b.failed = true; return}
	write(b, "{\"overrideValue\":\"", text, "\"}")
}

finish :: proc(id: spec.ID, path, body: ^Buffer, query: string = "") -> (Request, bool) {
	row := spec.get(id)
	if row.id == .Invalid || path.failed || body.failed || path.used == 0 || len(query) > MAX_QUERY_BYTES {
		return {}, false
	}
	return {
		host = spec.host(row.origin),
		method = row.method,
		path = string(path.data[:path.used]),
		query = query,
		body = string(body.data[:body.used]),
	}, true
}
