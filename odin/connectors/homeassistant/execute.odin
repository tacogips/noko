package homeassistant

import "core:mem"
import "core:strings"
import "core:time"
import fp "../../flowplan"
import http "../../../vendor/odin-http-client/odin/http"
import secret "../secret"
import transport "../transport"

Result :: enum u8 {Refused, Ok, Failed, Stopped, Lost}

Authority :: struct {
	admission: transport.Live_Admission,
	cancel: ^transport.Cancel,
	start, deadline: time.Tick,
}

Credential_Source :: struct {
	ctx: rawptr,
	lookup: proc(ctx: rawptr, allocator: mem.Allocator) -> secret.Secret,
}

@(private)
Live :: struct {
	admission: transport.Live_Admission,
	cancel: ^transport.Cancel,
	deadline: time.Tick,
	revoked: bool,
}

// Invoked only on the worker by the synchronous transport.
@(private)
still_live :: proc(ctx: rawptr) -> bool {
	live := (^Live)(ctx)
	if live.revoked {return false}
	live.revoked = transport.cancelled(live.cancel) ||
		time.tick_diff(time.tick_now(), live.deadline) <= 0 ||
		!live.admission.allowed(live.admission.ctx) ||
		transport.cancelled(live.cancel) || time.tick_diff(time.tick_now(), live.deadline) <= 0
	return !live.revoked
}

// The grant and transport configuration are borrowed for this one operation.
// The host's admission callback rechecks the full bound grant throughout it.
execute :: proc(
	view: fp.Home_View, grant: ^Grant, rights: Authority, credentials: Credential_Source,
	out: []u8, scratch: mem.Allocator, allocator: mem.Allocator,
	test: ^transport.Test_Setup = nil,
) -> (int, Result) {
	if grant == nil || rights.admission.allowed == nil || rights.cancel == nil ||
	   credentials.lookup == nil || len(out) == 0 {return 0, .Refused}
	prepared, valid := prepare(view, grant, scratch)
	if !valid {return 0, .Refused}
	deadline := time.tick_add(rights.start, time.Duration(min(grant.timeout_seconds, view.timeout_seconds))*time.Second)
	if time.tick_diff(deadline, rights.deadline) < 0 {deadline = rights.deadline}
	live := Live{rights.admission, rights.cancel, deadline, false}
	if !still_live(&live) {return 0, .Stopped}

	origin := strings.trim_suffix(grant.origin, "/")
	parts: [6]string
	parts[0] = origin
	write := view.operation == .Service
	switch view.operation {
	case .Invalid: return 0, .Refused
	case .State: parts[1], parts[2] = "/api/states/", view.entity_id
	case .States: parts[1] = "/api/states"
	case .Config: parts[1] = "/api/config"
	case .Service: parts[1], parts[2], parts[3], parts[4] = "/api/services/", view.domain, "/", view.service
	}
	url, url_err := strings.concatenate(parts[:], scratch)
	if url_err != nil {return 0, .Failed}
	headers := [2]http.Field{{"Accept", "application/json"}, {"Content-Type", "application/json"}}
	request := transport.Request{
		url = url, method = .GET, headers = headers[:1], cancel = rights.cancel,
		admission = {&live, still_live},
	}
	if write {
		body, err := make([]u8, 2*fp.HOME_JSON_LIMIT, scratch)
		if err != nil {return 0, .Failed}
		n, ok := encode_json(prepared.body, body, scratch)
		if !ok {return 0, .Failed}
		request.method, request.headers, request.body = .POST, headers[:], body[:n]
	}

	hosts := [1]string{grant.host}
	client: transport.Client
	if transport.client_open(&client, {hosts = hosts[:], test = test}, allocator) != .None {return 0, .Failed}
	defer transport.client_close(&client)
	if !still_live(&live) {return 0, .Stopped}
	token := credentials.lookup(credentials.ctx, allocator)
	defer secret.destroy(&token)
	if !still_live(&live) {return 0, .Stopped}
	text := secret.expose(token)
	if text == "" || !secret.visible(text) {return 0, .Refused}
	request.credential = transport.Credential{grant.host, "Authorization", "Bearer ", token}

	left := time.tick_diff(time.tick_now(), live.deadline)
	if left <= time.Millisecond {return 0, .Stopped}
	request.limits = {
		body = MAX_WIRE_BYTES, error_body = 65_536, connect = min(left, 10*time.Second),
		head = left, idle = left, total = left, attempts = 1,
	}
	response, failure := transport.perform(&client, request)
	defer transport.response_destroy(&response)
	possibly_sent := write && (failure.code == .None || failure.delivery != .Not_Sent)
	failed := .Lost if possibly_sent else Result.Failed
	stopped := .Lost if possibly_sent else Result.Stopped
	if !still_live(&live) {return 0, stopped}
	if failure.code != .None || response.status < 200 || response.status >= 300 {return 0, failed}
	if len(response.body) > MAX_WIRE_BYTES {return 0, failed}

	size := 4*1024*1024+4*len(response.body)
	memory, err := non_zero_make([]u8, size, allocator)
	if err != nil {return 0, failed}
	defer {
		mem.zero_explicit(raw_data(memory), len(memory))
		delete(memory, allocator)
	}
	arena: mem.Arena
	mem.arena_init(&arena, memory)
	a := mem.arena_allocator(&arena)
	answer, parsed := parse_json(string(response.body), a)
	if !parsed {return 0, failed}
	staged: [MAX_RESULT_BYTES]u8
	defer mem.zero_explicit(&staged, size_of(staged))
	n, ok := result_json(answer, view, &prepared, grant, text, staged[:min(len(out), len(staged))], a)
	if !still_live(&live) {return 0, stopped}
	if !ok {return 0, failed}
	copy(out, staged[:n])
	return n, .Ok
}
