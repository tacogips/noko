package x

import soc "../soceffects"

@(private)
page_info :: proc(out: ^Buffer, meta: soc.JSON_Node, count: int) {
	put(out, "{\"resultCount\":")
	write_value(out, u64(count))
	for names in ([?][2]string{{"next_token","nextToken"},{"previous_token","previousToken"},
	                           {"newest_id","newestId"},{"oldest_id","oldestId"}}) {
		node, ok := member_kind(meta, names[0], .String)
		put(out, ",")
		quoted(out, names[1])
		put(out, ":")
		if !ok {node = {}}
		write_node(out, node)
	}
	put(out, "}")
}

@(private)
metric_object :: proc(out: ^Buffer, data: soc.JSON_Node, user: bool) -> bool {
	if data.kind == .Null {put(out, "null"); return true}
	if data.kind != .Object {return false}
	names := [][2]string{{"retweet_count", "repostCount"}, {"reply_count", "replyCount"},
		{"like_count", "likeCount"}, {"quote_count", "quoteCount"}, {"bookmark_count", "bookmarkCount"}, {"impression_count", "impressionCount"}}
	if user {names = {{ "followers_count", "followers"}, {"following_count", "following"},
		{"tweet_count", "posts"}, {"listed_count", "listed"}}}
	put(out, "{")
	for pair, i in names {
		node, _ := soc.json_member(data, pair[0])
		if node.kind != .Null && node.kind != .Number {return false}
		if i != 0 {put(out, ",")}
		quoted(out, pair[1])
		put(out, ":")
		write_node(out, node)
	}
	put(out, "}")
	return !out.failed
}

@(private)
author_field :: proc(out: ^Buffer, data: soc.JSON_Node, field: string) -> bool {
	key := field
	switch field {
	case "createdAt": key = "created_at"
	case "profileImageUrl": key = "profile_image_url"
	case "metrics":
		metrics, _ := soc.json_member(data, "public_metrics")
		return metric_object(out, metrics, true)
	}
	value, _ := soc.json_member(data, key)
	if value.kind != .Null && value.kind != (.Bool if field == "verified" else .String) {return false}
	write_node(out, value)
	return !out.failed
}

@(private)
projection_fields :: proc(out: ^Buffer, data: soc.JSON_Node, mapping: [][2]string) -> bool {
	if data.kind != .Object {return false}
	put(out, "{")
	for pair, i in mapping {
		if i != 0 {put(out, ",")}
		quoted(out, pair[1])
		put(out, ":")
		item, _ := soc.json_member(data, pair[0])
		if item.kind == .Object || item.kind == .Array {return false}
		write_node(out, item)
	}
	put(out, "}")
	return !out.failed
}

@(private)
find_inclusion :: proc(includes: soc.JSON_Node, name, id_field, id: string) -> soc.JSON_Node {
	list, _ := soc.json_member(includes, name)
	if list.kind != .Array {return {}}
	for item in list.items {
		value, present := member_kind(item, id_field, .String)
		if present && value.text == id {return item}
	}
	return {}
}

@(private)
post_field :: proc(out: ^Buffer, data, includes: soc.JSON_Node, field: string, merged: ^Reader_Includes = nil) -> bool {
	key := field
	switch field {
	case "authorId": key = "author_id"
	case "createdAt": key = "created_at"
	case "promotionStatus":
		quoted(out, promotion(data))
		return !out.failed
	case "availability":
		put(out, "\"available\"")
		return !out.failed
	case "metrics":
		metrics, _ := soc.json_member(data, "public_metrics")
		return metric_object(out, metrics, false)
	case "author":
		id, _ := member_kind(data, "author_id", .String)
		author := reader_inclusion(merged, "users", "id", id.text) if merged != nil else find_inclusion(includes, "users", "id", id.text)
		if author.kind == .Null {put(out, "null"); return true}
		return projection_fields(out, author, {{"id","id"},{"username","username"},{"name","name"}})
	case "urls", "references", "media":
		values: soc.JSON_Node
		fields: [][2]string
		switch field {
		case "urls":
			entities, _ := soc.json_member(data, "entities")
			values, _ = soc.json_member(entities, "urls")
			fields = {{"url","url"},{"expanded_url","expandedUrl"},{"display_url","displayUrl"}}
		case "references":
			values, _ = soc.json_member(data, "referenced_tweets")
			fields = {{"id","id"},{"type","type"}}
		case "media":
			attachments, _ := soc.json_member(data, "attachments")
			values, _ = soc.json_member(attachments, "media_keys")
			fields = {{"media_key","mediaKey"},{"type","type"},{"url","url"},{"preview_image_url","previewImageUrl"},
				{"alt_text","altText"},{"width","width"},{"height","height"},{"duration_ms","durationMs"}}
		}
		if values.kind != .Null && values.kind != .Array {return false}
		put(out, "[")
		for item, i in values.items {
			node := item
			if i != 0 {put(out, ",")}
			if field == "media" {
				if item.kind != .String {return false}
				node = reader_inclusion(merged, "media", "media_key", item.text) if merged != nil else find_inclusion(includes, "media", "media_key", item.text)
				if node.kind == .Null {put(out, "null"); continue}
			}
			if !projection_fields(out, node, fields) {return false}
		}
		put(out, "]")
		return !out.failed
	}
	value, _ := soc.json_member(data, key)
	if value.kind != .Null && value.kind != .String {return false}
	write_node(out, value)
	return !out.failed
}

@(private)
project_item :: proc(out: ^Buffer, data, includes: soc.JSON_Node, fields: []string, author: bool, merged: ^Reader_Includes = nil) -> bool {
	put(out, "{")
	for field, i in fields {
		if i != 0 {put(out, ",")}
		quoted(out, field)
		put(out, ":")
		if author {
			if !author_field(out, data, field) {return false}
		} else if !post_field(out, data, includes, field, merged) {return false}
	}
	put(out, "}")
	return !out.failed
}
