package x

import "core:mem"
import "core:strings"
import clock "../../taskreconcile"
import soc "../soceffects"
import "spec"

@(private)
Digest_Window :: struct {
	start, end, since: string,
	start_at, end_at: clock.Instant,
	has_start: bool,
	limit: int,
	lookback: soc.JSON_Node,
	direct: bool,
}

@(private)
digest_timeline :: proc(gateway: soc.JSON_Node) -> soc.JSON_Node {
	return digest_field(digest_field(digest_field(gateway, "data"), "data"), "followingTimeline")
}

@(private)
digest_normalize :: proc(input: Digest_Input, now: clock.Instant, b: ^Buffer) -> bool {
	cursor, gateway: soc.JSON_Node
	for row in digest_array(input.config, "upstream") {
		payload := digest_payload(row)
		if cursor.kind != .Object && digest_text(payload, "windowStartIso") != "" &&
		   digest_text(payload, "requestedAt") != "" && digest_field(payload, "maxPosts").kind == .Number {
			cursor = payload
		}
		if gateway.kind != .Object {gateway = digest_field(payload, "xGateway")}
		if cursor.kind == .Object && gateway.kind == .Object {break}
	}
	window := Digest_Window{
		start = digest_text(cursor, "windowStartIso"), end = digest_text(cursor, "requestedAt"),
		since = digest_text(cursor, "sinceId"), end_at = now, limit = 50,
		lookback = {kind = .Number, text = "60"},
	}
	window.start_at, window.has_start = digest_date(window.start)
	if end, ok := digest_date(window.end); ok {window.end_at = end}
	if cursor.kind == .Object {
		limit, valid := digest_number(digest_field(cursor, "maxPosts"))
		if !valid || limit < 0 || limit > f64(max(u64)) {return false}
		window.limit = int(clamp(limit, 5, 50))
		if lookback, found := soc.json_member(cursor, "lookbackMinutes"); found {window.lookback = lookback}
	}
	digest_normalize_rows(input, digest_timeline(gateway), window, b)
	return !b.failed
}

// Historical direct helper. Accepts the gateway object wrapped in xGateway,
// uses the full u128 rank and preserves a higher supplied since cursor.
digest_normalize_direct :: proc(raw, start, end, since: string, limit: u64, out: []u8, allocator: mem.Allocator) -> (int, bool) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, allocator, allocator)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	if preflight_input_json(raw, a, true) != .Valid {return 0, false}
	root, parsed := digest_tree(raw, a)
	first, first_ok := digest_date(start)
	last, last_ok := digest_date(end)
	if !parsed || !first_ok || !last_ok || clock.before(last, first) {return 0, false}
	b := buffer_start(min(len(out), spec.MAX_LOCAL_INPUT), a)
	window := Digest_Window{start, end, since, first, last, true, int(clamp(limit, 5, 50)), {}, true}
	digest_normalize_rows({}, digest_timeline(digest_field(root, "xGateway")), window, &b)
	if b.failed {return 0, false}
	return copy(out, buffer_text(&b)), true
}

@(private)
Digest_Ranked_Post :: struct {
	rank: u128,
	numbered: bool,
	post: soc.JSON_Node,
}

@(private)
digest_rank_before :: proc(a, b: Digest_Ranked_Post) -> bool {
	return a.numbered && (!b.numbered || a.rank > b.rank)
}

// The retained prefix is bounded independently of input size. Insert after
// equal ranks, including equivalent decimal spellings and missing IDs.
@(private)
digest_normalize_rows :: proc(input: Digest_Input, timeline: soc.JSON_Node, w: Digest_Window, b: ^Buffer) {
	ceiling := max(u128) if w.direct else u128(max(i64))
	since, has_since := digest_id_rank(w.since, ceiling)
	highest, highest_id, has_highest := u128(0), w.since, false
	if w.direct && has_since {highest, has_highest = since, true}
	kept: [50]Digest_Ranked_Post
	fetched, count := 0, 0
	for post in digest_array(timeline, "posts") {
		if post.kind != .Object {continue}
		fetched += 1
		id := digest_text(post, "id")
		rank, numbered := digest_id_rank(id, ceiling)
		if numbered && (!has_highest || rank > highest) {
			highest, highest_id, has_highest = rank, id, true
		}
		if created, parseable := digest_date(digest_text(post, "createdAt")); parseable &&
		   (w.has_start && clock.before(created, w.start_at) || clock.before(w.end_at, created)) {continue}
		if numbered && has_since && rank <= since {continue}
		candidate := Digest_Ranked_Post{rank, numbered, post}
		at := count
		for at > 0 && digest_rank_before(candidate, kept[at-1]) {at -= 1}
		if at == w.limit {continue}
		count = min(count + 1, w.limit)
		copy(kept[at+1:count], kept[at:count-1])
		kept[at] = candidate
	}
	id_buf: [40]u8
	if w.direct && has_highest {
		// write_uint takes u64. A direct cursor may need all 39 digits.
		at := len(id_buf)
		for {
			at -= 1
			id_buf[at] = '0' + u8(highest % 10)
			highest /= 10
			if highest == 0 {break}
		}
		highest_id = string(id_buf[at:])
	}
	if w.direct {put(b, `{"status":"ok",`)} else {digest_begin(b, input, "ok")}
	put(b, `"fetchWindow":{`)
	digest_string(b, "startIso", w.start)
	put(b, ",")
	digest_string(b, "endIso", w.end)
	if !w.direct {
		put(b, `,"lookbackMinutes":`)
		write_node(b, w.lookback)
	}
	put(b, "},")
	digest_string(b, "sinceId", w.since)
	put(b, ",")
	digest_int(b, "maxPosts", i64(w.limit))
	put(b, ",")
	digest_int(b, "fetchedPostCount", i64(fetched))
	put(b, ",")
	digest_int(b, "selectedPostCount", i64(count))
	put(b, ",")
	digest_string(b, "maxFetchedPostId", highest_id)
	put(b, `,"pageInfo":`)
	if page, found := soc.json_member(timeline, "pageInfo"); found {write_node(b, page)} else {put(b, "{}")}
	put(b, `,"selectedPosts":[`)
	for row, i in kept[:count] {
		if i != 0 {put(b, ",")}
		digest_write_post(b, row.post)
	}
	put(b, `],"when":{"always":true}}`)
}

