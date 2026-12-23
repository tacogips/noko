// Exact response documents. Metadata only, never a digest. The only plaintext
// token written here is the one passed by the single issue reply.
package websettings

import "core:strings"

// Room for MAX_KEYS records with every name byte escaped.
DOCUMENT_MAX :: 64 * 1024

@(private)
write_string_value :: proc(b: ^strings.Builder, value: string) {
	strings.write_byte(b, '"')
	for i in 0 ..< len(value) {
		c := value[i]
		if c == '"' || c == '\\' {strings.write_byte(b, '\\')}
		strings.write_byte(b, c)
	}
	strings.write_byte(b, '"')
}

@(private)
write_optional_time :: proc(b: ^strings.Builder, present: bool, value: i64) {
	if present {
		strings.write_i64(b, value)
	} else {
		strings.write_string(b, "null")
	}
}

@(private)
write_record :: proc(b: ^strings.Builder, record: ^Record) {
	strings.write_string(b, `{"id":`)
	write_string_value(b, text_of(&record.id))
	strings.write_string(b, `,"name":`)
	write_string_value(b, text_of(&record.name))
	strings.write_string(b, `,"purpose":`)
	write_string_value(b, purpose_names[record.purpose])
	strings.write_string(b, `,"workerID":`)
	if record.worker_id.len == 0 {
		strings.write_string(b, "null")
	} else {
		write_string_value(b, text_of(&record.worker_id))
	}
	strings.write_string(b, `,"scope":`)
	write_string_value(b, scope_names[record.scope])
	strings.write_string(b, `,"createdAt":`)
	strings.write_i64(b, record.created_at)
	strings.write_string(b, `,"expiresAt":`)
	write_optional_time(b, record.has_expires, record.expires_at)
	strings.write_string(b, `,"revokedAt":`)
	write_optional_time(b, record.has_revoked, record.revoked_at)
	strings.write_string(b, `,"activation":`)
	write_string_value(b, activation_names[effective_activation(record^)])
	strings.write_byte(b, '}')
}

render_list :: proc(buf: []u8, state: ^State) -> string {
	b := strings.builder_from_bytes(buf)
	strings.write_string(&b, `{"requireClientKey":`)
	strings.write_string(&b, "true" if state.require_client_key else "false")
	strings.write_string(&b, `,"revision":`)
	strings.write_u64(&b, state.revision)
	strings.write_string(&b, `,"keys":[`)
	for i in 0 ..< state.count {
		if i > 0 {strings.write_byte(&b, ',')}
		write_record(&b, &state.keys[i].record)
	}
	strings.write_string(&b, "]}")
	return strings.to_string(b)
}

render_issued :: proc(buf: []u8, record: Record, token: string, revision: u64) -> string {
	stored := record
	b := strings.builder_from_bytes(buf)
	strings.write_string(&b, `{"key":`)
	write_record(&b, &stored)
	strings.write_string(&b, `,"token":`)
	write_string_value(&b, token)
	strings.write_string(&b, `,"revision":`)
	strings.write_u64(&b, revision)
	strings.write_byte(&b, '}')
	return strings.to_string(b)
}

render_revoked :: proc(buf: []u8, record: Record, revision: u64) -> string {
	stored := record
	b := strings.builder_from_bytes(buf)
	strings.write_string(&b, `{"key":`)
	write_record(&b, &stored)
	strings.write_string(&b, `,"revision":`)
	strings.write_u64(&b, revision)
	strings.write_byte(&b, '}')
	return strings.to_string(b)
}

render_policy :: proc(buf: []u8, require: bool, revision: u64) -> string {
	b := strings.builder_from_bytes(buf)
	strings.write_string(&b, `{"requireClientKey":`)
	strings.write_string(&b, "true" if require else "false")
	strings.write_string(&b, `,"revision":`)
	strings.write_u64(&b, revision)
	strings.write_byte(&b, '}')
	return strings.to_string(b)
}

render_server_open :: proc(buf: []u8, status: Server_Status) -> string {
	b := strings.builder_from_bytes(buf)
	strings.write_string(&b, `{"enabled":`)
	strings.write_string(&b, "true" if status.enabled else "false")
	strings.write_string(&b, `,"url":"http://127.0.0.1:`)
	strings.write_int(&b, int(status.port))
	strings.write_string(&b, `"}`)
	return strings.to_string(b)
}
