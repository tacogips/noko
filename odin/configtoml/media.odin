// Opt-in views of operator-owned media configuration. The normal configuration
// validator leaves these sections unmanaged.
package configtoml

import "core:strings"

MEDIA_MAX_ROWS :: 128

Media_Input :: struct {
	node, role, leaf: string,
	index: u8,
	size: u32,
	digest: [32]u8,
}

Media_Grant :: struct {
	workflow: string,
	source: [32]u8,
	operations: [4]string,
	n_operations: int,
	inputs: [MEDIA_MAX_ROWS]Media_Input,
	n_inputs: int,
	transcription, synthesis: string,
}

Media_Speech_Profile :: struct {
	name, direction, provider, model, voice, endpoint, credential: string,
	credential_generation: u64,
	timeout_ms, max_input_bytes, max_output_bytes: u32,
}

Media_Tools :: struct {
	profile: string,
	memory_mib, cpus, pids, timeout_seconds: u32,
}

@(private)
media_string :: proc(t: ^Table, key: string, limit: int) -> (string, bool) {
	text, found := optional_string(t, key)
	value, present := text.?
	return value, found && present && len(value) > 0 && len(value) <= limit && !strings.contains(value, "\x00")
}

@(private)
media_optional_name :: proc(t: ^Table, key: string) -> (string, bool) {
	value, ok := optional_string(t, key)
	if !ok {return "", false}
	text, present := value.?
	if !present {return "", true}
	return text, media_identifier(text)
}

media_identifier :: proc "contextless" (text: string) -> bool {
	if len(text) == 0 || len(text) > 128 {return false}
	for b, i in transmute([]u8)text {
		if b >= '0' && b <= '9' || b >= 'a' && b <= 'z' || b >= 'A' && b <= 'Z' {continue}
		if i == 0 || (b != '-' && b != '_' && b != '.') || (b == '.' && text[i - 1] == '.') {return false}
	}
	return true
}

@(private)
media_uint :: proc(t: ^Table, key: string, low, high: i64, fallback: i64 = -1) -> (i64, bool) {
	entry, found := table_get(t, key)
	if !found {return fallback, low <= fallback && fallback <= high}
	n, ok := entry.(Integer)
	return n.number, ok && low <= n.number && n.number <= high
}

@(private)
media_nibble :: proc "contextless" (c: u8) -> (u8, bool) {
	if '0' <= c && c <= '9' {return c - '0', true}
	if 'a' <= c && c <= 'f' {return c - 'a' + 10, true}
	return 0, false
}

@(private)
media_digest :: proc(text: string) -> ([32]u8, bool) {
	if len(text) != 64 {return {}, false}
	bytes: [32]u8
	for &b, i in bytes {
		hi, high := media_nibble(text[2 * i])
		lo, low := media_nibble(text[2 * i + 1])
		if !high || !low {return {}, false}
		b = hi << 4 | lo
	}
	return bytes, bytes != {}
}

@(private)
media_table :: proc(t: ^Table, name: string) -> ^Table {
	if t == nil {return nil}
	out, ok := section(t, name)
	return out if ok else nil
}

@(private)
media_input :: proc(value: Value) -> (Media_Input, bool) {
	row, object := value.(^Table)
	if !object || row == nil || !known_keys(row, {"node", "role", "index", "leaf", "size", "sha256"}) {
		return {}, false
	}
	node, node_ok := media_string(row, "node", 128)
	role, role_ok := media_string(row, "role", 5)
	index, indexed := media_uint(row, "index", 0, 15)
	leaf, leaf_ok := media_string(row, "leaf", 255)
	size, size_ok := media_uint(row, "size", 1, 64 * 1024 * 1024)
	hash, hash_ok := media_string(row, "sha256", 64)
	digest, digested := media_digest(hash)
	if !(node_ok && role_ok && indexed && leaf_ok && size_ok && hash_ok && digested) ||
	   !media_identifier(node) || (role != "audio" && role != "video") || leaf == "." || leaf == ".." ||
	   strings.contains(leaf, "/") || strings.contains(leaf, "\\") {return {}, false}
	return {node, role, leaf, u8(index), u32(size), digest}, true
}

