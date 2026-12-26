// The version 1 registry document. Decode keeps member spans and encode emits
// the historical member order with the original value spellings.
package pluginregistry

import "base:runtime"
import "core:slice"
import "core:strings"

Source :: enum u8 {
	Installed,
	Linked,
}

// Declared in the historical writer order.
Field :: enum u8 {
	Enabled,
	Binary_Digests,
	Trust_Tier,
	Trust_Tier_Migrated,
	ID,
	Installed_At,
	Manifest_Digest,
	Root_Path,
	Source_Kind,
	Source_URI,
	Updated_At,
}

@(private)
FIELD_NAMES := [Field]string {
	.Enabled             = "enabled",
	.Binary_Digests      = "binary_digests",
	.Trust_Tier          = "trust_tier",
	.Trust_Tier_Migrated = "trust_tier_migrated",
	.ID                  = "id",
	.Installed_At        = "installed_at",
	.Manifest_Digest     = "manifest_digest",
	.Root_Path           = "root_path",
	.Source_Kind         = "source_kind",
	.Source_URI          = "source_uri",
	.Updated_At          = "updated_at",
}

@(private)
Span :: struct {
	start, end: int,
}

// Strings view the owning document.
Record :: struct {
	id:           string,
	root_path:    string,
	source_uri:   string,
	digest:       string,
	installed_at: Instant,
	updated_at:   Instant,
	source:       Source,
	enabled:      bool,
	tiered:       bool,
	tier:         Tier,
	binaries:     int,
	// Enabled and updated_at are written from this value.
	rewritten:    bool,
	// Further members written from this value instead of their source span.
	replaced:     bit_set[Field],
	spans:        [Field]Span,
}

// src is borrowed and must outlive the document.
Document :: struct {
	src:       string,
	text:      [dynamic]u8,
	records:   []Record,
	allocator: runtime.Allocator,
}

destroy_document :: proc(d: ^Document) {
	delete(d.text)
	delete(d.records, d.allocator)
	d^ = {}
}

// An absent index is this value.
empty_document :: proc(allocator: runtime.Allocator) -> Document {
	return Document{allocator = allocator}
}

decode :: proc(src, store: string, allocator: runtime.Allocator) -> (doc: Document, status: Status) {
	built, built_status := build_document(src, store, allocator)
	if built_status != .Ok {
		destroy_document(&built)
		return {}, built_status
	}
	return built, .Ok
}

// The result owns whatever was built, also on failure: the caller releases it.
@(private)
build_document :: proc(src, store: string, allocator: runtime.Allocator) -> (doc: Document, status: Status) {
	if len(src) > MAX_DOCUMENT_BYTES {return {}, .Limit}
	p: Parser
	ok := parse_json(&p, src, allocator)
	// The decoded text moves to the document, so only the nodes are freed here.
	doc = Document{src = src, text = p.text, allocator = allocator}
	defer delete(p.nodes)
	if p.oom {return doc, .Memory}
	if !ok || p.nodes[0].kind != .Object {return doc, .Invalid_Document}
	records, version := -1, -1
	for c := p.nodes[0].first; c >= 0; c = p.nodes[c].next {
		switch node_key(&p, c) {
		case "records":
			records = c
		case "version":
			version = c
		case:
			return doc, .Invalid_Document
		}
	}
	if records < 0 || version < 0 || p.nodes[records].kind != .Array || p.nodes[version].kind != .Number {
		return doc, .Invalid_Document
	}
	if src[p.nodes[version].start:p.nodes[version].end] != "1" {return doc, .Unsupported_Version}
	count := 0
	for c := p.nodes[records].first; c >= 0; c = p.nodes[c].next {count += 1}
	if count > MAX_RECORDS {return doc, .Limit}
	list, err := make([]Record, count, allocator)
	if err != nil {return doc, .Memory}
	doc.records = list
	i := 0
	for c := p.nodes[records].first; c >= 0; c = p.nodes[c].next {
		if !decode_record(&p, c, store, &doc.records[i]) {return doc, .Invalid_Document}
		i += 1
	}
	slice.sort_by(doc.records, proc(a, b: Record) -> bool {return a.id < b.id})
	for k in 1 ..< count {
		if doc.records[k].id == doc.records[k - 1].id {return doc, .Invalid_Document}
	}
	return doc, .Ok
}

