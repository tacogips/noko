// Sends a recorder to the one address the user typed, as OTLP/HTTP JSON
// (docs/migration/noko-otlp-traces.md section 6.2). The connection is the
// shared connector transport; nothing here reads a variable or prints.
package telemetry_export

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:time"
import http "../../../vendor/odin-http-client/odin/http"
import transport "../../connectors/transport"
import telemetry ".."

FLUSH_TOTAL :: 5 * time.Second
REQUEST_TOTAL :: 10 * time.Second
RESPONSE_BYTES :: 64 * 1024
BATCH_BYTES :: 512 * 1024
BATCH_SPANS :: 512

#assert(BATCH_BYTES >= telemetry.MIN_BODY)

@(private)
TRACE_PATH :: "/v1/traces"

// The zero value is not Ok.
Open_Status :: enum u8 {
	Invalid,
	Ok,
	Plain_Remote,
}

Exporter :: struct {
	url:      [telemetry.MAX_ADDRESS + 32]u8,
	url_n:    int,
	endpoint: transport.Endpoint,
	total:    time.Duration, // FLUSH_TOTAL; tests may shorten it
	seam:     Seam,
}

// Replaces the clock and the POST in a test. nil procedures, as in production,
// use the monotonic clock and the transport.
@(private)
Seam :: struct {
	ctx:     rawptr, // lifetime: the test's, for the whole flush
	elapsed: proc(ctx: rawptr) -> time.Duration, // since flush began
	post:    proc(ctx: rawptr, request: transport.Request) -> (status: int, code: transport.Code),
}

@(private)
spent :: proc(e: ^Exporter, start: time.Tick) -> time.Duration {
	if e.seam.elapsed != nil {return e.seam.elapsed(e.seam.ctx)}
	return time.tick_since(start)
}

@(private)
post :: proc(e: ^Exporter, client: ^transport.Client, request: transport.Request) -> (status: int, code: transport.Code) {
	if e.seam.post != nil {return e.seam.post(e.seam.ctx, request)}
	response, failure := transport.perform(client, request)
	status = response.status
	transport.response_destroy(&response)
	return status, failure.code
}

Result :: struct {
	sent, lost: u64,
	code:       transport.Code,
	status:     int, // an HTTP status outside 2xx, else 0
}

// Applies the address rules. No IO and no allocation; e is zero unless Ok.
open :: proc(e: ^Exporter, address: string) -> Open_Status {
	e^ = {}
	if len(address) == 0 || len(address) > telemetry.MAX_ADDRESS {return .Invalid}
	scheme := "https://"
	if !has_prefix_fold(address, scheme) {
		scheme = "http://"
		if !has_prefix_fold(address, scheme) {return .Invalid}
	}
	rest := address[len(scheme):]
	if strings.index_byte(rest, '?') >= 0 || strings.index_byte(rest, '#') >= 0 {return .Invalid}
	end := strings.index_byte(rest, '/')
	if end < 0 {end = len(rest)}
	authority, path := rest[:end], rest[end:]
	if strings.index_byte(authority, '@') >= 0 {return .Invalid}
	// "localhost" is this machine by definition: no name lookup decides it.
	host, port := authority, ""
	if scheme == "http://" {
		colon := strings.index_byte(authority, ':')
		name := authority if colon < 0 else authority[:colon]
		if len(name) == len("localhost") && has_prefix_fold(name, "localhost") {
			host = "127.0.0.1"
			port = authority[len(name):]
		}
	}
	for len(path) > 0 && path[len(path) - 1] == '/' {path = path[:len(path) - 1]}

	url: [telemetry.MAX_ADDRESS + 32]u8
	n := 0
	for part in ([]string{scheme, host, port, path, TRACE_PATH}) {
		if len(part) > len(url) - n {return .Invalid}
		n += copy(url[n:], part)
	}
	endpoint, code := transport.endpoint_of(string(url[:n]))
	if code == .Host_Refused {return .Plain_Remote}
	if code != .None {return .Invalid}
	e.url = url
	e.url_n = n
	e.endpoint = endpoint
	e.total = FLUSH_TOTAL
	return .Ok
}

// ASCII only; prefix is lower case.
@(private)
has_prefix_fold :: proc "contextless" (text, prefix: string) -> bool {
	if len(text) < len(prefix) {return false}
	for i in 0 ..< len(prefix) {
		c := text[i]
		if c >= 'A' && c <= 'Z' {c += 32}
		if c != prefix[i] {return false}
	}
	return true
}

// Sends every stored span in batches within e.total, counted from the call, so
// setup and encoding use the same budget as the POSTs. A batch is never
// repeated: a lost answer does not say whether the collector stored it. The
// first failure stops; what was not sent is counted as lost. a must be thread
// safe.
flush :: proc(e: ^Exporter, r: ^telemetry.Recorder, service: string, a: mem.Allocator) -> (res: Result) {
	start := time.tick_now()
	if r == nil {return}
	res.lost = r.dropped
	total := telemetry.recorder_len(r)
	if total == 0 {return}
	buffer, err := make([]u8, BATCH_BYTES, a)
	if err != nil {
		add_lost(&res, total)
		res.code = .Memory
		return
	}
	defer delete(buffer, a)
	client: transport.Client
	if code := transport.client_open(&client, {endpoint = &e.endpoint}, a); code != .None {
		add_lost(&res, total)
		res.code = code
		return
	}
	defer transport.client_close(&client)

	url := string(e.url[:e.url_n])
	headers := [1]http.Field{{"Content-Type", "application/json"}}
	first := 0
	for first < total {
		// Nothing is encoded for a budget that is already gone.
		if e.total - spent(e, start) <= 0 {
			res.code = .Timeout
			break
		}
		n, taken := telemetry.encode_batch(r, service, first, BATCH_SPANS, buffer)
		if taken == 0 {
			res.code = .Too_Large
			break
		}
		// Encoding took time: the POST gets only what is left now.
		left := e.total - spent(e, start)
		if left <= 0 {
			res.code = .Timeout
			break
		}
		status, code := post(e, &client, {
			method = .POST,
			url = url,
			headers = headers[:],
			body = buffer[:n],
			limits = {
				total = min(left, REQUEST_TOTAL),
				body = RESPONSE_BYTES,
				error_body = RESPONSE_BYTES,
				redirects = 0,
				attempts = 1,
			},
		})
		if code != .None {
			res.code = code
			break
		}
		if status < 200 || status >= 300 {
			res.status = status
			break
		}
		res.sent += u64(taken)
		first += taken
	}
	add_lost(&res, total - first)
	return
}

@(private)
add_lost :: proc "contextless" (res: ^Result, count: int) {
	add := u64(max(count, 0))
	res.lost = max(u64) if res.lost > max(u64) - add else res.lost + add
}

// The one line about lost spans, borrowing dst. Empty when nothing was lost.
render_loss :: proc(dst: []u8, res: Result) -> string {
	if res.lost == 0 {return ""}
	total := max(u64) if res.sent > max(u64) - res.lost else res.sent + res.lost
	status_text: [32]u8
	reason := "buffer full"
	if res.code != .None {
		reason = transport.code_text(res.code)
	} else if res.status != 0 {
		reason = fmt.bprintf(status_text[:], "HTTP %d", res.status)
	}
	return fmt.bprintf(dst, "noko: traces: %d of %d spans were not delivered: %s\n", res.lost, total, reason)
}