// The result borrows the configuration document. Operation and authority
// equality with the plan are checked by the host.
media_grant :: proc(document: ^Table, selector: string) -> (Media_Grant, bool) {
	if !media_identifier(selector) {return {}, false}
	row := media_table(media_table(media_table(document, "media"), "grants"), selector)
	if row == nil || !known_keys(row, {"workflow", "source_sha256", "operations", "inputs", "transcription", "synthesis"}) {
		return {}, false
	}
	g: Media_Grant
	workflow, id := media_string(row, "workflow", 128)
	source, src := media_string(row, "source_sha256", 64)
	digest, digested := media_digest(source)
	if !id || !media_identifier(workflow) || !src || !digested {return {}, false}
	g.workflow, g.source = workflow, digest
	ops, _ := table_get(row, "operations")
	operations, listed := ops.(^Array)
	if !listed || operations == nil || len(operations.items) == 0 || len(operations.items) > len(g.operations) {
		return {}, false
	}
	for value, i in operations.items {
		name, ok := value.(string)
		if !ok || !media_identifier(name) {return {}, false}
		for prior in g.operations[:i] {
			if prior == name {return {}, false}
		}
		g.operations[i] = name
	}
	g.n_operations = len(operations.items)
	if value, found := table_get(row, "inputs"); found {
		inputs, array := value.(^Array)
		if !array || inputs == nil || len(inputs.items) > len(g.inputs) {return {}, false}
		for item, i in inputs.items {
			input, ok := media_input(item)
			if !ok {return {}, false}
			g.inputs[i] = input
		}
		g.n_inputs = len(inputs.items)
	}
	transcribe, t_ok := media_optional_name(row, "transcription")
	synthesize, s_ok := media_optional_name(row, "synthesis")
	if !t_ok || !s_ok || transcribe != "" && transcribe == synthesize {return {}, false}
	g.transcription, g.synthesis = transcribe, synthesize
	return g, true
}

// Resolve exactly the named enabled direction. Each reference selects a table
// in the validated TOML document, where duplicate keys/tables are rejected.
media_speech_profile :: proc(document: ^Table, name, direction: string) -> (Media_Speech_Profile, bool) {
	if !media_identifier(name) || (direction != "transcription" && direction != "synthesis") {return {}, false}
	row := media_table(media_table(media_table(document, "media"), "speech"), name)
	if row == nil || !known_keys(row, {
		"enabled", "direction", "provider", "model", "voice", "endpoint", "credential",
		"credential_generation", "timeout_ms", "max_input_bytes", "max_output_bytes",
	}) {return {}, false}
	value, _ := table_get(row, "enabled")
	enabled, flag := value.(bool)
	dir, dir_ok := media_string(row, "direction", 16)
	provider, provider_ok := media_string(row, "provider", 16)
	model, model_ok := media_string(row, "model", 256)
	endpoint, ep_ok := media_string(row, "endpoint", 256)
	credential, cred_ok := media_string(row, "credential", 128)
	generation, gen_ok := media_uint(row, "credential_generation", 1, max(i64))
	timeout, timeout_ok := media_uint(row, "timeout_ms", 1, 3600000, 120000)
	input_limit := i64(4096) if direction == "synthesis" else 25000000
	output_limit := i64(25000000) if direction == "synthesis" else 1000000
	input, input_ok := media_uint(row, "max_input_bytes", 1, input_limit, input_limit)
	output, output_ok := media_uint(row, "max_output_bytes", 1, output_limit, output_limit)
	if !(flag && enabled && dir_ok && dir == direction && provider_ok && model_ok && ep_ok && cred_ok &&
	     media_identifier(credential) && gen_ok && timeout_ok && input_ok && output_ok) {return {}, false}
	if provider != "openai" || endpoint != "https://api.openai.com" {return {}, false}
	voice: string
	if direction == "synthesis" {
		configured, ok := media_string(row, "voice", 256)
		if !ok {return {}, false}
		voice = configured
	} else if _, has := table_get(row, "voice"); has {
		return {}, false
	}
	return {name, dir, provider, model, voice, endpoint, credential, u64(generation), u32(timeout), u32(input), u32(output)}, true
}

