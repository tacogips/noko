package x

import "core:strconv"
import soc "../soceffects"
import strict "../../authusers/strictjson"
import "spec"

@(private)
Reader_Includes :: struct {
	raw: soc.JSON_Node,
	users, tweets, media: map[string]soc.JSON_Node,
	memory: map[string]soc.JSON_Node,
}

@(private)
reader_inclusion :: proc(includes: ^Reader_Includes, group, key, id: string) -> soc.JSON_Node {
	if includes == nil || id == "" {return {}}
	switch group {
	case "users": if node, seen := includes.users[id]; seen {return node}
	case "tweets": if node, seen := includes.tweets[id]; seen {return node}
	case "media": if node, seen := includes.media[id]; seen {return node}
	}
	node := find_inclusion(includes.raw, group, key, id)
	if node.kind == .Null && group == "users" {
		if saved, present := includes.memory[id]; present {return saved}
	}
	return node
}

@(private)
Reader_View :: enum u8 {Page, Post, Author, Page_Info, Metric, URL, Media, Reference, Availability}

@(private)
Reader_Project :: struct {
	root: ^spec.Operands,
	fields: []spec.Projection_Field,
	includes: ^Reader_Includes,
	rows, errors: []soc.JSON_Node,
	count: int,
}

@(private)
reader_selected_object :: proc(out: ^Buffer, p: ^Reader_Project, parent: u16,
                                view: Reader_View, data: soc.JSON_Node, relation: string = "") -> bool {
	put(out, "{")
	first := true
	for node, i in p.fields {
		if node.parent != parent {continue}
		if !first {put(out, ",")}
		first = false
		quoted(out, node.alias if node.alias != "" else node.field)
		put(out, ":")
		if !reader_selected_field(out, p, u16(i+1), view, data, node.field, relation) {return false}
	}
	put(out, "}")
	return !out.failed
}

@(private)
reader_scalar :: proc(out: ^Buffer, node: soc.JSON_Node, kind: strict.Kind) -> bool {
	if node.kind != .Null && node.kind != kind {return false}
	if node.kind == .Number {
		read: int
		if _, ok := strconv.parse_u64(node.text, 10, &read); !ok || read != len(node.text) {return false}
	}
	write_node(out, node)
	return !out.failed
}

@(private)
reader_optional_object :: proc(out: ^Buffer, p: ^Reader_Project, parent: u16,
                               view: Reader_View, data: soc.JSON_Node, relation: string = "") -> bool {
	if data.kind == .Null {put(out, "null"); return !out.failed}
	return data.kind == .Object && reader_selected_object(out, p, parent, view, data, relation)
}

@(private)
reader_children :: proc(out: ^Buffer, p: ^Reader_Project, parent: u16,
                         view: Reader_View, array: soc.JSON_Node) -> bool {
	if array.kind != .Null && array.kind != .Array {return false}
	put(out, "[")
	for item, i in array.items {
		if i != 0 {put(out, ",")}
		if item.kind != .Object || !reader_selected_object(out, p, parent, view, item) {return false}
	}
	put(out, "]")
	return !out.failed
}

@(private)
reader_relation :: proc(wire: string) -> string {
	switch wire {
	case "quoted": return "quote"
	case "replied_to": return "replyTo"
	case "retweeted": return "repost"
	}
	return ""
}

@(private)
reader_problem :: proc(errors: []soc.JSON_Node, id: string) -> (string, string) {
	for problem in errors {
		value, _ := member_kind(problem, "resource_id", .String)
		if value.text == "" {value, _ = member_kind(problem, "value", .String)}
		if value.text != id {continue}
		kind, _ := member_kind(problem, "type", .String)
		switch kind.text {
		case "https://api.twitter.com/2/problems/resource-not-found", "https://api.x.com/2/problems/resource-not-found":
			return "missing", "resource-not-found"
		case "https://api.twitter.com/2/problems/not-authorized-for-resource", "https://api.x.com/2/problems/not-authorized-for-resource":
			return "unavailable", "not-authorized-for-resource"
		}
		return "unavailable", "provider-error"
	}
	return "unavailable", "not-returned"
}

