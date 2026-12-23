// Deterministic reports. Every object key is printed in sorted order.
package meshcli

import rules "../meshrules"
import store "../meshstore"

@(private)
Out :: struct {
	buf:    [dynamic]u8,
	failed: bool,
}

@(private)
put :: proc(out: ^Out, text: string) {
	if _, e := append(&out.buf, text); e != nil {
		out.failed = true
	}
}

@(private)
put_u64 :: proc(out: ^Out, value: u64) {
	digits: [20]u8
	at := len(digits)
	rest := value
	for {
		at -= 1
		digits[at] = '0' + u8(rest % 10)
		rest /= 10
		if rest == 0 {
			break
		}
	}
	put(out, string(digits[at:]))
}

@(private)
put_i64 :: proc(out: ^Out, value: i64) {
	if value < 0 {
		put(out, "-")
		put_u64(out, 0 - u64(value))
		return
	}
	put_u64(out, u64(value))
}

@(private)
put_quoted :: proc(out: ^Out, text: string) {
	HEX := "0123456789abcdef"
	put(out, "\"")
	start := 0
	for i in 0 ..< len(text) {
		c := text[i]
		if c >= 0x20 && c != '"' && c != '\\' {
			continue
		}
		put(out, text[start:i])
		start = i + 1
		switch c {
		case '"':
			put(out, "\\\"")
		case '\\':
			put(out, "\\\\")
		case 0x08:
			put(out, "\\b")
		case 0x0c:
			put(out, "\\f")
		case '\n':
			put(out, "\\n")
		case '\r':
			put(out, "\\r")
		case '\t':
			put(out, "\\t")
		case:
			put(out, "\\u00")
			high := int(c >> 4)
			low := int(c & 15)
			put(out, HEX[high:high + 1])
			put(out, HEX[low:low + 1])
		}
	}
	put(out, text[start:])
	put(out, "\"")
}

@(private)
put_strings :: proc(out: ^Out, items: []string) {
	put(out, "[")
	for item, i in items {
		if i > 0 {
			put(out, ",")
		}
		put_quoted(out, item)
	}
	put(out, "]")
}

@(private)
put_peer :: proc(out: ^Out, p: store.Peer, now_ms: i64) {
	age: i64
	health := rules.Health.Unknown
	if p.has_telemetry {
		age = rules.age_ms(now_ms, p.received_at_ms)
		health = rules.health_of_age(age)
	}
	put(out, `{"active_drones":`)
	if p.has_telemetry {
		put_u64(out, p.active_drones)
	} else {
		put(out, "null")
	}
	put(out, `,"addr":`)
	if p.has_addr {
		put_quoted(out, p.addr)
	} else {
		put(out, "null")
	}
	put(out, `,"dead_letters":`)
	put_i64(out, p.dead_letters)
	put(out, `,"env_id":`)
	put_quoted(out, p.env_id)
	put(out, `,"health":`)
	put_quoted(out, rules.health_name(health))
	put(out, `,"peer_id":`)
	put_quoted(out, p.peer_id)
	put(out, `,"role":`)
	put_quoted(out, rules.role_name(p.role))
	put(out, `,"telemetry_age_ms":`)
	if p.has_telemetry {
		put_i64(out, age)
	} else {
		put(out, "null")
	}
	put(out, "}")
}

@(private)
put_key :: proc(out: ^Out, lead, name: string) {
	put(out, lead)
	put_quoted(out, name)
	put(out, ":")
}

@(private)
put_entry :: proc(out: ^Out, row: store.Telemetry) {
	s := row.snapshot
	put_key(out, "{", "node")
	put_quoted(out, row.node)
	put_key(out, ",", "received_at_ms")
	put_i64(out, row.received_at_ms)
	put_key(out, ",", "telemetry")
	put_key(out, "{", store.FIELD_ACTIVE_DRONES)
	put_u64(out, s.active_drones)
	put_key(out, ",", store.FIELD_ACTIVE_TASKS)
	put(out, "[]")
	put_key(out, ",", store.FIELD_AI_QUOTAS)
	put(out, "[]")
	put_key(out, ",", store.FIELD_CAPABILITY_TAGS)
	put_strings(out, s.capability_tags[:])
	put_key(out, ",", store.FIELD_CPU_UTILIZATION)
	put(out, s.cpu_utilization)
	put_key(out, ",", store.FIELD_DELEGATABLE_TAGS)
	put_strings(out, s.delegatable_tags[:])
	put_key(out, ",", store.FIELD_DISK_FREE_MIB)
	put_u64(out, s.disk_free_mib)
	put_key(out, ",", store.FIELD_EPOCH)
	put_u64(out, s.epoch)
	put_key(out, ",", store.FIELD_MAX_DRONES)
	put_u64(out, s.max_drones)
	put_key(out, ",", store.FIELD_MEMORY_FREE_MIB)
	put_u64(out, s.memory_free_mib)
	put_key(out, ",", store.FIELD_NODE_ID)
	put_quoted(out, s.node_id)
	put_key(out, ",", store.FIELD_ROLE)
	put_quoted(out, rules.role_name(s.role))
	put_key(out, ",", store.FIELD_TOOLCHAINS)
	put_strings(out, s.toolchains[:])
	put_key(out, ",", store.FIELD_WORKFLOW_CATALOG_DIGEST)
	put_quoted(out, s.catalog_digest)
	put(out, "}}")
}

// Text is one object per line. JSON is one object holding the named array.
@(private)
render_peers :: proc(out: ^Out, rows: []store.Peer, now_ms: i64, json: bool, key: string) {
	if json {
		put_key(out, "{", key)
		put(out, "[")
	}
	for row, i in rows {
		if json && i > 0 {
			put(out, ",")
		}
		put_peer(out, row, now_ms)
		if !json {
			put(out, "\n")
		}
	}
	if json {
		put(out, "]}\n")
	}
}

@(private)
render_telemetry :: proc(out: ^Out, rows: []store.Telemetry, json: bool) {
	if json {
		put_key(out, "{", "telemetry")
		put(out, "[")
	}
	for row, i in rows {
		if json && i > 0 {
			put(out, ",")
		}
		put_entry(out, row)
		if !json {
			put(out, "\n")
		}
	}
	if json {
		put(out, "]}\n")
	}
}
