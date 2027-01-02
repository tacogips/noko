package flowplan

// The plugin node of noko-plan-2: its closed schema, lowering and read
// accessor (docs/migration/noko-plugin-steps.md section 4). The plugin store is
// read only by the runner, so compiling a plan opens nothing.

import ds "../datastep"

MAX_PLUGIN_NAME       :: 63
MAX_PLUGIN_VERSION    :: 256
PLUGIN_DIGEST_HEX     :: 64
MAX_PLUGIN_TIMEOUT_MS :: 3_600_000

Plugin_View :: struct {
	id, version, integrity: string, // borrow the plan; "" when not stated
	timeout_ms:             u32, // 0 when not stated
	input_as:               ds.Input_As,
	repeatable:             bool,
}

@(private)
Plugin_Record :: struct {
	id, version, integrity: Span, // an absent member is an empty span
	timeout_ms, input_as:   u32,
	repeatable:             bool,
}

// One name of an id: 1 to 63 bytes of a-z 0-9 -, starting with a letter or digit.
@(private)
plugin_name_ok :: proc(name: string) -> bool {
	if len(name) < 1 || len(name) > MAX_PLUGIN_NAME {return false}
	for i in 0 ..< len(name) {
		switch name[i] {
		case 'a' ..= 'z', '0' ..= '9':
		case '-':
			if i == 0 {return false}
		case:
			return false
		}
	}
	return true
}

// "name" or "name/name". The form rule of pluginexec.step_id_ok, repeated here
// so that this package does not import the plugin packages.
@(private)
plugin_id_ok :: proc(id: string) -> bool {
	for i in 0 ..< len(id) {
		if id[i] == '/' {return plugin_name_ok(id[:i]) && plugin_name_ok(id[i + 1:])}
	}
	return plugin_name_ok(id)
}

@(private)
plugin_digest_ok :: proc(text: string) -> bool {
	if len(text) != PLUGIN_DIGEST_HEX {return false}
	for i in 0 ..< len(text) {
		switch text[i] {
		case '0' ..= '9', 'a' ..= 'f':
		case:
			return false
		}
	}
	return true
}

@(private)
schema_plugin :: proc(s: ^Schema, i: u32) -> bool {
	f: Fields
	if !fields(s, i, {"id", "version", "integrityDigest", "timeoutMs", "inputAs", "repeatable"}, 1, &f) {return false}
	id, version, digest := f.values[0], f.values[1], f.values[2]
	timeout, input_as, repeatable := f.values[3], f.values[4], f.values[5]
	if s.tape[id].kind != .Text {return reject(s, id, .Wrong_Type)}
	if !plugin_id_ok(decoded(s, id)) {return reject(s, id, .Invalid_Id)}
	if version != 0 {
		if !literal_text(s, version, MAX_PLUGIN_VERSION) {return false}
		if len(decoded(s, version)) == 0 {return reject(s, version, .Invalid_Value)}
	}
	if digest != 0 {
		if s.tape[digest].kind != .Text {return reject(s, digest, .Wrong_Type)}
		if !plugin_digest_ok(decoded(s, digest)) {return reject(s, digest, .Invalid_Value)}
	}
	if timeout != 0 && !positive(s, timeout, MAX_PLUGIN_TIMEOUT_MS) {return false}
	if input_as != 0 && !choice(s, input_as, {"json", "text"}) {return false}
	return repeatable == 0 || schema_boolean(s, repeatable)
}

@(private)
lower_plugin :: proc(p: ^Preparation, b: ^Backing, node: int, obj: u32) {
	s := &p.schema
	plugin := lookup_member(s, obj, "plugin")
	record := &b.plugins[node]
	record.id = token_span(s.tape[lookup_member(s, plugin, "id")])
	if version := lookup_member(s, plugin, "version"); version != 0 {record.version = token_span(s.tape[version])}
	if digest := lookup_member(s, plugin, "integrityDigest"); digest != 0 {record.integrity = token_span(s.tape[digest])}
	if timeout := lookup_member(s, plugin, "timeoutMs"); timeout != 0 {record.timeout_ms = validated_uint(s, timeout)}
	record.input_as = u32(ds.Input_As.Json)
	if stated := lookup_member(s, plugin, "inputAs"); stated != 0 && decoded(s, stated) == "text" {
		record.input_as = u32(ds.Input_As.Text)
	}
	if repeatable := lookup_member(s, plugin, "repeatable"); repeatable != 0 {
		record.repeatable = s.tape[repeatable].kind == .True
	}
}

plugin :: proc(p: ^Plan, i: Node_Index) -> (Plugin_View, bool) {
	b := backing(p)
	if b == nil || u32(i) >= b.graph.n_nodes || b.graph.nodes[i].kind != .Plugin {return {}, false}
	r := b.plugins[i]
	return {
		id         = material(b.pool, r.id),
		version    = material(b.pool, r.version),
		integrity  = material(b.pool, r.integrity),
		timeout_ms = r.timeout_ms,
		input_as   = ds.Input_As(r.input_as),
		repeatable = r.repeatable,
	}, true
}