@(private)
decode_record :: proc(p: ^Parser, object: int, store: string, r: ^Record) -> bool {
	if p.nodes[object].kind != .Object {return false}
	found: [Field]int
	for &f in found {f = -1}
	for c := p.nodes[object].first; c >= 0; c = p.nodes[c].next {
		key := node_key(p, c)
		known := false
		for name, field in FIELD_NAMES {
			if name != key {continue}
			found[field] = c
			r.spans[field] = {p.nodes[c].start, p.nodes[c].end}
			known = true
			break
		}
		if !known {return false}
	}
	for field in Field {
		#partial switch field {
		case .Binary_Digests, .Trust_Tier, .Trust_Tier_Migrated:
		case:
			if found[field] < 0 {return false}
		}
	}
	text :: proc(p: ^Parser, node: int) -> (string, bool) {
		if p.nodes[node].kind != .String {return "", false}
		return node_string(p, node), true
	}
	if p.nodes[found[.Enabled]].kind != .Bool {return false}
	r.enabled = p.nodes[found[.Enabled]].truth
	if i := found[.Binary_Digests]; i >= 0 {
		if p.nodes[i].kind != .Object {return false}
		for c := p.nodes[i].first; c >= 0; c = p.nodes[c].next {
			value := text(p, c) or_return
			if !valid_digest(value) {return false}
			r.binaries += 1
		}
	}
	if i := found[.Trust_Tier]; i >= 0 && p.nodes[i].kind != .Null {
		spelled := text(p, i) or_return
		for name, tier in TIER_NAMES {
			if name == spelled {r.tier, r.tiered = tier, true}
		}
		if spelled == TIER_ALIAS {r.tier, r.tiered = .Emit, true}
		if !r.tiered {return false}
	}
	if i := found[.Trust_Tier_Migrated]; i >= 0 && p.nodes[i].kind != .Bool {return false}
	r.id = text(p, found[.ID]) or_return
	r.digest = text(p, found[.Manifest_Digest]) or_return
	r.root_path = text(p, found[.Root_Path]) or_return
	r.source_uri = text(p, found[.Source_URI]) or_return
	installed := text(p, found[.Installed_At]) or_return
	updated := text(p, found[.Updated_At]) or_return
	r.installed_at = parse_instant(installed) or_return
	r.updated_at = parse_instant(updated) or_return
	switch text(p, found[.Source_Kind]) or_return {
	case "Installed":
		r.source = .Installed
	case "Linked":
		r.source = .Linked
	case:
		return false
	}
	if !valid_id(r.id) || !valid_digest(r.digest) || before(r.updated_at, r.installed_at) {return false}
	if !valid_path(r.root_path) || !valid_source_uri(r.source_uri) {return false}
	return bound_to_store(r, store)
}

// path is dir or lies below it, by spelling.
within :: proc(path, dir: string) -> bool {
	return path == dir || (len(path) > len(dir) && strings.has_prefix(path, dir) && path[len(dir)] == '/')
}

@(private)
bound_to_store :: proc(r: ^Record, store: string) -> bool {
	switch r.source {
	case .Installed:
		if !within(r.root_path, store) {return false}
		rest := r.root_path[len(store):]
		PREFIX :: "/installed/"
		return strings.has_prefix(rest, PREFIX) && rest[len(PREFIX):] == r.id
	case .Linked:
		if within(r.root_path, store) || within(store, r.root_path) {return false}
		buf: [MAX_PATH_BYTES]u8
		path, ok := decode_file_url(r.source_uri, &buf)
		return ok && path == r.root_path
	}
	return false
}

