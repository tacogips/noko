package eventstore_policy

// Pure envelope parsing and sink frame building. Both formats are fixed
// ASCII headers followed by exact payload bytes.
//
// Envelope (inbox file)      Frame (sink file)
//   noko-event 1               noko-delivery 1
//                              token HEX32
//   instance ID                instance ID
//   source ID                  source ID
//   event ID                   event ID
//   cursor N                   cursor N
//   length N                   length N
//   PAYLOAD                    PAYLOAD
//
// Unknown, repeated, reordered or missing fields, leading zeros, overflow,
// truncation and trailing bytes are all refused.

ID_MAX :: 64
PAYLOAD_MAX :: 32768
ENVELOPE_MAX :: 65536
TOKEN_LEN :: 32
FRAME_MAX :: ENVELOPE_MAX + 128

valid_id :: proc "contextless" (s: string) -> bool {
	if len(s) < 1 || len(s) > ID_MAX {
		return false
	}
	for i in 0 ..< len(s) {
		c := s[i]
		alnum := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')
		if i == 0 && !alnum {
			return false
		}
		if !alnum && c != '.' && c != '_' && c != '-' {
			return false
		}
	}
	return true
}

valid_token :: proc "contextless" (s: string) -> bool {
	if len(s) != TOKEN_LEN {
		return false
	}
	for i in 0 ..< len(s) {
		c := s[i]
		if !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')) {
			return false
		}
	}
	return true
}

// Canonical positive decimal that fits a signed 64-bit integer.
parse_position :: proc "contextless" (s: string) -> (value: i64, ok: bool) {
	if len(s) < 1 || len(s) > 19 || s[0] == '0' {
		return 0, false
	}
	v: u64
	for i in 0 ..< len(s) {
		c := s[i]
		if c < '0' || c > '9' {
			return 0, false
		}
		v = v * 10 + u64(c - '0')
	}
	if v > u64(max(i64)) {
		return 0, false
	}
	return i64(v), true
}

Envelope :: struct {
	instance: string,
	source:   string,
	event:    string,
	position: i64,
	payload:  []u8,
}

Parse_Error :: enum u8 {
	None,
	Truncated,
	Oversized,
	Malformed,
	Trailing,
}

@(private)
read_line :: proc "contextless" (data: []u8, at: ^int) -> (string, bool) {
	start := at^
	for i := start; i < len(data); i += 1 {
		if data[i] == '\n' {
			at^ = i + 1
			return string(data[start:i]), true
		}
	}
	return "", false
}

@(private)
field :: proc "contextless" (data: []u8, at: ^int, name: string) -> (string, Parse_Error) {
	text, found := read_line(data, at)
	if !found {
		return "", .Truncated
	}
	if len(text) <= len(name) + 1 || text[:len(name)] != name || text[len(name)] != ' ' {
		return "", .Malformed
	}
	return text[len(name) + 1:], .None
}

// Result strings and payload borrow data.
parse_envelope :: proc "contextless" (data: []u8) -> (e: Envelope, err: Parse_Error) {
	if len(data) > ENVELOPE_MAX {
		return {}, .Oversized
	}
	at := 0
	first, found := read_line(data, &at)
	if !found {
		return {}, .Truncated
	}
	if first != "noko-event 1" {
		return {}, .Malformed
	}
	e.instance = field(data, &at, "instance") or_return
	e.source = field(data, &at, "source") or_return
	e.event = field(data, &at, "event") or_return
	cursor := field(data, &at, "cursor") or_return
	length := field(data, &at, "length") or_return
	if !valid_id(e.instance) || !valid_id(e.source) || !valid_id(e.event) {
		return {}, .Malformed
	}
	pos, pok := parse_position(cursor)
	if !pok {
		return {}, .Malformed
	}
	e.position = pos
	n, nok := parse_position(length)
	if !nok {
		if length == "0" {
			n, nok = 0, true
		} else {
			return {}, .Malformed
		}
	}
	if n > PAYLOAD_MAX {
		return {}, .Oversized
	}
	rest := len(data) - at
	if rest < int(n) {
		return {}, .Truncated
	}
	if rest > int(n) {
		return {}, .Trailing
	}
	e.payload = data[at:]
	return e, .None
}

