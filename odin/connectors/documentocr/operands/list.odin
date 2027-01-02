package documentocr_operands

import "core:mem"
import "../spec"

Parameters :: struct {
	body: Node,
	start: string,
	size, default_size: int,
}

// The body for listDocuments admits only discovery-defined typed fields.
parameters :: proc(s: spec.Selection, max_count: u64, a: mem.Allocator) -> (out: Parameters, ok: bool) {
	p := Parameters{start = s.page_token, size = s.page_size}
	if s.body != "" {
		if s.id != .Documents_List {return {}, false}
		p.body = parse(s.body, a) or_return
		if !only(p.body, {"pageToken", "pageSize", "skip", "returnTotalSize", "filter"}) {return {}, false}
		for key, i in p.body.keys {
			item := p.body.items[i]
			switch key {
			case "pageToken":
				if s.all_pages || p.start != "" || item.kind != .String || !spec.cursor_valid(item.text) {return {}, false}
				p.start = item.text
			case "pageSize":
				if p.size != 0 {return {}, false}
				n := natural(p.body, key) or_return
				if n == 0 || n > min(max_count, 100) {return {}, false}
				p.size = int(n)
			case "skip":
				n := natural(p.body, key) or_return
				if n > 2147483647 {return {}, false}
			case "returnTotalSize":
				if item.kind != .Bool {return {}, false}
			case "filter":
				if item.kind != .String || len(item.text) > 4096 {return {}, false}
			}
		}
	}
	p.default_size = 20 if s.id == .Documents_List else 50
	if p.size == 0 && max_count < u64(p.default_size) {p.size = int(max_count)}
	if max_count == 0 || u64(p.size) > max_count {return {}, false}
	return p, true
}