@(private)
put :: proc(out: ^[dynamic]u8, s: string) -> bool {
	_, err := append(out, s)
	return err == nil
}

@(private)
put_compact :: proc(out: ^[dynamic]u8, raw: string) -> bool {
	quoted, escaped := false, false
	start := 0
	for i in 0 ..< len(raw) {
		c := raw[i]
		if quoted {
			if escaped {
				escaped = false
			} else if c == '\\' {
				escaped = true
			} else if c == '"' {
				quoted = false
			}
			continue
		}
		switch c {
		case '"':
			quoted = true
		case ' ', '\t', '\r', '\n':
			if !put(out, raw[start:i]) {return false}
			start = i + 1
		}
	}
	return put(out, raw[start:])
}

// One JSON string. Admitted paths and identifiers carry no control bytes.
@(private)
put_string :: proc(out: ^[dynamic]u8, s: string) -> bool {
	if !put(out, `"`) {return false}
	start := 0
	for i in 0 ..< len(s) {
		if s[i] != '"' && s[i] != '\\' {continue}
		if !put(out, s[start:i]) || !put(out, `\`) {return false}
		start = i
	}
	return put(out, s[start:]) && put(out, `"`)
}

@(private)
put_instant :: proc(out: ^[dynamic]u8, at: Instant) -> bool {
	buf: [40]u8
	return put_string(out, format_instant(at, &buf))
}

@(private)
put_field :: proc(out: ^[dynamic]u8, r: ^Record, field: Field) -> bool {
	switch field {
	case .Enabled:
		return put(out, r.enabled ? "true" : "false")
	case .Binary_Digests:
		return put(out, "{}")
	case .Trust_Tier:
		return put_string(out, TIER_NAMES[r.tier])
	case .Trust_Tier_Migrated:
		return put(out, "false")
	case .ID:
		return put_string(out, r.id)
	case .Installed_At:
		return put_instant(out, r.installed_at)
	case .Manifest_Digest:
		return put_string(out, r.digest)
	case .Root_Path:
		return put_string(out, r.root_path)
	case .Source_Kind:
		return put_string(out, r.source == .Installed ? "Installed" : "Linked")
	case .Source_URI:
		return put_string(out, r.source_uri)
	case .Updated_At:
		return put_instant(out, r.updated_at)
	}
	return false
}

// Records are already in ascending ID order.
// The caller owns out only when the status is Ok.
encode :: proc(doc: ^Document, allocator: runtime.Allocator) -> (out: [dynamic]u8, status: Status) {
	built := make([dynamic]u8, allocator)
	status = encode_into(&built, doc)
	if status != .Ok {
		delete(built)
		return nil, status
	}
	return built, .Ok
}

@(private)
encode_into :: proc(out: ^[dynamic]u8, doc: ^Document) -> Status {
	if !put(out, `{"records":[`) {return .Memory}
	written := 0
	for &r in doc.records {
		when MUTANT == "drop_peers" {
			if !r.enabled && !r.rewritten {continue}
		}
		if written > 0 && !put(out, ",") {return .Memory}
		written += 1
		if !put(out, "{") {return .Memory}
		first := true
		for field in Field {
			span := r.spans[field]
			replaced := field in r.replaced || (r.rewritten && (field == .Enabled || field == .Updated_At))
			if span.end == 0 && !replaced {continue}
			if !first && !put(out, ",") {return .Memory}
			first = false
			if !put(out, `"`) || !put(out, FIELD_NAMES[field]) || !put(out, `":`) {return .Memory}
			ok := replaced ? put_field(out, &r, field) : put_compact(out, doc.src[span.start:span.end])
			if !ok {return .Memory}
		}
		if !put(out, "}") {return .Memory}
	}
	if !put(out, "],\"version\":1}\n") {return .Memory}
	if len(out^) > MAX_DOCUMENT_BYTES {return .Limit}
	return .Ok
}
