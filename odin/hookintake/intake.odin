package hookintake

// Public intake entry points for the host. open_record runs the whole
// pre-storage pipeline over one framed request in a fixed order. Headers,
// signature over the exact bytes, freshness, then the strict JSON record,
// then the pure gate. No decoded byte is trusted before the signature
// matched. Nothing here writes anywhere.

import "base:runtime"
import "core:crypto"
import "core:crypto/hmac"
import "core:mem"
import policy "./policy"

// HMAC-SHA256 over the exact signed bytes, compared in constant time with
// every v1 candidate. All candidates are compared so timing does not reveal
// which one matched.
@(private)
verify_signature :: proc(reg: ^Registration, h: ^Head, body: []u8) -> bool {
	if reg.key_len < KEY_MIN || h.tag_count < 1 {
		return false
	}
	ctx: hmac.Context
	hmac.init(&ctx, .SHA256, reg.key[:reg.key_len])
	dot := []u8{'.'}
	if reg.profile == .Svix_V1 {
		hmac.update(&ctx, transmute([]u8)h.id)
		hmac.update(&ctx, dot)
	}
	hmac.update(&ctx, transmute([]u8)h.stamp_text)
	hmac.update(&ctx, dot)
	hmac.update(&ctx, body)
	mac: [TAG_LEN]u8
	hmac.final(&ctx, mac[:])
	matched := 0
	for i in 0 ..< h.tag_count {
		matched |= crypto.compare_constant_time(mac[:], h.tags[i][:])
	}
	wipe(mac[:])
	return matched == 1
}

@(private)
replay_key_of :: proc(reg: ^Registration, h: ^Head, body: []u8) -> (k: Replay_Key) {
	switch reg.profile {
	case .Svix_V1:
		copy(k.buf[:], h.id)
		k.len = u8(len(h.id))
	case .Timestamp_Body_V1:
		d := signed_digest(h.stamp_text, body)
		hex_lower(k.buf[:], d[:])
		k.len = HEX_LEN
	}
	return
}

@(private)
Envelope :: struct {
	instance:  Name,
	source:    Name,
	scope:     Name,
	kind:      Name,
	time:      i64,
	fetched:   bool,
	payload:   []u8,
	canonical: []u8,
}

// Decodes the strict record. The payload slice borrows `body`. The canonical
// bytes are owned and released by the caller on success.
@(private)
decode_envelope :: proc(body: []u8, allocator: runtime.Allocator) -> (env: Envelope, err: Error) {
	s := Scanner {
		data  = body,
		alloc = allocator,
	}
	if !open_object(&s) {
		return {}, .Bad_Json
	}
	key := make([dynamic]u8, 0, 16, allocator)
	dec := make([dynamic]u8, 0, ID_FIELD_CAP, allocator)
	canon, merr := make([dynamic]u8, 0, len(body), allocator)
	defer {
		delete(key)
		delete(dec)
		if err != .None {
			delete(canon)
		}
	}
	if merr != nil {
		return {}, .Out_Of_Memory
	}
	seen: bit_set[Field]
	first := true
	for {
		more, ok := next_member(&s, first)
		if !ok {
			return {}, .Bad_Json
		}
		if !more {
			break
		}
		first = false
		if e := read_key(&s, &key); e != .None {
			return {}, e
		}
		field, known := field_of(string(key[:]))
		if !known || field in seen {
			return {}, .Bad_Json
		}
		seen += {field}
		clear(&dec)
		e := read_field(&s, field, &env, &dec, &canon)
		if e != .None {
			return {}, e
		}
	}
	if !finish_object(&s) || seen != ALL_FIELDS {
		return {}, .Bad_Json
	}
	env.canonical = canon[:]
	return env, .None
}

@(private)
ID_FIELD_CAP :: 64

@(private)
Field :: enum u8 {
	Instance,
	Source,
	Scope,
	Kind,
	T,
	Fetched,
	Payload,
}

@(private)
ALL_FIELDS :: bit_set[Field]{.Instance, .Source, .Scope, .Kind, .T, .Fetched, .Payload}

@(private)
field_of :: proc(k: string) -> (Field, bool) {
	switch k {
	case "instance":
		return .Instance, true
	case "source":
		return .Source, true
	case "scope":
		return .Scope, true
	case "kind":
		return .Kind, true
	case "t":
		return .T, true
	case "fetched":
		return .Fetched, true
	case "payload":
		return .Payload, true
	}
	return .Instance, false
}

@(private)
read_field :: proc(s: ^Scanner, f: Field, env: ^Envelope, dec: ^[dynamic]u8, canon: ^[dynamic]u8) -> Error {
	switch f {
	case .Instance, .Source, .Scope, .Kind:
		if e := scan_string(s, dec, ID_FIELD_CAP); e != .None {
			return e
		}
		target := &env.instance
		#partial switch f {
		case .Source:
			target = &env.source
		case .Scope:
			target = &env.scope
		case .Kind:
			target = &env.kind
		}
		if !name_set(target, dec[:]) {
			return .Bad_Json
		}
	case .T:
		a, b, is_int, e := scan_number(s)
		if e != .None || !is_int {
			return .Bad_Json
		}
		v, ok := parse_signed(s.data[a:b])
		if !ok {
			return .Bad_Json
		}
		env.time = v
	case .Fetched:
		if literal(s, "true") {
			env.fetched = true
		} else if !literal(s, "false") {
			return .Bad_Json
		}
	case .Payload:
		skip_ws(s)
		start := s.pos
		if e := canon_value(s, canon); e != .None {
			return e
		}
		env.payload = s.data[start:s.pos]
	}
	return .None
}