media_tools :: proc(document: ^Table) -> (Media_Tools, bool) {
	row := media_table(media_table(document, "media"), "tools")
	if row == nil || !known_keys(row, {"profile", "memory_mib", "cpus", "pids", "timeout_seconds"}) {
		return {}, false
	}
	profile, profile_ok := media_string(row, "profile", 64)
	memory, memory_ok := media_uint(row, "memory_mib", 64, 8192, 1024)
	cpus, cpus_ok := media_uint(row, "cpus", 1, 8, 2)
	pids, pids_ok := media_uint(row, "pids", 16, 256, 64)
	timeout, timeout_ok := media_uint(row, "timeout_seconds", 1, 3600, 600)
	if !(profile_ok && media_identifier(profile) && memory_ok && cpus_ok && pids_ok && timeout_ok) {return {}, false}
	return {profile, u32(memory), u32(cpus), u32(pids), u32(timeout)}, true
}

Media_Apple :: struct {
	path: string,
	versions: [32]string,
	count: int,
	trust_admin_group: bool,
}

// The media route has its own reader. Generic Apple Container resolution
// remains unchanged.
media_apple :: proc(document: ^Table) -> (Media_Apple, bool) {
	t := media_table(media_table(document, "sandbox"), "apple_container")
	if t == nil || !known_keys(t, {"enabled", "cli_path", "allowed_versions", "trust_admin_group"}) {
		return {}, false
	}
	if value, found := table_get(t, "enabled"); found {
		enabled, ok := value.(bool)
		if !ok || !enabled {return {}, false}
	}
	path, path_ok := media_string(t, "cli_path", 4095)
	if !path_ok || !is_valid_abs_path(path) {return {}, false}
	value, _ := table_get(t, "allowed_versions")
	versions, ok := value.(^Array)
	if !ok || versions == nil || len(versions.items) == 0 || len(versions.items) > 32 {return {}, false}
	out := Media_Apple{path = path, count = len(versions.items)}
	for entry, i in versions.items {
		version, text := entry.(string)
		if !text || len(version) == 0 || len(version) > 32 {return {}, false}
		for prior in out.versions[:i] {
			if prior == version {return {}, false}
		}
		out.versions[i] = version
	}
	if entry, found := table_get(t, "trust_admin_group"); found {
		trust, valid := entry.(bool)
		if !valid {return {}, false}
		out.trust_admin_group = trust
	}
	return out, true
}

// Native-only opt-in. Test ports and speech-only grants use their existing readers.
Media_Apple_Local :: struct {
	cli, helper, kernel, init: [32]u8,
}

media_apple_local :: proc(document: ^Table) -> (Media_Apple_Local, bool) {
	apple := media_table(media_table(document, "sandbox"), "apple_container")
	local := media_table(media_table(document, "media"), "apple_local")
	if apple == nil || local == nil ||
	   !known_keys(local, {"enabled", "cli_sha256", "helper_sha256", "kernel_sha256", "init_sha256"}) {
		return {}, false
	}
	for table in ([2]^Table{apple, local}) {
		value, _ := table_get(table, "enabled")
		enabled, ok := value.(bool)
		if !ok || !enabled {return {}, false}
	}
	out: Media_Apple_Local
	for key, i in ([4]string{"cli_sha256", "helper_sha256", "kernel_sha256", "init_sha256"}) {
		value, present := media_string(local, key, 64)
		digest, valid := media_digest(value)
		if !present || !valid {return {}, false}
		switch i {
		case 0: out.cli = digest
		case 1: out.helper = digest
		case 2: out.kernel = digest
		case 3: out.init = digest
		}
	}
	return out, true
}