@(private)
reader_availability :: proc(out: ^Buffer, p: ^Reader_Project, parent: u16,
                              key, id, relation: string, present: bool) -> bool {
	status, reason := "available", ""
	if !present {status, reason = reader_problem(p.errors, id)}
	keys := [?]string{key, "status", "reason", "relation"}
	items := [?]soc.JSON_Node{{kind = .String, text = id}, {kind = .String, text = status}, {}, {}}
	if reason != "" {items[2] = {kind = .String, text = reason}}
	if relation != "" {items[3] = {kind = .String, text = relation}}
	view := soc.JSON_Node{kind = .Object, keys = keys[:], items = items[:]}
	return reader_selected_object(out, p, parent, .Availability, view)
}

@(private)
reader_media :: proc(out: ^Buffer, p: ^Reader_Project, parent: u16, data: soc.JSON_Node, field: string) -> bool {
	attachments, _ := soc.json_member(data, "attachments")
	keys, _ := soc.json_member(attachments, "media_keys")
	if (attachments.kind != .Null && attachments.kind != .Object) ||
	   (keys.kind != .Null && keys.kind != .Array) {return false}
	complete := true
	emitted := 0
	if field != "mediaCoverageComplete" {put(out, "[")}
	for key in keys.items {
		if key.kind != .String || !spec.clean(key.text, spec.MAX_ID_BYTES) {return false}
		item := reader_inclusion(p.includes, "media", "media_key", key.text)
		found := item.kind == .Object
		complete = complete && found
		if field == "mediaCoverageComplete" || (field == "media" && !found) {continue}
		if emitted > 0 {put(out, ",")}
		emitted += 1
		if field == "media" {
			if !reader_selected_object(out, p, parent, .Media, item) {return false}
		} else if !reader_availability(out, p, parent, "mediaKey", key.text, "", found) {
			return false
		}
	}
	if field == "mediaCoverageComplete" {write_value(out, complete)} else {put(out, "]")}
	return !out.failed
}

@(private)
reader_references :: proc(out: ^Buffer, p: ^Reader_Project, parent: u16, data: soc.JSON_Node, field: string) -> bool {
	refs, _ := soc.json_member(data, "referenced_tweets")
	if refs.kind != .Null && refs.kind != .Array {return false}
	single := field == "quote" || field == "replyTo" || field == "repost"
	coverage := field == "referenceCoverageComplete"
	if !single && !coverage {put(out, "[")}
	complete := true
	emitted := 0
	for item in refs.items {
		id, has_id := member_kind(item, "id", .String)
		kind, has_kind := member_kind(item, "type", .String)
		if !has_id || !has_kind || !spec.digits(id.text, 19) {return false}
		relation := reader_relation(kind.text)
		if relation == "" {return false}
		if single && relation != field {continue}
		post := reader_inclusion(p.includes, "tweets", "id", id.text)
		found := post.kind == .Object
		if single {return reader_optional_object(out, p, parent, .Post, post, relation)}
		complete = complete && found
		if coverage || (field == "referencedPosts" && !found) {continue}
		if emitted > 0 {put(out, ",")}
		emitted += 1
		switch field {
		case "references":
			if !reader_selected_object(out, p, parent, .Reference, item, relation) {return false}
		case "referencedPosts":
			if !reader_selected_object(out, p, parent, .Post, post, relation) {return false}
		case "referenceAvailability":
			if !reader_availability(out, p, parent, "postId", id.text, relation, found) {return false}
		}
	}
	switch {
	case coverage: write_value(out, complete)
	case single: put(out, "null")
	case: put(out, "]")
	}
	return !out.failed
}

@(private)
reader_lookup_status :: proc(out: ^Buffer, p: ^Reader_Project, parent: u16) -> bool {
	ids, _ := spec.value(p.root, "ids").([]string)
	put(out, "[")
	for id, i in ids {
		if i != 0 {put(out, ",")}
		found := false
		for post in p.rows {
			node, _ := soc.json_member(post, "id")
			if node.text == id {found = true; break}
		}
		if !reader_availability(out, p, parent, "postId", id, "", found) {return false}
	}
	put(out, "]")
	return !out.failed
}

