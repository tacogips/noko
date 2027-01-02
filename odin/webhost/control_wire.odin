// The private control frames
// (docs/migration/noko-environment-live-control.md, "Authority and ownership").
// A frame is a big-endian u16 payload length and that exact payload. One request
// and one reply per connection. Pure codec without IO.
package webhost

import "../envlive"
import ins "../instances"
import lw "../localweb"

CONTROL_MAX :: 4096
@(private)
CONTROL_VERSION :: 1

Control_Code :: enum u8 {
	Ok,
	Bad_Request,
	Profile_Mismatch,
	Unconfigured,
	Revoked,
	Not_Found,
	Stale,
	Binding_Changed,
	Conflict,
	Invalid_Data,
	Exhausted,
	Capacity,
	Busy,
	Unsafe_Store,
	Corrupt_Store,
	Unsupported,
	Resource,
	Store_IO,
	Stopping,
}

@(private)
Control_Request :: struct {
	verb:              envlive.Verb,
	profile, identity: string, // borrow the frame
}

// identity borrows the reply frame. generation and names exist only with Ok.
Control_Reply :: struct {
	code:       Control_Code,
	generation: u64,
	identity:   string,
	names:      envlive.Names,
}

@(private)
Cursor :: struct {
	data: []u8,
	at:   int,
	bad:  bool,
}

@(private)
put_byte :: proc(c: ^Cursor, value: u8) {
	if c.bad || c.at >= len(c.data) {
		c.bad = true
		return
	}
	c.data[c.at] = value
	c.at += 1
}

@(private)
put_text :: proc(c: ^Cursor, text: string) {
	if len(text) > 255 {
		c.bad = true
		return
	}
	put_byte(c, u8(len(text)))
	for i in 0 ..< len(text) {put_byte(c, text[i])}
}

@(private)
take_byte :: proc(c: ^Cursor) -> u8 {
	if c.bad || c.at >= len(c.data) {
		c.bad = true
		return 0
	}
	value := c.data[c.at]
	c.at += 1
	return value
}

@(private)
take_text :: proc(c: ^Cursor) -> string {
	n := int(take_byte(c))
	left: int = len(c.data) - c.at
	if c.bad || n > left {
		c.bad = true
		return ""
	}
	text := string(c.data[c.at:c.at + n])
	c.at += n
	return text
}

// Write the length prefix over a finished payload.
@(private)
seal :: proc(c: ^Cursor) -> (int, bool) {
	if c.bad || c.at < 2 || c.at > CONTROL_MAX {return 0, false}
	length := c.at - 2
	c.data[0] = u8(length >> 8)
	c.data[1] = u8(length & 255)
	return c.at, true
}

// The payload of an exact frame. Partial and trailing bytes are refused.
@(private)
unframe :: proc(frame: []u8) -> (Cursor, bool) {
	if len(frame) < 2 || len(frame) > CONTROL_MAX {return {}, false}
	length := int(frame[0]) << 8 | int(frame[1])
	if length != len(frame) - 2 {return {}, false}
	return Cursor{data = frame[2:]}, true
}

@(private)
control_request_ok :: proc(request: Control_Request) -> bool {
	return lw.profile_valid(request.profile) && ins.public_id(request.profile) && ins.public_id(request.identity)
}

@(private)
encode_request :: proc(buf: []u8, request: Control_Request) -> (int, bool) {
	if !control_request_ok(request) {return 0, false}
	c := Cursor{data = buf, at = 2}
	put_byte(&c, CONTROL_VERSION)
	put_byte(&c, u8(request.verb))
	put_text(&c, request.profile)
	put_text(&c, request.identity)
	return seal(&c)
}

@(private)
decode_request :: proc(frame: []u8) -> (request: Control_Request, ok: bool) {
	c := unframe(frame) or_return
	if take_byte(&c) != CONTROL_VERSION {return {}, false}
	verb := take_byte(&c)
	if verb > u8(max(envlive.Verb)) {return {}, false}
	request.verb = envlive.Verb(verb)
	request.profile = take_text(&c)
	request.identity = take_text(&c)
	if c.bad || c.at != len(c.data) || !control_request_ok(request) {return {}, false}
	return request, true
}

@(private)
encode_reply :: proc(buf: []u8, reply: Control_Reply) -> (int, bool) {
	c := Cursor{data = buf, at = 2}
	put_byte(&c, CONTROL_VERSION)
	put_byte(&c, u8(reply.code))
	if reply.code == .Ok {
		for i in 0 ..< 8 {put_byte(&c, u8(reply.generation >> uint(56 - 8 * i)))}
		put_text(&c, reply.identity)
		names := reply.names
		if !envlive.names_ok(names) {return 0, false}
		put_byte(&c, names.count)
		for i in 0 ..< int(names.count) {put_text(&c, envlive.name_string(&names.items[i]))}
	}
	return seal(&c)
}

@(private)
decode_reply :: proc(frame: []u8) -> (reply: Control_Reply, ok: bool) {
	c := unframe(frame) or_return
	if take_byte(&c) != CONTROL_VERSION {return {}, false}
	code := take_byte(&c)
	if code > u8(max(Control_Code)) {return {}, false}
	reply.code = Control_Code(code)
	if reply.code == .Ok {
		for _ in 0 ..< 8 {reply.generation = reply.generation << 8 | u64(take_byte(&c))}
		reply.identity = take_text(&c)
		if !ins.public_id(reply.identity) {return {}, false}
		count := int(take_byte(&c))
		if count > envlive.NAMES_MAX {return {}, false}
		for _ in 0 ..< count {
			if !envlive.names_add(&reply.names, take_text(&c)) {return {}, false}
		}
		if !envlive.names_ok(reply.names) {return {}, false}
	}
	if c.bad || c.at != len(c.data) {return {}, false}
	return reply, true
}