Frame_Fields :: struct {
	token:    string,
	instance: string,
	source:   string,
	event:    string,
	position: i64,
	payload:  []u8,
}

@(private)
put :: proc "contextless" (out: []u8, at: ^int, s: string) -> bool {
	if at^ + len(s) > len(out) {
		return false
	}
	copy(out[at^:], s)
	at^ += len(s)
	return true
}

@(private)
put_dec :: proc "contextless" (out: []u8, at: ^int, v: u64) -> bool {
	buf: [20]u8
	i := len(buf)
	x := v
	for {
		i -= 1
		buf[i] = u8('0' + x % 10)
		x /= 10
		if x == 0 {
			break
		}
	}
	return put(out, at, string(buf[i:]))
}

// Writes the complete sink frame. False when it does not fit or a field is
// malformed.
frame_write :: proc "contextless" (out: []u8, f: Frame_Fields) -> (n: int, ok: bool) {
	if !valid_token(f.token) || !valid_id(f.instance) || !valid_id(f.source) || !valid_id(f.event) || f.position <= 0 || len(f.payload) > PAYLOAD_MAX {
		return 0, false
	}
	at := 0
	put(out, &at, "noko-delivery 1\ntoken ") or_return
	put(out, &at, f.token) or_return
	put(out, &at, "\ninstance ") or_return
	put(out, &at, f.instance) or_return
	put(out, &at, "\nsource ") or_return
	put(out, &at, f.source) or_return
	put(out, &at, "\nevent ") or_return
	put(out, &at, f.event) or_return
	put(out, &at, "\ncursor ") or_return
	put_dec(out, &at, u64(f.position)) or_return
	put(out, &at, "\nlength ") or_return
	put_dec(out, &at, u64(len(f.payload))) or_return
	put(out, &at, "\n") or_return
	if at + len(f.payload) > len(out) {
		return 0, false
	}
	copy(out[at:], f.payload)
	return at + len(f.payload), true
}

// Version 2 frame. It binds the store identity, sink and issue generation.
//
//   noko-delivery 2
//   store HEX32
//   token HEX32
//   instance ID
//   source ID
//   event ID
//   cursor N
//   sink TAG
//   generation N
//   length N
//   PAYLOAD
Frame_Fields_V2 :: struct {
	store:      string,
	sink:       string,
	generation: i64,
	using base: Frame_Fields,
}

frame_write_v2 :: proc "contextless" (out: []u8, f: Frame_Fields_V2) -> (n: int, ok: bool) {
	if !valid_token(f.store) || !valid_token(f.token) || !valid_id(f.sink) || f.generation <= 0 {
		return 0, false
	}
	if !valid_id(f.instance) || !valid_id(f.source) || !valid_id(f.event) || f.position <= 0 || len(f.payload) > PAYLOAD_MAX {
		return 0, false
	}
	at := 0
	put(out, &at, "noko-delivery 2\nstore ") or_return
	put(out, &at, f.store) or_return
	put(out, &at, "\ntoken ") or_return
	put(out, &at, f.token) or_return
	put(out, &at, "\ninstance ") or_return
	put(out, &at, f.instance) or_return
	put(out, &at, "\nsource ") or_return
	put(out, &at, f.source) or_return
	put(out, &at, "\nevent ") or_return
	put(out, &at, f.event) or_return
	put(out, &at, "\ncursor ") or_return
	put_dec(out, &at, u64(f.position)) or_return
	put(out, &at, "\nsink ") or_return
	put(out, &at, f.sink) or_return
	put(out, &at, "\ngeneration ") or_return
	put_dec(out, &at, u64(f.generation)) or_return
	put(out, &at, "\nlength ") or_return
	put_dec(out, &at, u64(len(f.payload))) or_return
	put(out, &at, "\n") or_return
	if at + len(f.payload) > len(out) {
		return 0, false
	}
	copy(out[at:], f.payload)
	return at + len(f.payload), true
}
