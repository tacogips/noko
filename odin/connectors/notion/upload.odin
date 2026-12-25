// One local file as a Notion file upload: create it, then send the bytes as a
// multipart body. The file is held once, in a buffer with room around it for the
// head and end of that body.
package connector_notion

import "core:crypto"
import "core:encoding/json"
import "core:mem"
import "core:strconv"
import "core:strings"
import transport "../transport"

MAX_DIRS :: 8

// An allowed folder: its descriptor and the kernel's spelling of its path.
Dir :: struct {
	fd:   i32,
	n:    int,
	path: [1024]u8,
}

// The zero value is closed.
Files :: struct {
	n:    int,
	dirs: [MAX_DIRS]Dir,
}

Upload_Options :: struct {
	path, filename, content, kind: string, // "" when absent
}

@(private)
MULTIPART_BEFORE :: 1024
@(private)
MULTIPART_AFTER :: 64

@(private)
Uploaded :: struct {
	id:       Id,
	filename: string, // borrowed from the options
	content:  string, // borrowed from the options or static
	size:     int,
	answer:   Sink, // owned: Notion's answer, compact and without any sent token; empty unless asked for
}

@(private)
uploaded_destroy :: proc(u: ^Uploaded) {
	sink_destroy(&u.answer)
	u^ = {}
}

// Writes the head of the multipart body right before the file at
// data[before:len(data) - after] and its end right after it. The result is a
// slice of data.
@(private)
multipart_body :: proc(data: []u8, before, after: int, boundary, filename, content: string) -> (body: []u8, ok: bool) {
	if before < 0 || after < 0 || before > len(data) || after > len(data) - before {return nil, false}
	head_buffer: [MULTIPART_BEFORE]u8
	head := Sink{b = strings.builder_from_bytes(head_buffer[:])}
	put(&head, "--", boundary, "\r\nContent-Disposition: form-data; name=\"file\"; filename=\"", filename, "\"\r\nContent-Type: ", content, "\r\n\r\n")
	end_buffer: [MULTIPART_AFTER]u8
	end := Sink{b = strings.builder_from_bytes(end_buffer[:])}
	put(&end, "\r\n--", boundary, "--\r\n")
	head_text, end_text := sink_text(&head), sink_text(&end)
	if head.failed || end.failed || len(head_text) > before || len(end_text) > after {return nil, false}
	copy(data[before - len(head_text):before], head_text)
	copy(data[len(data) - after:], end_text)
	return data[before - len(head_text):len(data) - after + len(end_text)], true
}

// "noko" and 32 random hex digits.
@(private)
new_boundary :: proc(out: ^[36]u8) {
	random: [16]u8
	crypto.rand_bytes(random[:])
	copy(out[:4], "noko")
	for b, i in random {
		out[4 + 2 * i], out[5 + 2 * i] = HEX_LOWER[b >> 4], HEX_LOWER[b & 15]
	}
}

// Notion's upload object: its id and status. Anything else is not understood.
@(private)
upload_answer :: proc(body: []u8, status: string, id: ^Id) -> Status {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	object, st := parse_answer(body, mem.dynamic_arena_allocator(&arena))
	if st != .Ok {return st}
	found, _ := object["id"].(json.String)
	state, _ := object["status"].(json.String)
	if state != status {return .Bad_Response}
	if id.n > 0 {
		return uuid_same(found, id_text(id)) ? .Ok : .Bad_Response
	}
	return id_set(id, found) ? .Ok : .Bad_Response
}

// The answer of the send request: its id and status are checked, and only when
// keep says so is it rendered into answer, which stays empty on failure.
@(private)
uploaded_answer :: proc(s: ^Session, body: []u8, id: ^Id, keep: bool, answer: ^Sink) -> Status {
	if got := upload_answer(body, "uploaded", id); got != .Ok {return got}
	if !keep {return .Ok}
	got := clean_answer(s, body, answer)
	if got != .Ok {sink_destroy(answer)}
	return got
}