@(private)
reader_selected_field :: proc(out: ^Buffer, p: ^Reader_Project, parent: u16, view: Reader_View,
                               data: soc.JSON_Node, field, relation: string) -> bool {
	key := field
	kind := strict.Kind.String
	switch view {
	case .Page:
		switch field {
		case "posts":
			return reader_children(out, p, parent, .Post, {kind = .Array, items = p.rows})
		case "pageInfo": return reader_selected_object(out, p, parent, .Page_Info, data)
		case "lookupAvailability": return reader_lookup_status(out, p, parent)
		}
		return false
	case .Page_Info:
		switch field {
		case "resultCount": write_value(out, u64(p.count)); return !out.failed
		case "nextToken": key = "next_token"
		case "previousToken": key = "previous_token"
		case "newestId": key = "newest_id"
		case "oldestId": key = "oldest_id"
		}
	case .Post:
		switch field {
		case "createdAt": key = "created_at"
		case "promotionStatus": quoted(out, promotion(data)); return !out.failed
		case "relation": quoted(out, relation); return !out.failed
		case "metrics":
			node, _ := soc.json_member(data, "public_metrics")
			return reader_optional_object(out, p, parent, .Metric, node)
		case "author":
			id, _ := member_kind(data, "author_id", .String)
			if raw, present := soc.json_member(data, "author_id"); present && raw.kind != .Null &&
			   (id.kind != .String || !spec.digits(id.text, 19)) {return false}
			node := reader_inclusion(p.includes, "users", "id", id.text)
			return reader_optional_object(out, p, parent, .Author, node)
		case "urlEntities":
			e, _ := soc.json_member(data, "entities")
			if e.kind != .Object && e.kind != .Null {return false}
			urls, _ := soc.json_member(e, "urls")
			return reader_children(out, p, parent, .URL, urls)
		case "media", "mediaAvailability", "mediaCoverageComplete":
			return reader_media(out, p, parent, data, field)
		case "references", "referencedPosts", "quote", "replyTo", "repost", "referenceCoverageComplete", "referenceAvailability":
			return reader_references(out, p, parent, data, field)
		}
	case .Metric:
		kind = .Number
		switch field {
		case "likeCount": key = "like_count"
		case "replyCount": key = "reply_count"
		case "repostCount": key = "retweet_count"
		case "quoteCount": key = "quote_count"
		case "bookmarkCount": key = "bookmark_count"
		case "impressionCount": key = "impression_count"
		}
	case .URL:
		switch field {
		case "expandedUrl": key = "expanded_url"
		case "displayUrl": key = "display_url"
		case "source": put(out, "\"text\""); return !out.failed
		}
	case .Media:
		switch field {
		case "kind": key = "type"
		case "previewImageUrl": key = "preview_image_url"
		case "localFilePath": put(out, "null"); return !out.failed
		case "contentType", "sourceUrl":
			url, _ := soc.json_member(data, "url")
			media_type, _ := member_kind(data, "type", .String)
			if media_type.text == "photo" {
				if field == "sourceUrl" {return reader_scalar(out, url, .String)}
				put(out, "null")
				return !out.failed
			}
			variants, _ := soc.json_member(data, "variants")
			if variants.kind != .Null && variants.kind != .Array {return false}
			best_rate: u64
			best_url := soc.JSON_Node{}
			for variant in variants.items {
				content_type, _ := member_kind(variant, "content_type", .String)
				candidate, has_url := member_kind(variant, "url", .String)
				if content_type.text != "video/mp4" || !has_url || candidate.text == "" {continue}
				rate_node, has_rate := soc.json_member(variant, "bit_rate")
				rate, ok := strconv.parse_u64(rate_node.text, 10)
				if has_rate && (rate_node.kind != .Number || !ok) {return false}
				if best_url.kind == .Null || rate > best_rate {best_rate, best_url = rate, candidate}
			}
			if field == "contentType" && best_url.kind != .Null {quoted(out, "video/mp4"); return !out.failed}
			return reader_scalar(out, best_url, .String)
		}
	case .Reference:
		if field == "relation" {quoted(out, relation); return !out.failed}
	case .Author, .Availability:
	}
	value, _ := soc.json_member(data, key)
	return reader_scalar(out, value, kind)
}

@(private)
reader_project_tree :: proc(out: ^Buffer, o: ^spec.Operands, data, meta: soc.JSON_Node, rows, errors: []soc.JSON_Node,
                              includes: ^Reader_Includes, count: int) -> bool {
	p := Reader_Project{o, o.projection.fields, includes, rows, errors, count}
	key := o.projection.root_alias
	if key == "" {key = spec.get(o.id).root}
	put(out, "{\"data\":{")
	quoted(out, key)
	put(out, ":")
	if o.id == .account_me {
		if !reader_selected_object(out, &p, 0, .Author, data) {return false}
	} else if !reader_selected_object(out, &p, 0, .Page, meta) {return false}
	put(out, "}}")
	return !out.failed
}
