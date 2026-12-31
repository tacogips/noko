package x_spec

import "core:strings"

MAX_PROJECTION_FIELDS :: 256
MAX_PROJECTION_DEPTH :: 16
MAX_PROJECTION_PATH :: 4096

// A parent is zero for root children and otherwise the one-based index of
// an earlier node. Both field and response key borrow the input owner.
Projection_Field :: struct {field, alias: string, parent: u16}
Projection :: struct {
	root_alias: string,
	fields: []Projection_Field,
}

@(private)
Projection_Shape :: enum u8 {
	Invalid, Scalar, Author, Lookup_Page, Search_Page, Post, Reference_Post, Final_Post,
	Page_Info, Lookup_Availability, Url, Metrics, Media, Media_Availability, Reference,
	Reference_Availability,
}

@(private)
projection_name :: proc(name: string) -> bool {
	if len(name) == 0 || len(name) > 128 || strings.has_prefix(name, "__") {return false}
	for c, i in transmute([]u8)name {
		if c == '_' || c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' {continue}
		if i == 0 || c < '0' || c > '9' {return false}
	}
	return true
}

@(private)
projection_root :: proc(id: ID) -> Projection_Shape {
	#partial switch id {
	case .account_me: return .Author
	case .posts: return .Lookup_Page
	case .search_posts, .following_timeline: return .Search_Page
	}
	return .Invalid
}

@(private)
projection_child :: proc(parent: Projection_Shape, field: string) -> Projection_Shape {
	#partial switch parent {
	case .Lookup_Page, .Search_Page:
		switch field {
		case "posts": return .Post
		case "pageInfo": return .Page_Info
		case "lookupAvailability": if parent == .Lookup_Page {return .Lookup_Availability}
		}
	case .Post, .Reference_Post, .Final_Post:
		switch field {
		case "id", "text", "createdAt", "promotionStatus", "mediaCoverageComplete", "referenceCoverageComplete":
			return .Scalar
		case "relation": if parent != .Post {return .Scalar}
		case "author": return .Author
		case "urlEntities": return .Url
		case "metrics": return .Metrics
		case "media": return .Media
		case "mediaAvailability": return .Media_Availability
		case "referenceAvailability": return .Reference_Availability
		case "references": if parent != .Final_Post {return .Reference}
		case "referencedPosts": if parent == .Post {return .Reference_Post}
		case "quote", "replyTo", "repost":
			if parent == .Post {return .Reference_Post}
			if parent == .Reference_Post {return .Final_Post}
		}
	case .Author:
		if field == "id" || field == "username" || field == "name" {return .Scalar}
	case .Url:
		switch field {case "url", "expandedUrl", "displayUrl", "source": return .Scalar}
	case .Metrics:
		switch field {
		case "impressionCount", "likeCount", "replyCount", "repostCount", "quoteCount", "bookmarkCount":
			return .Scalar
		}
	case .Media:
		switch field {case "kind", "contentType", "sourceUrl", "previewImageUrl", "localFilePath": return .Scalar}
	case .Media_Availability:
		switch field {case "mediaKey", "status", "reason": return .Scalar}
	case .Reference:
		switch field {case "id", "relation": return .Scalar}
	case .Reference_Availability, .Lookup_Availability:
		switch field {
		case "postId", "status", "reason": return .Scalar
		case "relation": if parent == .Reference_Availability {return .Scalar}
		}
	case .Page_Info:
		switch field {case "resultCount", "nextToken", "previousToken", "newestId", "oldestId": return .Scalar}
	}
	return .Invalid
}

// The tree is the historical read projection. Native flat selections are
// checked separately against the native row fields.
projection_valid :: proc(id: ID, projection: Projection) -> bool {
	row := get(id)
	if row.effect == .Write || row.effect == .Upload {return writer_projection_valid(row, projection)}
	root := projection_root(id)
	if root == .Invalid || len(projection.fields) < 1 || len(projection.fields) > MAX_PROJECTION_FIELDS ||
	   (projection.root_alias != "" && !projection_name(projection.root_alias)) {return false}
	shapes: [MAX_PROJECTION_FIELDS + 1]Projection_Shape
	depths, paths: [MAX_PROJECTION_FIELDS + 1]int
	has_children: [MAX_PROJECTION_FIELDS + 1]bool
	shapes[0] = root
	for node, i in projection.fields {
		parent := int(node.parent)
		if parent > i || !projection_name(node.field) ||
		   (node.alias != "" && !projection_name(node.alias)) {return false}
		key := node.alias if node.alias != "" else node.field
		for prior in projection.fields[:i] {
			if node.parent != prior.parent {continue}
			if node.field == prior.field || key == (prior.alias if prior.alias != "" else prior.field) {return false}
		}
		shape := projection_child(shapes[parent], node.field)
		if shape == .Invalid {return false}
		depth := depths[parent] + 1
		path := paths[parent] + len(node.field) + int(parent != 0)
		if depth > MAX_PROJECTION_DEPTH || path > MAX_PROJECTION_PATH {return false}
		shapes[i+1], depths[i+1], paths[i+1] = shape, depth, path
		has_children[parent] = true
	}
	for _, i in projection.fields {
		if has_children[i+1] != (shapes[i+1] != .Scalar) {return false}
	}
	return true
}

writer_rule_child :: proc(parent, child: string) -> bool {
	switch parent {
	case "rules": return child == "id" || child == "value" || child == "tag"
	case "pageInfo":
		return child == "resultCount" || child == "nextToken" || child == "previousToken" ||
		       child == "newestId" || child == "oldestId"
	case "summary":
		return child == "created" || child == "deleted" || child == "invalid" || child == "notCreated" ||
		       child == "notDeleted" || child == "valid"
	case "errors": return child == "title" || child == "type" || child == "detail" || child == "status"
	}
	return false
}

@(private)
writer_projection_valid :: proc(row: Row, projection: Projection) -> bool {
	if !projection_name(projection.root_alias) || len(projection.fields) == 0 ||
	   len(projection.fields) > MAX_PROJECTION_FIELDS {return false}
	children: [MAX_PROJECTION_FIELDS]bool
	for node, i in projection.fields {
		if !projection_name(node.field) || (node.alias != "" && !projection_name(node.alias)) ||
		   int(node.parent) > i {return false}
		key := node.alias if node.alias != "" else node.field
		for prior in projection.fields[:i] {
			if node.parent == prior.parent &&
			   (node.field == prior.field || key == (prior.alias if prior.alias != "" else prior.field)) {return false}
		}
		if node.parent == 0 {
			allowed := false
			for field in row.fields {if node.field == field {allowed = true; break}}
			if !allowed {return false}
			continue
		}
		parent := projection.fields[node.parent-1]
		if row.id != .update_stream_rules || parent.parent != 0 || !writer_rule_child(parent.field, node.field) {return false}
		children[node.parent-1] = true
	}
	if row.id == .update_stream_rules {
		for node, i in projection.fields {
			if node.parent == 0 && node.field != "sent" && !children[i] {return false}
		}
	}
	return true
}
