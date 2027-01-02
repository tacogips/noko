// The JSON line and the marked text of one result. Page data never reaches a
// failure.
package connector_web

import "core:crypto"
import "core:encoding/json"
import "core:strings"

@(private)
write_int :: proc(out: ^strings.Builder, v: int) {
	buf: [24]u8
	at := len(buf)
	n := v
	for {
		at -= 1
		buf[at] = u8('0' + n % 10)
		n /= 10
		if n == 0 {break}
	}
	strings.write_bytes(out, buf[at:])
}

@(private)
render_failure :: proc(out: ^strings.Builder, st: Status, http_status: int) {
	strings.write_string(out, "{\"ok\":false,\"status\":\"")
	strings.write_string(out, status_name(st))
	strings.write_byte(out, '"')
	if st == .Http_Status {
		strings.write_string(out, ",\"http_status\":")
		write_int(out, http_status)
	}
	strings.write_string(out, "}\n")
}

@(private)
render_json :: proc(out: ^strings.Builder, r: ^Result) -> Status {
	return render_data(out, r^)
}

@(private)
render_data :: proc(out: ^strings.Builder, value: $T) -> Status {
	data, err := json.marshal(value)
	if err != nil {return .Memory}
	defer delete(data)
	prefix :: "{\"ok\":true,\"data\":"
	suffix :: "}\n"
	if len(out.buf) > max(int) - len(data) - len(prefix) - len(suffix) ||
	   strings.builder_grow(out, len(out.buf) + len(data) + len(prefix) + len(suffix)) != nil {return .Memory}
	strings.write_string(out, prefix)
	strings.write_bytes(out, data)
	strings.write_string(out, suffix)
	return .Ok
}

// The page cannot know the mark, so it cannot end the block.
@(private)
render_text :: proc(out: ^strings.Builder, r: ^Result) {
	random: [8]u8
	crypto.rand_bytes(random[:])
	HEX := "0123456789abcdef"
	mark: [16]u8
	for b, i in random {mark[2 * i], mark[2 * i + 1] = HEX[b >> 4], HEX[b & 15]}
	line :: proc(out: ^strings.Builder, parts: ..string) {
		for p in parts {strings.write_string(out, p)}
		strings.write_byte(out, '\n')
	}
	line(out, "URL: ", r.url)
	line(out, "Fetched: ", r.fetched_at)
	line(out, "Type: ", r.content_type, " (", r.charset, ", ", r.charset_source, ")")
	line(out, "Truncated: ", r.truncated ? "yes" : "no")
	line(out, r.notice)
	line(out, "----- web content ", string(mark[:]), " -----")
	if body, ok := r.body.?; ok {
		line(out, body)
	} else if r.kind == "feed" {
		for record, i in r.records {
			if i > 0 {line(out, "")}
			line(out, record.title)
			line(out, record.url)
			if date, dated := record.published_at.?; dated {line(out, date)}
			line(out, record.text)
		}
	} else {
		if title, titled := r.title.?; titled {
			line(out, "Title: ", title)
			line(out, "")
		}
		line(out, r.text)
	}
	line(out, "----- end web content ", string(mark[:]), " -----")
}
