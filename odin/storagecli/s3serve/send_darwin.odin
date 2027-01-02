#+build darwin
package s3serve

import "core:sys/posix"
import "core:mem"
import storage "../../storage"
import cli ".."

Response :: struct {
	mount: ^Mount,
	client: posix.FD,
	deadline: cli.Deadline,
	request: storage.Request_Frame,
	attempted_send: bool,
	input_status: storage.Status,
}

// Once the body is complete, any further bytes fail the connection. A peer
// may half-close its request stream while waiting for the response.
request_live :: proc(x: ^Response) -> storage.Status {
	if st := mount_live(x.mount); st != .Ok {return st}
	if x.input_status == .Ok {
		probe: [1]u8
		n, _, failed := cli.read_some(x.client, probe[:])
		if failed {
			x.input_status = .Unavailable
		} else if n != 0 {
			x.input_status = .Invalid_Input
		}
	}
	return x.input_status
}

exchange_live :: proc(user: rawptr) -> storage.Status {
	return request_live(cast(^Response)user)
}

write :: proc(x: ^Response, buf: []u8) -> bool {
	n := 0
	for n < len(buf) {
		if !ready(x.mount, x.client, cli.POLLOUT, x.deadline) {return false}
		k, failed := cli.write_some(x.client, buf[n:])
		if failed {return false}
		n += k
	}
	return true
}

send :: proc(x: ^Response, code: int, size: u64, etag, content_type: string, body: []u8) -> bool {
	buf: [320]u8
	w := Writer{buf = buf[:]}
	put(&w, status_line(code))
	if code != 204 {
		put(&w, "Content-Length: ")
		put_num(&w, size)
		put(&w, "\r\n")
	}
	if etag != "" {
		put(&w, "ETag: \"")
		put(&w, etag)
		put(&w, "\"\r\n")
	}
	if content_type != "" {
		put(&w, "Content-Type: ")
		put(&w, content_type)
		put(&w, "\r\n")
	}
	put(&w, "Connection: close\r\n\r\n")
	x.attempted_send = true
	return !w.failed && write(x, buf[:w.used]) && write(x, body) &&
		posix.shutdown(x.client, .WR) == .OK
}

refuse :: proc(x: ^Response, code: int) -> storage.Status {
	_ = send(x, code, 0, "", "", nil)
	return x.mount.revoked
}

// Typed worker replies borrow their storage until the synchronous send returns.
send_reply :: proc(user: rawptr, verb: storage.Verb, rep: storage.Reply, _: cli.Deadline) -> cli.Failure {
	x := cast(^Response)user
	code, size := 200, rep.size
	kind, tag := "", rep.etag
	body: []u8
	xml: []u8
	defer delete(xml)
	switch verb {
	case .Put, .Head:
		if !lower_hex(tag) || len(tag) == 0 {
			return cli.lost(verb, true, .Protocol)
		}
		if size > u64(storage.content_cap(x.mount.grant.grant)) {
			return cli.Failure{.Limit, .Ok}
		}
		// HEAD describes the stored object. A PUT reply has an ETag and
		// an empty response body, even for a nonempty uploaded object.
		if verb == .Put {size = 0}
	case .Get:
		body, size, kind = rep.data, u64(len(rep.data)), "application/octet-stream"
	case .Delete:
		code = 204
	case .List:
		err: mem.Allocator_Error
		xml, err = make([]u8, XML_CAP)
		if err != nil {return cli.Failure{.Unavailable, .Ok}}
		ok: bool
		body, ok = list_xml(xml, x.request, rep)
		if !ok {return cli.Failure{.Unavailable, .Ok}}
		size, kind = u64(len(body)), "application/xml"
	}
	if !send(x, code, size, tag, kind, body) {
		return cli.lost(verb, true, .Unavailable)
	}
	return {}
}