@(private)
digest_write_text_fields :: proc(b: ^Buffer, n: soc.JSON_Node, names: []string) {
	for name, i in names {
		if i != 0 {put(b, ",")}
		digest_string(b, name, digest_text(n, name))
	}
}

@(private)
digest_handle :: proc(post: soc.JSON_Node) -> string {
	return strings.trim_prefix(digest_text(digest_field(post, "author"), "username"), "@")
}

@(private)
digest_url :: proc(b: ^Buffer, post: soc.JSON_Node, link_post: bool) {
	handle, id := digest_handle(post), digest_text(post, "id")
	if handle == "" || link_post && id == "" {quoted(b, ""); return}
	// Separate JSON escaping from URL assembly, using the same bounded buffer.
	put(b, `"https://x.com/`)
	digest_url_component(b, handle)
	if link_post {put(b, "/status/"); digest_url_component(b, id)}
	put(b, `"`)
}

@(private)
digest_url_component :: proc(b: ^Buffer, value: string) {
	// Preserve the historical textual links and escape for the JSON string.
	for c in transmute([]u8)value {
		switch {
		case c == '"' || c == '\\': byte(b, '\\'); byte(b, c)
		case c < 32: put(b, "\\u00"); byte(b, HEX[c >> 4]); byte(b, HEX[c & 15])
		case: byte(b, c)
		}
	}
}

@(private)
digest_write_reference :: proc(b: ^Buffer, row: soc.JSON_Node, reference: bool) {
	put(b, "{")
	if reference {digest_string(b, "relation", digest_text(row, "relation")); put(b, ",")}
	digest_write_text_fields(b, row, {"id", "text", "promotionStatus", "createdAt"})
	put(b, `,"author":{`)
	digest_write_text_fields(b, digest_field(row, "author"), {"username", "name"})
	put(b, "}")
}

@(private)
digest_write_post :: proc(b: ^Buffer, post: soc.JSON_Node) {
	digest_write_reference(b, post, false)
	put(b, `,"metrics":{`)
	metrics := digest_field(post, "metrics")
	for name, i in ([?]string{"impressionCount","likeCount","replyCount","repostCount","quoteCount","bookmarkCount"}) {
		if i != 0 {put(b, ",")}
		quoted(b, name)
		put(b, ":")
		node := digest_field(metrics, name)
		write_node(b, node if node.kind == .Number else {})
	}
	put(b, `},"media":[`)
	comma := false
	for asset in digest_array(post, "media") {
		if asset.kind != .Object {continue}
		if comma {put(b, ",")}
		comma = true
		put(b, "{")
		digest_write_text_fields(b, asset, {"kind","contentType","sourceUrl","previewImageUrl","localFilePath"})
		put(b, "}")
	}
	put(b, `],"referencedPosts":[`)
	comma = false
	for row in digest_array(post, "referencedPosts") {
		if row.kind != .Object {continue}
		if comma {put(b, ",")}
		comma = true
		digest_write_reference(b, row, true)
		put(b, "}")
	}
	put(b, "]")
	for relation in ([?]string{"replyTo", "quote", "repost"}) {
		row := digest_field(post, relation)
		if row.kind != .Object {continue}
		put(b, ",")
		quoted(b, relation)
		put(b, ":")
		digest_write_reference(b, row, true)
		put(b, "}")
	}
	put(b, `,"postUrl":`)
	digest_url(b, post, true)
	put(b, `,"authorUrl":`)
	digest_url(b, post, false)
	put(b, "}")
}