// Runs the full pre-storage pipeline. The Record borrows `body` through its
// payload slice and owns its canonical bytes.
open_record :: proc(
	reg: ^Registration,
	head: ^Head,
	body: []u8,
	clock: Clock,
	skew: i64,
	cancelled: bool,
	allocator := context.allocator,
) -> (
	rec: Record,
	err: Error,
) {
	if reg.key_len < KEY_MIN || len(body) != head.content_length {
		return {}, .Bad_Request
	}
	switch policy.header_decide(reg.profile, head.id_present, head.id_valid) {
	case .Ok:
	case .Missing_Id:
		return {}, .Missing_Id
	case .Forbidden_Id:
		return {}, .Forbidden_Id
	case .Bad_Id:
		return {}, .Bad_Id
	}
	if !verify_signature(reg, head, body) {
		return {}, .Unauthorized
	}
	fresh := policy.fresh_decide(clock.now, head.stamp, skew, clock.ok)
	switch fresh {
	case .Fresh:
	case .Stale:
		return {}, .Stale
	case .Invalid:
		return {}, .Time_Unavailable
	}
	env, derr := decode_envelope(body, allocator)
	if derr != .None {
		return {}, derr
	}
	facts := policy.Request_Facts {
		authenticated  = true,
		instance_ok    = name_view(&env.instance) == name_view(&reg.instance),
		source_ok      = name_view(&env.source) == name_view(&reg.source),
		scope_ok       = name_view(&env.scope) == name_view(&reg.scope),
		kind_supported = name_view(&env.kind) == name_view(&reg.kind),
		fetched        = env.fetched,
		fresh          = true,
		cancelled      = cancelled,
	}
	verdict := policy.gate_decide(facts)
	switch verdict {
	case .Proceed, .Drop_Fetched:
	case .Unauthorized:
		delete(env.canonical, allocator)
		return {}, .Unauthorized
	case .Forbidden:
		delete(env.canonical, allocator)
		return {}, .Forbidden
	case .Stale:
		delete(env.canonical, allocator)
		return {}, .Stale
	case .Cancel:
		delete(env.canonical, allocator)
		return {}, .Cancelled
	}
	rec.allocator = allocator
	rec.instance = env.instance
	rec.source = env.source
	rec.scope = env.scope
	rec.kind = env.kind
	rec.profile = reg.profile
	rec.fingerprint = reg.fingerprint
	rec.replay_key = replay_key_of(reg, head, body)
	rec.stamp = head.stamp
	rec.time = env.time
	rec.kind_supported = facts.kind_supported
	rec.digest = content_digest(env.time, env.canonical)
	hex_lower(rec.relay_id[:], rec.digest[:])
	rec.payload = env.payload
	if verdict == .Drop_Fetched {
		rec.drop = true
		delete(env.canonical, allocator)
		return rec, .None
	}
	rec.canonical = env.canonical
	return rec, .None
}

// Rechecks freshness and cancellation immediately before admission.
recheck :: proc(rec: ^Record, clock: Clock, skew: i64, cancelled: bool) -> Error {
	switch policy.fresh_decide(clock.now, rec.stamp, skew, clock.ok) {
	case .Fresh:
	case .Stale:
		return .Stale
	case .Invalid:
		return .Time_Unavailable
	}
	return .Cancelled if cancelled else .None
}

record_destroy :: proc(rec: ^Record) {
	if rec.canonical != nil {
		delete(rec.canonical, rec.allocator)
	}
	rec^ = {}
}

// Builds the store handoff. A fetched drop has no handoff. Unsupported kinds
// carry no payload bytes.
admit_request :: proc(rec: ^Record) -> (req: Admit_Request, ok: bool) {
	if rec.drop {
		return {}, false
	}
	req = Admit_Request {
		instance       = name_view(&rec.instance),
		source         = name_view(&rec.source),
		scope          = name_view(&rec.scope),
		kind           = name_view(&rec.kind),
		profile        = rec.profile,
		fingerprint    = rec.fingerprint,
		replay_key     = replay_key_view(&rec.replay_key),
		relay_id       = string(rec.relay_id[:]),
		time           = rec.time,
		digest         = rec.digest,
		kind_supported = rec.kind_supported,
	}
	if rec.kind_supported {
		req.payload = rec.payload
	}
	return req, true
}

@(private)
row_same :: proc(req: ^Admit_Request, row: Stored_Row) -> bool {
	row_digest := row.digest
	return row.kind == req.kind && row.time == req.time && mem.compare(row_digest[:], req.digest[:]) == 0
}

// Maps request and store facts to the pure decision input. This holds no
// admission rules. Replay and relay rows are the stored rows the store found
// for the scoped replay key and the relay ID.
admit_facts :: proc(req: ^Admit_Request, replay, relay: Stored_Row, st: Stored_State, cancelled: bool) -> policy.Admit_Facts {
	return policy.Admit_Facts {
		replay_found = replay.found,
		replay_same = replay.found && row_same(req, replay),
		replay_dead = replay.dead,
		relay_found = relay.found,
		relay_same = relay.found && row_same(req, relay),
		relay_dead = relay.dead,
		keys = st.keys,
		key_quota = st.key_quota,
		outcomes = st.outcomes,
		outcome_quota = st.outcome_quota,
		cursor = st.cursor,
		next_position = st.next_position,
		unsettled = st.unsettled,
		intake_seq = st.intake_seq,
		kind_supported = req.kind_supported,
		cancelled = cancelled,
	}
}
