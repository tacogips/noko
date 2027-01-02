// The four operations as pure decisions over one scoped document.
package pluginregistry

import "base:runtime"

// Admission of one registration. The version only needs to live until the
// next call.
Admit :: #type proc(user: rawptr, record: ^Record) -> (version: string, status: Status)

// Untiered records are hidden. Trust migration is not owned here.
@(private)
visible :: proc(r: ^Record) -> bool {
	return r.tiered || MUTANT == "leak_hidden"
}

find_visible :: proc(doc: ^Document, id: string) -> ^Record {
	for &r in doc.records {
		if r.id == id && visible(&r) {return &r}
	}
	return nil
}

// Appends the whole projection. The caller discards out on any failure.
// hidden reports that some registration was withheld, without naming it.
list :: proc(
	doc: ^Document,
	format: Format,
	journal: bool,
	admit: Admit,
	user: rawptr,
	out: ^[dynamic]u8,
) -> (
	hidden: bool,
	status: Status,
) {
	if journal {return false, .Journal}
	if format == .Json && !put(out, "[") {return false, .Memory}
	rows := 0
	for &r in doc.records {
		if !visible(&r) {
			hidden = true
			continue
		}
		state := r.enabled ? "enabled" : "disabled"
		if format == .Text {
			if !put(out, r.id) || !put(out, "\t") || !put(out, state) || !put(out, "\n") {return hidden, .Memory}
			continue
		}
		version := admit(user, &r) or_return
		source := r.source == .Installed ? "installed" : "linked"
		// IDs and SemVer text contain no byte that JSON would escape.
		parts := [?]string {
			rows > 0 ? "," : "",
			`{"name":"`, r.id,
			`","source":"`, source,
			`","state":"`, state,
			`","version":"`, version,
			`"}`,
		}
		for part in parts {
			if !put(out, part) {return hidden, .Memory}
		}
		rows += 1
	}
	if format == .Json && !put(out, "]\n") {return hidden, .Memory}
	return hidden, .Ok
}

// Changes only the enabled bit and updated_at of one visible record. changed
// is the write intent. Enabling always admits, even when already enabled.
toggle :: proc(
	doc: ^Document,
	id: string,
	want: bool,
	now: Instant,
	journal: bool,
	admit: Admit,
	user: rawptr,
) -> (
	changed: bool,
	status: Status,
) {
	if journal {return false, .Journal}
	r := find_visible(doc, id)
	if r == nil {return false, .Not_Registered}
	if want {
		_ = admit(user, r) or_return
	}
	when MUTANT != "rewrite_repeat" {
		if r.enabled == want {return false, .Ok}
	}
	if before(now, r.updated_at) {return false, .Stale_Clock}
	r.enabled = want
	r.updated_at = now
	r.rewritten = true
	return true, .Ok
}

// Every line must be a complete JSON object. Each becomes one fixed marker, so
// no logged byte reaches the output.
redact_log :: proc(bytes: []u8, allocator: runtime.Allocator, out: ^[dynamic]u8, count: ^int = nil) -> Status {
	if len(bytes) > MAX_DOCUMENT_BYTES {return .Limit}
	start, lines := 0, 0
	for i in 0 ..< len(bytes) {
		if bytes[i] != '\n' {continue}
		p: Parser
		ok := parse_json(&p, string(bytes[start:i]), allocator)
		object := ok && p.nodes[0].kind == .Object
		oom := p.oom
		destroy_parser(&p)
		if oom {return .Memory}
		if !object {return .Invalid_Log}
		lines += 1
		if out != nil && !put(out, "[redacted]\n") {return .Memory}
		start = i + 1
	}
	if start != len(bytes) {return .Invalid_Log}
	if count != nil {count^ = lines}
	return .Ok
}

// Log access needs visible membership. The bytes are read only after this.
log_gate :: proc(doc: ^Document, id: string, journal: bool) -> Status {
	if journal {return .Journal}
	return find_visible(doc, id) == nil ? .Not_Registered : .Ok
}
