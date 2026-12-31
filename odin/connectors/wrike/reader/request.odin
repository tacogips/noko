package wrike_reader

import "core:mem"
import "core:strconv"
import "core:encoding/json"
import spec "../spec"
import wire "../wire"

Filters :: struct {
	status, importance, title: string,
	responsibles: []string,
	sub_tasks, descendants, deleted, versions, with_urls: Maybe(bool),
	permalink, metadata, start, end, created_date: string,
}

Request :: struct {
	op: spec.ID,
	target: spec.Target,
	page_size: int,
	cursor, destination: string,
	filters: Filters,
}

status_valid :: proc "contextless" (s: string) -> bool {
	return s == "Active" || s == "Completed" || s == "Deferred" || s == "Cancelled"
}

importance_valid :: proc "contextless" (s: string) -> bool {return s == "High" || s == "Normal" || s == "Low"}

valid :: proc(r: Request) -> bool {
	if spec.get(r.op).role != .Reader || !spec.valid_target(r.op, r.target.kind) || !spec.identifier(r.target.id) ||
	   (r.destination != "") != (r.op == .Attachments_Download) ||
	   !spec.text(r.cursor, spec.MAX_CURSOR) {return false}
	if r.op == .Tasks_List {
		if r.page_size < 0 || r.page_size > spec.MAX_PAGE_SIZE {return false}
	} else if r.page_size != 0 || r.cursor != "" {return false}
	f := r.filters
	if f.status != "" && !status_valid(f.status) || f.importance != "" && !importance_valid(f.importance) {
		return false
	}
	for s in ([?]string{f.title, f.permalink, f.metadata, f.start, f.end, f.created_date}) {
		if !spec.text(s, spec.MAX_CURSOR) {return false}
	}
	if len(f.responsibles) > spec.MAX_PAGE_SIZE {return false}
	for id in f.responsibles {if !spec.identifier(id) {return false}}
	task := f.status != "" || f.importance != "" || f.title != "" || len(f.responsibles) != 0 || f.sub_tasks != nil
	folder := f.permalink != "" || f.metadata != "" || f.deleted != nil
	attachment := f.versions != nil || f.with_urls != nil || f.created_date != ""
	ranged := f.start != "" || f.end != "" || f.descendants != nil
	return (!task || r.op == .Tasks_List) && (!folder || r.op == .Folders_List) &&
	       (!attachment || r.op == .Attachments_List) &&
	       (!ranged || r.op == .Tasks_List || r.op == .Folders_List)
}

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
