package documentocr_reader

import "core:mem"
import "core:strconv"
import "core:strings"
import "../codec"
import "../spec"
import "../../transport"

Parameters :: struct {
	body: codec.Node,
	start: string,
	size, default_size: int,
}

// The body for listDocuments admits only discovery-defined typed fields.
parameters :: proc(s: spec.Selection, max_count: u64, a: mem.Allocator) -> (out: Parameters, ok: bool) {
	p := Parameters{start = s.page_token, size = s.page_size}
	if s.body != "" {
		if s.id != .Documents_List {return {}, false}
		p.body = codec.parse(s.body, a) or_return
		if !codec.only(p.body, {"pageToken", "pageSize", "skip", "returnTotalSize", "filter"}) {return {}, false}
		for key, i in p.body.keys {
			item := p.body.items[i]
			switch key {
			case "pageToken":
				if s.all_pages || p.start != "" || item.kind != .String || !spec.cursor_valid(item.text) {return {}, false}
				p.start = item.text
			case "pageSize":
				if p.size != 0 {return {}, false}
				n := codec.natural(p.body, key) or_return
				if n == 0 || n > min(max_count, 100) {return {}, false}
				p.size = int(n)
			case "skip":
				n := codec.natural(p.body, key) or_return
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

@(private)
request :: proc(path: string, post: bool, p: Parameters, cursor: string, a: mem.Allocator) -> (endpoint, body: string, ok: bool) {
	b := codec.open(spec.MAX_JSON, a)
	digits: [24]u8
	size := strconv.write_int(digits[:], i64(p.size), 10)
	if !post {
		codec.write(&b, path)
		if p.size > 0 {codec.write(&b, "?pageSize=", size)}
		if cursor != "" {
			codec.write(&b, "&pageToken=" if p.size > 0 else "?pageToken=")
			codec.encoded(&b, cursor)
		}
		endpoint = codec.value(&b) or_return
		return endpoint, "", true
	}
	codec.write(&b, "{")
	has_field := p.size > 0
	if has_field {codec.write(&b, "\"pageSize\":", size)}
	for name, i in p.body.keys {
		if name == "pageToken" || name == "pageSize" {continue}
		if has_field {codec.write(&b, ",")}
		has_field = true
		codec.quote(&b, name)
		codec.write(&b, ":")
		codec.emit(&b, p.body.items[i], a)
	}
	if cursor != "" {
		if has_field {codec.write(&b, ",")}
		codec.write(&b, "\"pageToken\":")
		codec.quote(&b, cursor)
	}
	codec.write(&b, "}")
	body = codec.value(&b) or_return
	return path, body, true
}

// Output borrows the caller's arena. Complete pages are published as an array
// for --all-pages, preserving each response's non-cursor fields.
execute :: proc(c: ^codec.Connection, s: spec.Selection, cap, count: u64, allocator: mem.Allocator) -> (out: string, ok: bool) {
	row := spec.get(s.id)
	if row.role != .Reader || !codec.host_matches(c, s.location) ||
	   s.page_limit < 1 || s.page_limit > spec.MAX_PAGES || cap == 0 || cap > spec.MAX_JSON {return "", false}
	path := codec.path(s, allocator) or_return
	params: Parameters
	if s.id != .Operation_Get {params = parameters(s, count, allocator) or_return}
	next := params.start
	pager: transport.Pager
	transport.pager_open(&pager, s.page_limit, cap)
	defer transport.pager_close(&pager)
	if !transport.pager_seed(&pager, next) {return "", false}
	aggregate := codec.open(int(cap), allocator)
	if s.all_pages {codec.write(&aggregate, "[")}
	for i in 0..<s.page_limit {
		work: codec.Scratch
		if !codec.scratch_open(&work, 64*mem.Megabyte) {return "", false}
		defer codec.scratch_close(&work)
		a := codec.scratch_allocator(&work)
		endpoint, body := path, ""
		if s.id != .Operation_Get {endpoint, body = request(path, row.post, params, next, a) or_return}
		response, fail := codec.send(c, endpoint, body, row.post, cap, a)
		defer transport.response_destroy(&response)
		if fail.code != .None || response.status != 200 || !codec.live(c) {return "", false}
		root := codec.parse(string(response.body), a) or_return
		if root.kind != .Object {return "", false}
		if s.id == .Operation_Get {
			name := codec.text(root, "name") or_return
			if name != path[len(spec.version_text(s.version))+2:] {return "", false}
			// Standalone operation lookup projects state only. Batch results
			// are consumed through the originating intent and Storage grant.
			done, has_done := codec.member(root, "done")
			fault, has_fault := codec.member(root, "error")
			answer, has_answer := codec.member(root, "response")
			if has_done && done.kind != .Bool ||
			   has_fault && (fault.kind != .Object || !done.flag) ||
			   has_answer && (answer.kind != .Object || !done.flag) ||
			   has_fault && has_answer || done.flag && !has_fault && !has_answer {return "", false}
			codec.write(&aggregate, "{\"name\":")
			codec.quote(&aggregate, name)
			codec.write(&aggregate, ",\"state\":")
			codec.quote(&aggregate, "failed" if has_fault else "succeeded" if done.flag else "pending")
			codec.write(&aggregate, "}")
			break
		}
		key := "processors" if s.id == .Processors_List else "documentMetadata"
		if items, found := codec.member(root, key); found {
			if items.kind != .Array || len(items.items) > (params.size if params.size > 0 else params.default_size) {return "", false}
			if s.id == .Processors_List {
				prefix := path[len(spec.version_text(s.version))+2:]
				for item in items.items {
					name := codec.text(item, "name") or_return
					if !strings.has_prefix(name, prefix) || len(name) <= len(prefix) ||
					   name[len(prefix)] != '/' || !spec.segment(name[len(prefix)+1:]) {return "", false}
				}
			}
		}
		cursor := codec.cursor(root) or_return
		if !s.all_pages {
			codec.emit(&aggregate, root, a)
			break
		}
		step := transport.pager_advance(&pager, cursor, u64(len(response.body)))
		if step != .More && step != .Done {return "", false}
		if i != 0 {codec.write(&aggregate, ",")}
		codec.emit(&aggregate, root, a)
		if aggregate.failed {return "", false}
		if step == .Done {break}
		next = strings.clone(cursor, allocator) or_else ""
		if next == "" {return "", false}
	}
	if s.all_pages {codec.write(&aggregate, "]")}
	codec.write(&aggregate, "\n")
	data := codec.value(&aggregate) or_return
	return data, codec.live(c) && codec.clean(c, data, allocator)
}
