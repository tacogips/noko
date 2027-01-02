package webhooky

import "core:mem"
import "core:strings"
import evs "../../eventsserve"

BASE_URL :: "WEBHOOKY_BASE_URL"
API_KEY :: "WEBHOOKY_API_KEY"
API_SECRET :: "WEBHOOKY_API_SECRET"
ENV_NAMES :: [3]string{BASE_URL, API_KEY, API_SECRET}

uuid_valid :: proc(uuid: string) -> bool {
	if len(uuid) < 1 || len(uuid) > 64 do return false
	for i in 0..<len(uuid) {
		c := uuid[i]
		if !(c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || c == '-') {
			return false
		}
	}
	return true
}

names_valid :: proc(names: []string) -> bool {
	if len(names) != len(ENV_NAMES) do return false
	for wanted in ENV_NAMES {
		found := false
		for name in names do found |= name == wanted
		if !found do return false
	}
	return true
}

Credentials :: struct {
	key, secret: string,
}

credentials :: proc(endpoint: string, values: []evs.Remote_Value) -> (Credentials, bool) {
	if len(values) != len(ENV_NAMES) do return {}, false
	out: Credentials
	base := ""
	for v in values {
		switch v.name {
		case BASE_URL: base = v.value
		case API_KEY: out.key = v.value
		case API_SECRET: out.secret = v.value
		case: return {}, false
		}
	}
	if base != endpoint || !credential_valid(out.key) || !credential_valid(out.secret) do return {}, false
	return out, true
}

@(private = "file")
credential_valid :: proc(value: string) -> bool {
	if value == "" || len(value) > 4092 do return false
	for i in 0..<len(value) {
		if value[i] <= ' ' || value[i] >= 0x7f || value[i] == ':' do return false
	}
	return true
}

Record_Result :: enum u8 { Invalid, Ready, Record, Reflected }

Record :: struct {
	doc: evs.Doc,
	t: i64,
	fetched: bool,
	payload: int,
}

record_destroy :: proc(r: ^Record) {
	evs.destroy(&r.doc)
	r^ = {}
}

@(private)
reflected :: proc(text: string, secrets: []string) -> bool {
	for value in secrets {
		if value != "" && strings.contains(text, value) do return true
	}
	return false
}

@(private)
reflected_doc :: proc(doc: ^evs.Doc, secrets: []string) -> bool {
	for n in doc.nodes {
		if reflected(n.key, secrets) || reflected(n.text, secrets) do return true
	}
	return false
}

// Allocator must wipe on release. The exact decoded signed frame is kept in
// the string node until verification. Numeric nodes retain their lexemes.
record_read :: proc(bytes: []u8, secrets: []string, a: mem.Allocator) -> (out: Record, result: Record_Result) {
	if len(bytes) > evs.MAX_SOURCE_RECORD do return {}, .Invalid
	if reflected(string(bytes), secrets) do return {}, .Reflected
	if strings.trim_space(string(bytes)) == "ready" do return {}, .Ready
	doc, ok := evs.parse(bytes, a, evs.MAX_DEPTH)
	if !ok do return {}, .Invalid
	published := false
	defer if !published {evs.destroy(&doc)}
	if reflected_doc(&doc, secrets) do return {}, .Reflected
	root := doc.nodes[0]
	if root.kind == .String && root.text == "ready" ||
	   root.kind == .Object && root.count == 1 && evs.source_text(&doc, 0, "type") == "ready" {
		return {}, .Ready
	}
	if root.kind != .Object || root.count != 3 do return {}, .Invalid
	stamp, stamp_ok := evs.member_of_kind(&doc, 0, "t", .Number)
	if !stamp_ok do return
	seconds, time_ok := evs.parse_integer(doc.nodes[stamp].text)
	if !time_ok do return
	fetched, fetched_ok := evs.member(&doc, 0, "fetched")
	payload, payload_ok := evs.member(&doc, 0, "payload")
	if !fetched_ok || !payload_ok do return
	fetched_kind := doc.nodes[fetched].kind
	if fetched_kind != .True && fetched_kind != .False do return {}, .Invalid
	published = true
	return {doc, seconds, fetched_kind == .True, payload}, .Record
}

// Render with the existing strict canonical writer. The result is the
// historical event identity (payload first), separate from hook intake's
// signed delivery hash. Outputs are copied into the request allocator.
envelope :: proc(doc: ^evs.Doc, payload: int, source: string, t: i64, secrets: []string,
                 scratch, a: mem.Allocator) -> (string, string, bool) {
	value := evs.writer(scratch, evs.MAX_ENVELOPE_BYTES)
	defer delete(value.bytes)
	evs.render(doc, payload, &value)
	size := len(value.bytes)
	evs.put(&value, ".")
	evs.put_integer(&value, t)
	if value.failed || reflected(string(value.bytes[:size]), secrets) do return "", "", false
	hash := evs.digest_text(evs.digest_bytes(value.bytes[:]))
	id, err := strings.concatenate({source, ":", string(hash[:])}, scratch)
	if err != nil do return "", "", false
	defer delete(id, scratch)
	w := evs.writer(scratch, evs.MAX_ENVELOPE_BYTES)
	defer delete(w.bytes)
	evs.put(&w, `{"event_id":`)
	evs.put_quoted(&w, id)
	evs.put(&w, `,"occurred_at":`)
	evs.put_integer(&w, t)
	evs.put(&w, `,"payload":`)
	evs.put(&w, string(value.bytes[:size]))
	evs.put(&w, `,"source_id":`)
	evs.put_quoted(&w, source)
	evs.put(&w, "}")
	if w.failed || reflected(string(w.bytes[:]), secrets) do return "", "", false
	token, token_err := strings.clone(id, a)
	if token_err != nil do return "", "", false
	wire, wire_err := strings.clone(string(w.bytes[:]), a)
	if wire_err != nil {
		delete(token, a)
		return "", "", false
	}
	return wire, token, true
}
