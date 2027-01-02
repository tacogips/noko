package x

import "core:mem"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:unicode"
import "core:unicode/utf8"
import soc "../soceffects"

@(private)
Digest_Topic :: struct {
	json, reply: string,
	views: f64,
	ordinal, sources, invalid: int,
}

@(private)
digest_f64 :: proc(b: ^Buffer, key: string, value: f64) {
	buf: [64]u8
	text, ok := strconv.write_float(buf[:], value, 'g', -1, 64, {})
	if !ok {b.failed = true; return}
	quoted(b, key)
	put(b, ":")
	put(b, text)
}

@(private)
digest_clean :: proc(b: ^Buffer, value: string) {
	pending, wrote := false, false
	start := 0
	for r, at in value {
		if unicode.is_space(r) {
			if start < at {put(b, value[start:at]); wrote = true}
			pending = wrote
			_, n := utf8.decode_rune_in_string(value[at:])
			start = at + n
		} else if pending {
			put(b, " ")
			pending = false
		}
	}
	if start < len(value) {put(b, value[start:])}
}

@(private)
digest_clean_text :: proc(value, fallback: string, limit: int, a: mem.Allocator) -> (string, bool) {
	b := buffer_start(limit, a)
	digest_clean(&b, value)
	text := buffer_text(&b)
	if text == "" {text = fallback}
	return text, !b.failed
}

@(private)
digest_summary :: proc(input: Digest_Input, b: ^Buffer, a: mem.Allocator) -> bool {
	normalized, summary: soc.JSON_Node
	for row in digest_array(input.config, "upstream") {
		payload := digest_payload(row)
		if normalized.kind != .Object && digest_field(payload, "fetchWindow").kind == .Object &&
		   digest_field(payload, "selectedPosts").kind == .Array && digest_text(payload, "maxFetchedPostId") != "" {
			normalized = payload
		}
		if summary.kind != .Object && digest_field(payload, "topicDigests").kind == .Array &&
		   digest_field(payload, "shouldSendTelegram").kind == .Bool {summary = payload}
		if normalized.kind == .Object && summary.kind == .Object {break}
	}
	selected := make(map[string]soc.JSON_Node, a)
	selected_count := 0
	for post in digest_array(normalized, "selectedPosts") {
		if post.kind != .Object {continue}
		selected_count += 1
		id := digest_text(post, "id")
		if id == "" {continue}
		if id in selected {return false}
		if _, err := map_insert(&selected, id, post); err != nil {return false}
	}
	topics := make([dynamic]Digest_Topic, a)
	topic_count, sources, invalid := 0, 0, 0
	left := b.limit
	for proposal in digest_array(summary, "topicDigests") {
		if proposal.kind != .Object {continue}
		topic_count += 1
		topic, ok := digest_topic(proposal, selected, topic_count, left, a)
		if !ok {return false}
		if topic.sources == 0 {continue}
		left -= len(topic.json) + len(topic.reply)
		if left < 0 {return false}
		if _, err := append(&topics, topic); err != nil {return false}
		sources += topic.sources
		invalid += topic.invalid
	}
	slice.sort_by(topics[:], proc(l, r: Digest_Topic) -> bool {
		return l.views > r.views || l.views == r.views && l.ordinal < r.ordinal
	})
	digest_begin(b, input, "ok")
	send := len(topics) != 0
	digest_bool(b, "shouldSendTelegram", send)
	put(b, ",")
	cursor := digest_text(normalized, "maxFetchedPostId")
	if cursor == "" {cursor = digest_text(summary, "maxFetchedPostId")}
	digest_string(b, "maxFetchedPostId", cursor)
	reply := buffer_start(b.limit, a)
	for topic, i in topics {
		if i != 0 {put(&reply, "\n")}
		ordinal: [32]u8
		put(&reply, strconv.write_int(ordinal[:], i64(i+1), 10))
		put(&reply, topic.reply)
	}
	if reply.failed {return false}
	put(b, ",")
	digest_string(b, "replyText", buffer_text(&reply))
	put(b, `,"topicDigests":[`)
	for topic, i in topics {
		if i != 0 {put(b, ",")}
		put(b, topic.json)
	}
	put(b, "],")
	dropped := topic_count - len(topics)
	if node, present := soc.json_member(summary, "discardedCount"); present && node.kind == .Number {
		prior, ok := digest_number(node)
		if !ok {return false}
		digest_f64(b, "discardedCount", prior + f64(dropped))
	} else {
		digest_int(b, "discardedCount", i64(selected_count - sources))
	}
	put(b, ",")
	digest_int(b, "droppedInvalidTopicDigestCount", i64(dropped))
	put(b, ",")
	digest_int(b, "droppedInvalidSourcePostIdCount", i64(invalid))
	put(b, `,"when":{`)
	digest_bool(b, "should_send_telegram", send)
	put(b, "}}")
	return !b.failed
}

@(private)
Digest_Source :: struct {
	post: soc.JSON_Node,
	views: f64,
	has_views: bool,
}

