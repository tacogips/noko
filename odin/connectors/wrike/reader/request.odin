package wrike_reader

import "core:mem"
import "core:strconv"
import "core:encoding/json"
import req "request"
import spec "../spec"
import wire "../wire"

Filters :: req.Filters
Request :: req.Request
status_valid :: req.status_valid
importance_valid :: req.importance_valid
valid :: req.valid

// Generated path and form options borrow the request and caller-owned arena.
build :: proc(r: Request, cursor: string, page_size: int, allocator: mem.Allocator) -> (path, query, body: string, ok: bool) {
	if !valid(r) || !spec.text(cursor, spec.MAX_CURSOR) || page_size < 0 || page_size > spec.MAX_PAGE_SIZE {
		return "", "", "", false
	}
	resource := spec.get(r.op).resource
	p: wire.Buffer
	p.data.allocator = allocator
	if spec.listing(r.op) {
		#partial switch r.target.kind {
		case .Folder, .Project: wire.put(&p, "/folders/", r.target.id)
		case .Space: wire.put(&p, "/spaces/", r.target.id)
		case .Task: wire.put(&p, "/tasks/", r.target.id)
		case .Account:
		case: return "", "", "", false
		}
		wire.put(&p, "/", resource)
	} else {
		wire.put(&p, "/", resource, "/", r.target.id)
		if r.op == .Attachments_Download {wire.put(&p, "/download")}
	}
	q: wire.Buffer
	q.data.allocator = allocator
	if page_size > 0 {
		number: [12]u8
		wire.pair(&q, "pageSize", strconv.write_int(number[:], i64(page_size), 10))
	}
	if cursor != "" {wire.pair(&q, "nextPageToken", cursor)}
	f := r.filters
	for param in ([?][2]string{{"status", f.status}, {"importance", f.importance}, {"title", f.title},
	                          {"permalink", f.permalink}, {"metadata", f.metadata}, {"createdDate", f.created_date}}) {
		if param[1] != "" {wire.pair(&q, param[0], param[1])}
	}
	if len(f.responsibles) != 0 {
		joined, err := json.marshal(f.responsibles, {}, allocator)
		if err != nil {return "", "", "", false}
		wire.pair(&q, "responsibles", string(joined))
	}
	for param in ([?]struct {key: string, value: Maybe(bool)}{
		{"subTasks", f.sub_tasks}, {"descendants", f.descendants}, {"deleted", f.deleted},
		{"versions", f.versions}, {"withUrls", f.with_urls},
	}) {
		if flag, set := param.value.?; set {wire.pair(&q, param.key, "true" if flag else "false")}
	}
	if f.start != "" || f.end != "" {
		range_input := struct {
			start: string `json:",omitempty"`,
			end: string `json:",omitempty"`,
		}{f.start, f.end}
		encoded, err := json.marshal(range_input, {}, allocator)
		if err != nil {return "", "", "", false}
		wire.pair(&q, "updatedDate", string(encoded))
	}
	return string(p.data[:]), string(q.data[:]), "", !p.failed && !q.failed
}
