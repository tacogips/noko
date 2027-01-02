package x

import "core:mem"
import soc "../soceffects"
import "spec"

@(private)
Collect_Projection_Builder :: struct {
	fields: [spec.MAX_PROJECTION_FIELDS]spec.Projection_Field,
	count: int,
}

@(private)
collect_projection_add :: proc(b: ^Collect_Projection_Builder, parent: u16, field: string) -> (u16, bool) {
	if b.count == len(b.fields) {return 0, false}
	b.fields[b.count] = {field = field, parent = parent}
	b.count += 1
	return u16(b.count), true
}

@(private)
collect_projection_tree :: proc(b: ^Collect_Projection_Builder, parent: u16, node: soc.JSON_Node) -> bool {
	if node.kind != .Object || len(node.items) == 0 {return false}
	for key, i in node.keys {
		child := collect_projection_add(b, parent, key) or_return
		value := node.items[i]
		#partial switch value.kind {
		case .Bool: if !value.flag {return false}
		case .Object: if !collect_projection_tree(b, child, value) {return false}
		case: return false
		}
	}
	return true
}

@(private)
collect_project_group :: proc(b: ^Collect_Projection_Builder, parent: u16, key: string, names: []string) -> bool {
	index := collect_projection_add(b, parent, key) or_return
	for name in names {_ = collect_projection_add(b, index, name) or_return}
	return true
}

@(private)
collect_default_post :: proc(b: ^Collect_Projection_Builder, parent: u16, level, depth: int, links, coverage: bool) -> bool {
	for name in ([3]string{"id", "text", "createdAt"}) {_ = collect_projection_add(b, parent, name) or_return}
	if !collect_project_group(b, parent, "author", {"id", "username", "name"}) ||
	   !collect_project_group(b, parent, "media", {"kind", "contentType", "sourceUrl", "previewImageUrl"}) {return false}
	if (level == 0 || level < depth) &&
	   !collect_project_group(b, parent, "references", {"id", "relation"}) {return false}
	if level < depth {
		for name in ([2]string{"quote", "repost"}) {
			index := collect_projection_add(b, parent, name) or_return
			if !collect_default_post(b, index, level+1, depth, links, coverage) {return false}
		}
	}
	if links && !collect_project_group(b, parent, "urlEntities", {"url", "expandedUrl", "displayUrl", "source"}) {return false}
	if coverage {
		_ = collect_projection_add(b, parent, "mediaCoverageComplete") or_return
		_ = collect_projection_add(b, parent, "referenceCoverageComplete") or_return
		return collect_project_group(b, parent, "mediaAvailability", {"mediaKey", "status", "reason"}) &&
		       collect_project_group(b, parent, "referenceAvailability", {"postId", "relation", "status", "reason"})
	}
	return true
}

@(private)
collect_projection :: proc(id: spec.ID, tree: soc.JSON_Node, depth: int, links, coverage: bool, a: mem.Allocator) -> (spec.Projection, bool) {
	b: Collect_Projection_Builder
	if tree.kind == .Object {
		if !collect_projection_tree(&b, 0, tree) {return {}, false}
	} else {
		posts, posts_ok := collect_projection_add(&b, 0, "posts")
		if !posts_ok {return {}, false}
		if !collect_default_post(&b, posts, 0, depth, links, coverage) {return {}, false}
		if id == .search_posts && !collect_project_group(&b, 0, "pageInfo", {"nextToken"}) {return {}, false}
	}
	fields, err := make([]spec.Projection_Field, b.count, a)
	if err != nil {return {}, false}
	copy(fields, b.fields[:b.count])
	p := spec.Projection{fields = fields}
	return p, spec.projection_valid(id, p)
}

@(private)
collect_project_node :: proc(out: ^Buffer, node: soc.JSON_Node, fields: []spec.Projection_Field, parent: u16) {
	if node.kind == .Array {
		put(out, "[")
		for item, i in node.items {
			if out.failed {break}
			if i != 0 {put(out, ",")}
			collect_project_node(out, item, fields, parent)
		}
		put(out, "]")
	} else if node.kind == .Object {
		put(out, "{")
		_ = collect_project_members(out, node, fields, parent, "")
		put(out, "}")
	} else {
		if node.kind != .Null {out.failed = true; return}
		write_node(out, node)
	}
}

@(private)
collect_project_members :: proc(out: ^Buffer, node: soc.JSON_Node, fields: []spec.Projection_Field, parent: u16, id: string) -> bool {
	first := true
	for field, i in fields {
		if out.failed {break}
		if field.parent != parent {continue}
		value, found := soc.json_member(node, field.field)
		if !found {continue}
		if !first {put(out, ",")}
		first = false
		quoted(out, field.field)
		put(out, ":")
		if field.field == "id" && id != "" {
			quoted(out, id)
			continue
		}
		child := false
		for later in fields[i+1:] {
			if later.parent == u16(i+1) {child = true; break}
		}
		if child {collect_project_node(out, value, fields, u16(i+1))}
		else if value.kind == .Object || value.kind == .Array {out.failed = true}
		else if value.kind == .String {collect_signature_quote(out, value.text)}
		else {write_node(out, value)}
	}
	return first
}

@(private)
collect_post :: proc(out: ^Buffer, node: soc.JSON_Node, projection: spec.Projection, id, timestamp, account: string) {
	for field, i in projection.fields {
		if field.parent != 0 || field.field != "posts" {continue}
		put(out, "{")
		if !collect_project_members(out, node, projection.fields, u16(i+1), id) {put(out, ",")}
		put(out, `"_fetched_at":`)
		quoted(out, timestamp)
		put(out, `,"_account_id":`)
		quoted(out, account)
		put(out, "}")
		return
	}
	out.failed = true
}
