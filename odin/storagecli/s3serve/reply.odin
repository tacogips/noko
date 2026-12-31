package s3serve

import storage "../../storage"
import s3xml "../../../vendor/soko/odin/s3xml"
import sigv4 "../../../vendor/soko/odin/sigv4"

// Maximum escaped row and token sizes plus all markup.
XML_CAP :: storage.MAX_PAGE * (6 * (storage.MAX_NAME + storage.ETAG_MAX) + 160) +
           6 * (storage.CURSOR_MAX + 2 * storage.MAX_NAME) + 512

Writer :: struct {
	buf: []u8,
	used: int,
	failed: bool,
}

put :: proc(w: ^Writer, s: string) {
	if len(s) > len(w.buf)-w.used {
		w.failed = true
		return
	}
	w.used += copy(w.buf[w.used:], s)
}

put_num :: proc(w: ^Writer, n: u64) {
	buf: [20]u8
	put(w, sigv4.u64_decimal(n, &buf))
}

put_xml :: proc(w: ^Writer, s: string) {
	for c, i in transmute([]u8)s {
		switch c {
		case '&': put(w, "&amp;")
		case '<': put(w, "&lt;")
		case '>': put(w, "&gt;")
		case '"': put(w, "&quot;")
		case '\'': put(w, "&apos;")
		case: put(w, s[i:i+1])
		}
	}
}

// Return a view of dst. Entry order and cursors were checked against the
// request by storagecli. Soko's response decoder checks the generated shape.
list_xml :: proc(dst: []u8, rf: storage.Request_Frame, rep: storage.Reply) -> ([]u8, bool) {
	w := Writer{buf = dst}
	put(&w, `<ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Name>`)
	put_xml(&w, rf.req.bucket)
	put(&w, "</Name><Prefix>")
	put_xml(&w, rf.req.name)
	put(&w, "</Prefix><MaxKeys>")
	put_num(&w, u64(rf.req.limit))
	put(&w, "</MaxKeys><KeyCount>")
	put_num(&w, u64(len(rep.entries)))
	put(&w, "</KeyCount><IsTruncated>")
	put(&w, "true" if rep.next != "" else "false")
	put(&w, "</IsTruncated>")
	if rep.next != "" {
		put(&w, "<NextContinuationToken>")
		put_xml(&w, rep.next)
		put(&w, "</NextContinuationToken>")
	}
	for row in rep.entries {
		put(&w, "<Contents><Key>")
		put_xml(&w, row.key)
		// The v1 worker reply has no modification time.
		put(&w, "</Key><LastModified></LastModified><ETag>&quot;")
		put_xml(&w, row.etag)
		put(&w, "&quot;</ETag><Size>")
		put_num(&w, row.size)
		put(&w, "</Size></Contents>")
	}
	put(&w, "</ListBucketResult>")
	if w.failed {return nil, false}
	body := dst[:w.used]
	parsed, outcome := s3xml.parse_list_objects_v2(200, string(body))
	defer s3xml.destroy_outcome(&outcome)
	defer s3xml.destroy_list_objects_v2(&parsed)
	if outcome.kind != .Success || len(parsed.contents) != len(rep.entries) ||
	   parsed.name != rf.req.bucket || parsed.prefix != rf.req.name ||
	   parsed.max_keys != u32(rf.req.limit) || parsed.is_truncated != (rep.next != "") {
		return nil, false
	}
	next, has_next := parsed.next_continuation_token.?
	if has_next != parsed.is_truncated || next != rep.next {
		return nil, false
	}
	for row, i in parsed.contents {
		tag := row.etag
		if row.key != rep.entries[i].key || row.size != rep.entries[i].size ||
		   len(tag) < 2 || tag[0] != '"' || tag[len(tag)-1] != '"' ||
		   tag[1:len(tag)-1] != rep.entries[i].etag {
			return nil, false
		}
	}
	return body, true
}

status_line :: proc(status: int) -> string {
	switch status {
	case 200: return "HTTP/1.1 200 OK\r\n"
	case 204: return "HTTP/1.1 204 No Content\r\n"
	case 400: return "HTTP/1.1 400 Bad Request\r\n"
	case 403: return "HTTP/1.1 403 Forbidden\r\n"
	case 404: return "HTTP/1.1 404 Not Found\r\n"
	case 413: return "HTTP/1.1 413 Content Too Large\r\n"
	}
	return "HTTP/1.1 503 Service Unavailable\r\n"
}
