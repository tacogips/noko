#+build darwin
package webhost

// Transport of the local instance writes. webhost retains one bounded body,
// validates it and passes an owned typed request to the composed callback. It
// decides nothing about instances and imports no execution package.

import lw "../localweb"
import wa "../webactions"

// request is valid only during the call. out holds wa.REPLY_BYTES and the
// returned body borrows it.
Write_Proc :: #type proc(user: rawptr, request: ^wa.Request, out: []u8) -> (status: int, body: string)

// Borrowed until serve returns. The zero value grants no write authority. stop
// drains every owned execution before the host is torn down.
Writes :: struct {
	user:   rawptr,
	handle: Write_Proc,
	stop:   proc(user: rawptr),
}

// Refine an admitted unknown API POST. True when the connection is finished.
@(private)
select_write :: proc(host: ^Host, c: ^Connection, head: ^Head, gate: lw.Gate, scratch: []u8) -> bool {
	joined, canonical, ok := lw.write_path(head.target, scratch)
	if !ok {return false}
	if _, matched := wa.match_path(joined); !matched {return false}
	if !canonical {
		respond(c, gate_reply(400, `{"error":"invalid_path"}`))
		return true
	}
	if reject := lw.admit_write(gate, head.headers[:head.count], host.profile); reject != .None {
		refuse(c, reject)
		return true
	}
	if !host_mounts(host).instance_writes {
		respond(c, gate_reply(403, `{"error":"writes_disabled"}`))
		return true
	}
	// A canonical target is the joined path, so the route borrows the retained head.
	c.route, c.write = wa.match_path(head.target[1:])
	c.body = make([dynamic]u8, 0, 0, host.allocator)
	return false
}

// The publication this process wrote must still be the live one.
@(private)
publication_live :: proc(state: i32, record: []u8) -> bool {
	buf: [lw.RECORD_BUF + 1]u8
	n, found := read_private(state, STATE_NAME, buf[:])
	return found == .Safe && string(buf[:n]) == string(record)
}

@(private)
dispatch_write :: proc(host: ^Host, c: ^Connection) {
	request, why := wa.parse(c.route, c.body[:])
	switch why {
	case .None:
	case .Invalid_Body:
		respond(c, gate_reply(400, `{"error":"invalid_request_body"}`))
		return
	case .Invalid_Id:
		respond(c, gate_reply(400, `{"error":"invalid_id"}`))
		return
	}
	if !publication_live(host.state, host.record) {
		respond(c, gate_reply(503, `{"error":"unavailable"}`))
		return
	}
	out: [wa.REPLY_BYTES]u8
	status, body := host.writes.handle(host.writes.user, &request, out[:])
	respond(c, gate_reply(status, body))
}
