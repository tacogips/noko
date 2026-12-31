package speechstep

import "core:mem"
import "core:time"
import "core:strings"
import http "../../vendor/odin-http-client/odin/http"
import secret "../connectors/secret"
import transport "../connectors/transport"

PROVIDER_HOST :: "api.openai.com"
PROVIDER_ORIGIN :: "https://api.openai.com"

Profile :: struct {
	direction: Direction,
	model, voice: string,
	max_input, max_output: u32,
	timeout: time.Duration,
}

Authority :: struct {
	ctx: rawptr,
	live: proc(rawptr) -> bool,
	cancel: ^transport.Cancel,
	deadline: time.Tick,
}

Result :: enum u8 {Refused, Ok, Failed, Stopped}

// Exchange is synchronous. Tests can inject the transport boundary while
// exercising the same request builder, response caps and validators.
Exchange :: proc(ctx: rawptr, client: ^transport.Client, request: transport.Request) -> (transport.Response, transport.Failure)

native_exchange :: proc(_: rawptr, client: ^transport.Client, request: transport.Request) -> (transport.Response, transport.Failure) {
	return transport.perform(client, request)
}

valid_profile :: proc(p: Profile) -> bool {
	if p.timeout <= 0 || p.timeout > time.Hour || !valid_option(p.model) ||
	   p.max_input == 0 || p.max_output == 0 {return false}
	#partial switch p.direction {
	case .Transcribe: return p.voice == "" && p.max_input <= MAX_AUDIO_INPUT && p.max_output <= MAX_TRANSCRIPT_RESPONSE
	case .Synthesize: return valid_option(p.voice) && p.max_input <= MAX_TEXT && p.max_output <= MAX_AUDIO_RESPONSE
	}
	return false
}

@(private)
remaining :: proc(rights: Authority) -> time.Duration {
	if rights.live == nil || rights.cancel == nil || transport.cancelled(rights.cancel) ||
	   !rights.live(rights.ctx) {return 0}
	return max(time.Duration(0), time.tick_diff(time.tick_now(), rights.deadline))
}

// A response body is borrowed from the client allocator until response_destroy.
@(private)
accepted_response :: proc(r: ^transport.Response, p: Profile) -> bool {
	if r.status != 200 || len(r.body) == 0 || len(r.body) > int(p.max_output) {return false}
	content_type, n := transport.header_counted(r, "content-type")
	if n != 1 {return false}
	mime := content_type
	if semicolon := strings.index_byte(mime, ';'); semicolon >= 0 {mime = mime[:semicolon]}
	mime = strings.trim_space(mime)
	if p.direction == .Transcribe {return mime == "application/json"}
	return (mime == "audio/wav" || mime == "audio/x-wav") && valid_wave(r.body)
}

// The result is either encoded transcript JSON in dst or verified WAV in an
// owned slice. The caller releases the latter with a and destroys its secret.
dispatch :: proc(p: Profile, format: Audio_Format, audio: []u8, text: string,
                 token: secret.Secret, rights: Authority, dst: []u8, a: mem.Allocator,
                 exchange: Exchange = native_exchange, exchange_ctx: rawptr = nil) -> (int, []u8, Result) {
	if !valid_profile(p) || token == nil || !secret.visible(secret.expose(token)) || exchange == nil {
		return 0, nil, .Refused
	}
	if remaining(rights) <= 0 {return 0, nil, .Stopped}
	anchor := time.tick_now()
	rights := rights
	body: Body
	path: string
	built := false
	if p.direction == .Transcribe && text == "" && len(audio) <= int(p.max_input) {
		body, built = transcribe_body(p.model, format, audio, a)
		path = TRANSCRIBE_PATH
	}
	if p.direction == .Synthesize && len(audio) == 0 && len(text) <= int(p.max_input) {
		body, built = synthesize_body(p.model, p.voice, text, a)
		path = SYNTHESIZE_PATH
	}
	if !built {return 0, nil, .Refused}
	defer release(&body)
	if elapsed_budget := time.tick_add(anchor, p.timeout); time.tick_diff(elapsed_budget, rights.deadline) > 0 {
		rights.deadline = elapsed_budget
	}
	left := remaining(rights)
	if left <= 0 {return 0, nil, .Stopped}
	client: transport.Client
	hosts := [1]string{PROVIDER_HOST}
	if transport.client_open(&client, {hosts = hosts[:]}, a) != .None {return 0, nil, .Failed}
	defer transport.client_close(&client)
	headers := [1]http.Field{{"Content-Type", content_type(&body)}}
	request := transport.Request{
		method = .POST, url = (PROVIDER_ORIGIN + TRANSCRIBE_PATH) if path == TRANSCRIBE_PATH else (PROVIDER_ORIGIN + SYNTHESIZE_PATH),
		headers = headers[:], body = body.bytes,
		credential = transport.Credential{host = PROVIDER_HOST, header = "Authorization", prefix = "Bearer ", value = token},
		limits = {body = u64(p.max_output), error_body = 65536, total = left, redirects = 0, attempts = 1},
		cancel = rights.cancel, admission = {ctx = rights.ctx, allowed = rights.live}, whole = true,
	}
	response, failure := exchange(exchange_ctx, &client, request)
	defer transport.response_destroy(&response)
	if remaining(rights) <= 0 {return 0, nil, .Stopped}
	if failure.code != .None || !accepted_response(&response, p) ||
	   strings.contains(string(response.body), secret.expose(token)) {return 0, nil, .Failed}
	if p.direction == .Synthesize {
		wave, err := make([]u8, len(response.body), a)
		if err != nil {return 0, nil, .Failed}
		copy(wave, response.body)
		if remaining(rights) > 0 {return 0, wave, .Ok}
		mem.zero_slice(wave)
		delete(wave, a)
		return 0, nil, .Stopped
	}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, a, a, 65536)
	defer mem.dynamic_arena_destroy(&arena)
	n, valid := transcript_result(response.body, dst, mem.dynamic_arena_allocator(&arena))
	if !valid || strings.contains(string(dst[:n]), secret.expose(token)) {return 0, nil, .Failed}
	if remaining(rights) <= 0 {return 0, nil, .Stopped}
	return n, nil, .Ok
}
