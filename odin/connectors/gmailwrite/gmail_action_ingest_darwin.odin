#+build darwin
package connector_gmailwrite

import "core:fmt"
import "core:encoding/json"
import "core:mem"
import "core:strings"
import "core:time"
import gmail "../gmail"
import ga "../gmail/spec"
import "../secret"
import "../transport"

@(private)
saved_ingest_prepare :: proc(r: Saved_Request, input: []u8, plan: ^Saved_Plan, summary: ^strings.Builder, a: mem.Allocator) -> gmail.Status {
	if len(input) == 0 || len(input) > SAVED_MAX_RAW_INPUT {return .Invalid}
	// The general MIME decoder accepts both alphabets. The ingest input is
	// exclusively base64url, with optional canonical padding.
	for c in input {
		if c == '+' || c == '/' {return .Invalid}
	}
	size, fits := base64_size(string(input), false)
	if !fits || size <= 0 || size > MAX_MESSAGE {return .Invalid}
	raw, err := make([]u8, size, a)
	if err != nil {return .Storage}
	if !base64_fill(string(input), raw) || !saved_hash_is(raw, r.selection.values[.Raw_Hash]) {
		return .Invalid
	}
	if head, _, ok := split_head(string(raw)); !ok || head == "" {return .Invalid}
	large := size > MAX_JSON_MIME
	values := r.selection.values
	b, builder_error := strings.builder_make(a)
	if builder_error != nil {return .Storage}
	if !gmail.write_whole(&b, "{") {return .Storage}
	has_labels := values[.Label_Ids] != ""
	if has_labels {
		labels, ok := ga.label_ids(values[.Label_Ids], a)
		if !ok || !gmail.write_whole(&b, "\"labelIds\":[") {return .Invalid}
		for item, i in labels {
			if (i != 0 && !gmail.write_whole(&b, ",")) || !saved_json_string(&b, string(item.(json.String)), a) {
				return .Storage
			}
		}
		if !gmail.write_whole(&b, "]") {return .Storage}
	}
	if !large {
		if !gmail.write_whole(&b, "," if has_labels else "", "\"raw\":\"") {return .Storage}
		encoded := (size / 3) * 4 + (0 if size % 3 == 0 else size % 3 + 1)
		buf, error := make([]u8, encoded, a)
		if error != nil {return .Storage}
		writer := Writer{buf = buf}
		put_raw(&writer, raw)
		if writer.n != encoded || !gmail.write_whole(&b, string(buf), "\"") {return .Storage}
	}
	if values[.Thread_Id] != "" {
		if !gmail.write_whole(&b, "," if has_labels || !large else "", "\"threadId\":\"", values[.Thread_Id], "\"") {
			return .Storage
		}
	}
	if !gmail.write_whole(&b, "}") {return .Storage}
	body, body_err := slice_copy_bytes(strings.to_string(b), plan.allocator)
	if body_err != nil {return .Storage}
	plan.body = body
	if large {
		upload, upload_err := slice_copy_bytes(string(raw), plan.allocator)
		if upload_err != nil {return .Storage}
		plan.upload = upload
	}
	if !gmail.write_whole(summary, "{\"rawBytes\":", fmt.tprintf("%d", size), ",\"rawSha256\":\"", values[.Raw_Hash], "\"") {
		return .Storage
	}
	// Summarize only checked operands and the decoded byte count. The reviewed
	// payload and the upload bytes stay in the caller's private storage.
	for opt in ([6]ga.Option{.Label_Ids, .Thread_Id, .Internal_Date_Source, .Deleted, .Never_Mark_Spam, .Process_For_Calendar}) {
		value := values[opt]
		if value == "" {continue}
		if !gmail.write_whole(summary, ",\"", ga.NAMES[opt], "\":") {return .Storage}
		if opt == .Thread_Id || opt == .Internal_Date_Source {
			if !saved_json_string(summary, value, a) {return .Storage}
		} else if !gmail.write_whole(summary, value) {return .Storage}
	}
	return .Ok if gmail.write_whole(summary, "}") else .Storage
}

@(private)
SAVED_INGEST_PIECE :: 256 * 1024

@(private)
saved_ingest_session :: proc(env: ^gmail.Env, guard: ^Saved_Guard, address: secret.Secret, upload: []u8, out: ^strings.Builder) -> Result {
	offset, sent, stalls := 0, 0, 0
	probe, possible_effect := false, false
	for _ in 0 ..< 1 + (MAX_MESSAGE / SAVED_INGEST_PIECE) * 4 {
		start := offset
		end := min(offset + SAVED_INGEST_PIECE, len(upload))
		part := upload[start:end]
		range_buf: [100]u8
		range_value := fmt.bprintf(range_buf[:], "bytes %d-%d/%d", start, end - 1, len(upload))
		final := !probe && end == len(upload)
		if probe {
			part = nil
			range_value = fmt.bprintf(range_buf[:], "bytes */%d", len(upload))
		}
		headers := [2]transport.Field{{"Content-Type", "message/rfc822"}, {"Content-Range", range_value}}
		response, status, failure := saved_exchange(env, guard, {}, .PUT, secret.expose(address), headers[:], part, 120*time.Second)
		defer transport.response_destroy(&response)
		verdict := outcome_of(failure.code, status, failure.delivery)
		if (failure.delivery != .Not_Sent || failure.code == .None) && !probe {
			sent = max(sent, end)
		}
		incomplete_answer := status == 308 && (response.status != 308 || failure.code != .None)
		if final && (verdict == .Unknown || incomplete_answer) {possible_effect = true}
		if verdict == .Accepted {
			if !(final || probe && possible_effect) {return {st = .Bad_Response, unknown = true}}
			return saved_ingest_answer(env, &response, failure, out)
		}
		if response.status == 308 && failure.code == .None {
			held := 0
			if value, count := transport.header_counted(&response, "range"); count != 0 {
				parsed, ok := range_held(value)
				if !ok || count != 1 {return {st = .Bad_Response, unknown = possible_effect || final}}
				held = parsed
			}
			if held < offset || held > sent || held >= len(upload) {
				return {st = .Bad_Response, unknown = possible_effect || final}
			}
			// A complete 308 identifies an incomplete session, including after
			// probing a lost final piece.
			possible_effect = false
			stalls = stalls + 1 if held == offset else 0
			if stalls >= MAX_UPLOAD_STALLS {return {st = .Transport}}
			probe, offset = false, held
			continue
		}
		if (verdict == .Unknown || incomplete_answer) && !probe && saved_guard_live(env, guard) {
			probe = true
			continue
		}
		return {st = refusal_status(env, failure.code, status), unknown = possible_effect}
	}
	return {st = .Limit, unknown = possible_effect}
}

@(private)
saved_ingest_answer :: proc(env: ^gmail.Env, answer: ^transport.Response, failure: transport.Failure, out: ^strings.Builder) -> Result {
	unread := Result{st = .Bad_Response, trouble = {.Accepted_Unread, ""}}
	if failure.code != .None || gmail.refuse_echo(env, answer.body) != .Ok {return unread}
	data: gmail.Output
	if !gmail.output_init(&data, gmail.answer_allocator(env)) {return unread}
	defer gmail.output_destroy(&data)
	defer if len(data.text.buf) != 0 {mem.zero_explicit(raw_data(data.text.buf), len(data.text.buf))}
	if !gmail.write_whole(&data.text, "{\"ok\":true,\"data\":") ||
	   project_change(answer.body, false, &data.text) != .Ok || !gmail.write_whole(&data.text, "}") ||
	   !gmail.output_commit(&data, out) {return unread}
	return {st = .Ok}
}