@(private)
digest_topic :: proc(proposal: soc.JSON_Node, selected: map[string]soc.JSON_Node,
                     ordinal, limit: int, a: mem.Allocator) -> (result: Digest_Topic, ok: bool) {
	ids := digest_field(proposal, "sourcePostIds")
	fallback := [1]soc.JSON_Node{{kind = .String, text = digest_text(proposal, "id")}}
	candidates := ids.items if ids.kind == .Array else fallback[:]
	seen := make(map[string]bool, a)
	authors := make(map[string]bool, a)
	links: [3]string
	link_count := 0
	ranked: [3]Digest_Source
	rank_count := 0
	total: f64
	invalid := 0
	first: soc.JSON_Node
	list := buffer_start(limit, a)
	for id in candidates {
		if id.kind != .String || id.text == "" {continue}
		post, found := selected[id.text]
		if !found {invalid += 1; continue}
		if id.text in seen {continue}
		if len(seen) != 0 {put(&list, ",")} else {first = post}
		if _, err := map_insert(&seen, id.text, true); err != nil {return}
		quoted(&list, id.text)
		if list.failed {return}
		handle := digest_handle(post)
		if handle != "" {
			canonical, err := strings.to_lower(handle, a)
			if err != nil {return}
			if canonical not_in authors {
				if _, failed := map_insert(&authors, canonical, true); failed != nil {return}
				if link_count < len(links) {links[link_count] = handle; link_count += 1}
			}
		}
		value := digest_field(digest_field(post, "metrics"), "impressionCount")
		views, has_views := digest_number(value)
		if value.kind == .Number && !has_views {return}
		if has_views {total += views}
		at := rank_count
		weight := views if has_views else -1
		for at > 0 {
			prior := ranked[at-1]
			if weight <= (prior.views if prior.has_views else -1) {break}
			at -= 1
		}
		if at < len(ranked) {
			rank_count = min(rank_count+1, len(ranked))
			copy(ranked[at+1:rank_count], ranked[at:rank_count-1])
			ranked[at] = {post, views, has_views}
		}
	}
	if len(seen) == 0 {return {}, true}
	if !(total >= f64(min(i64)) && total < -f64(min(i64))) {return}
	title := digest_clean_text(digest_text(proposal, "topic"), "AI/business update", limit, a) or_return
	reason := digest_clean_text(digest_text(proposal, "reason"), "AI/business relevant", limit, a) or_return
	summary := digest_clean_text(digest_text(proposal, "summary"), "", limit, a) or_return
	if summary == "" {summary = digest_clean_text(digest_text(first, "text"), "", limit, a) or_return}
	article := digest_text(proposal, "articleUrl")
	b := buffer_start(limit, a)
	reply := buffer_start(limit, a)
	put(&b, "{")
	digest_string(&b, "topic", title)
	put(&b, ",")
	digest_string(&b, "reason", reason)
	put(&b, ",")
	digest_string(&b, "summary", summary)
	put(&b, ",")
	digest_f64(&b, "totalViewCount", total)
	put(&b, ",")
	digest_int(&b, "postUserCount", i64(len(authors)))
	put(&b, ",")
	digest_int(&b, "invalidSourcePostIdCount", i64(invalid))
	put(&b, `,"sourcePostIds":[`)
	put(&b, buffer_text(&list))
	put(&b, `],"userLinks":[`)
	digest_reply_header(&reply, title, summary, i64(total), len(authors))
	for handle, i in links[:link_count] {
		if i != 0 {put(&b, ","); put(&reply, ", ")}
		put(&b, `{"handle":"@`)
		digest_url_component(&b, handle)
		put(&b, `","url":"https://x.com/`)
		digest_url_component(&b, handle)
		put(&b, `"}`)
		put(&reply, "@")
		put(&reply, handle)
		put(&reply, " https://x.com/")
		put(&reply, handle)
	}
	put(&reply, "\nPosts: ")
	put(&b, `],"sourcePosts":[`)
	wrote_link := false
	for source, i in ranked[:rank_count] {
		if i != 0 {put(&b, ",")}
		put(&b, "{")
		id := digest_text(source.post, "id")
		digest_string(&b, "id", id)
		put(&b, `,"postUrl":`)
		digest_url(&b, source.post, true)
		put(&b, `,"authorUrl":`)
		digest_url(&b, source.post, false)
		put(&b, ",")
		if source.has_views {digest_f64(&b, "viewCount", source.views)} else {put(&b, `"viewCount":null`)}
		put(&b, "}")
		if handle := digest_handle(source.post); handle != "" {
			if wrote_link {put(&reply, " ")}
			wrote_link = true
			put(&reply, "https://x.com/")
			put(&reply, handle)
			put(&reply, "/status/")
			put(&reply, id)
		}
	}
	put(&b, "]")
	if article != "" {
		put(&b, ",")
		digest_string(&b, "articleUrl", article)
		put(&reply, "\nArticle: ")
		put(&reply, article)
	}
	put(&b, "}")
	if b.failed || reply.failed {return}
	return {buffer_text(&b), buffer_text(&reply), total, ordinal, len(seen), invalid}, true
}

@(private)
digest_reply_header :: proc(reply: ^Buffer, title, summary: string, views: i64, users: int) {
	buf: [32]u8
	put(reply, ". ")
	put(reply, title)
	put(reply, " (")
	put(reply, strconv.write_int(buf[:], views, 10))
	put(reply, " views, ")
	put(reply, strconv.write_int(buf[:], i64(users), 10))
	put(reply, " users)\n")
	put(reply, summary)
	put(reply, "\nUsers: ")
}
