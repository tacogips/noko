package connector_web

import "core:strconv"
import "core:strings"
import collection "../webcollect"

@(private)
COLLECT_WIRE :: 4096

@(private)
collect_quote :: proc(w: ^Writer_Buf, text: string) {
	// Only grammar-checked URLs and identifiers or compile-time literals.
	put(w, "\"")
	put(w, text)
	put(w, "\"")
}

@(private)
collect_uint :: proc(w: ^Writer_Buf, n: i64) {
	digits: [32]u8
	put(w, strconv.write_int(digits[:], n, 10))
}

@(private)
collect_render :: proc(w: ^Writer_Buf, c: Command, s: ^collection.State) {
	put(w, `{"ok":true,"untrusted":true,"notice":`)
	collect_quote(w, NOTICE)
	put(w, `,"key":`)
	collect_quote(w, c.key)
	put(w, `,"source":`)
	collect_quote(w, c.url)
	put(w, `,"revision":`)
	collect_uint(w, i64(s.revision))
	put(w, `,"phase":`)
	switch s.phase {
	case .Ready: collect_quote(w, "ready")
	case .Complete: collect_quote(w, "complete")
	case .Failed: collect_quote(w, "failed")
	case .Stopped: collect_quote(w, "stopped")
	case .Invalid: w.over = true
	}
	put(w, `,"pages":`)
	collect_uint(w, i64(s.pages))
	put(w, `,"reservedRequests":`)
	collect_uint(w, i64(s.requests))
	put(w, `,"decodedBytes":`)
	collect_uint(w, i64(s.decoded))
	put(w, `,"count":`)
	collect_uint(w, i64(s.count))
	put(w, `,"items":[`)
	for &item, i in s.items[:s.count] {
		if i != 0 {put(w, ",")}
		put(w, `{"index":`)
		collect_uint(w, i64(i))
		put(w, `,"id":`)
		collect_quote(w, collection.url_text(&item))
		put(w, `,"version":"web-index-v1"}`)
	}
	put(w, "]}\n")
}

@(private)
collect_publish :: proc(out: ^strings.Builder, text: string) -> Status {
	old_len := len(out.buf)
	if old_len > max(int) - len(text) || reserve(&out.buf, old_len + len(text)) != nil {return .Memory}
	n, err := strings.write_string(out, text)
	if err != nil || n != len(text) {
		resize(&out.buf, old_len)
		return .Memory
	}
	return .Ok
}