// body compact and with every sent token replaced. Compacting turns an escaped
// spelling of a token into the token itself, so the replacement comes after it.
// The compact copy still holds the tokens: it is reserved once, so that growth
// leaves no copy behind, and wiped before it is released.
@(private)
clean_answer :: proc(s: ^Session, body: []u8, answer: ^Sink) -> Status {
	// Only these bytes can be written longer than they are, by at most 5 each.
	widened := 0
	for c in body {
		if c >= 0x7f {widened += 1}
	}
	scratch: Sink
	scratch.b.buf.allocator = answer.b.buf.allocator
	defer {
		mem.zero_explicit(raw_data(scratch.b.buf), cap(scratch.b.buf))
		sink_destroy(&scratch)
	}
	if reserve(&scratch.b.buf, len(body) + 5 * widened) != nil {return .Memory}
	// Its own reservation is made while scratch is still empty.
	if a := append_answer(&scratch, body); a.status != .Ok {return a.status}
	list: [MAX_TOKENS]string
	return redacted(answer, sink_text(&scratch), held_tokens(s, &list)) ? .Ok : .Memory
}

// A 2xx answer that cannot be used: the upload may be there.
@(private)
unusable :: proc(st: Status) -> Fault {
	f := fault_of(st)
	f.outcome = .Unknown
	return f
}

// Uploads the file of o.path, which must lie below a folder of files. up is
// filled on success only; release it with uploaded_destroy. keep_answer asks for
// Notion's answer in up.answer, for the output of uploadLocalFile.
@(private)
upload_file :: proc(s: ^Session, files: ^Files, o: Upload_Options, keep_answer: bool, up: ^Uploaded) -> Fault {
	filename := o.filename == "" ? last_part(o.path) : o.filename
	if !safe_filename(filename) || (o.content != "" && !content_type_ok(o.content)) {return fault_of(.File_Refused)}
	data, st := files_read(files, o.path, MULTIPART_BEFORE, MULTIPART_AFTER)
	if st != .Ok {return fault_of(st)}
	// lifetime: the request body below is a slice of data; it lives until each response is destroyed.
	defer delete(data)
	file := data[MULTIPART_BEFORE:len(data) - MULTIPART_AFTER]
	shown := image_type(file)
	content := o.content
	if content == "" {content = shown == "" ? "application/octet-stream" : shown}
	kind := o.kind
	if kind == "" {kind = strings.has_prefix(content, "image/") ? "image" : "file"}
	if kind == "image" && shown != content {return fault_of(.File_Refused)}

	id: Id
	{
		create: Sink
		defer sink_destroy(&create)
		put(&create, `{"content_type":`)
		quote(&create, content)
		put(&create, `,"filename":`)
		quote(&create, filename)
		put(&create, `,"mode":"single_part"}`)
		if create.failed {return fault_of(.Memory)}
		text := sink_text(&create)
		resp, f := call(s, {http = .Post, path = "file_uploads", body = mem.byte_slice(raw_data(text), len(text))})
		defer transport.response_destroy(&resp)
		if f.status != .Ok {return f}
		if got := upload_answer(resp.body, "pending", &id); got != .Ok {return unusable(got)}
	}

	boundary: [36]u8
	new_boundary(&boundary)
	body, built := multipart_body(data, MULTIPART_BEFORE, MULTIPART_AFTER, string(boundary[:]), filename, content)
	if !built {return fault_of(.File_Refused)}
	content_header: Sink
	defer sink_destroy(&content_header)
	put(&content_header, "multipart/form-data; boundary=", string(boundary[:]))
	path: Sink
	defer sink_destroy(&path)
	put(&path, "file_uploads/", id_text(&id), "/send")
	if content_header.failed || path.failed {return fault_of(.Memory)}
	resp, f := call(s, {http = .Post, path = sink_text(&path), body = body, content = sink_text(&content_header)})
	defer transport.response_destroy(&resp)
	if f.status != .Ok {return f}
	answer: Sink
	if got := uploaded_answer(s, resp.body, &id, keep_answer, &answer); got != .Ok {return unusable(got)}
	up^ = {id = id, filename = filename, content = content, size = len(file), answer = answer}
	return fault_of(.Ok)
}

// The output of uploadLocalFile.
@(private)
put_uploaded :: proc(s: ^Session, out: ^Sink, up: ^Uploaded) {
	number: [24]u8
	put(out, `{"contentType":`)
	quote(out, up.content)
	put(out, `,"fileUploadId":`)
	quote_clean(s, out, id_text(&up.id))
	put(out, `,"filename":`)
	quote(out, up.filename)
	put(out, `,"sizeBytes":`, strconv.write_int(number[:], i64(up.size), 10))
	put(out, `,"upload":`)
	put(out, sink_text(&up.answer), "}")
}
