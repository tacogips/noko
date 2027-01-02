package wrike_request

import spec "../../spec"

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
