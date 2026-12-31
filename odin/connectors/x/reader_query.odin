package x

import "core:mem"
import soc "../soceffects"
import transport "../transport"
import "spec"

@(private)
Reader_Needs :: struct {
	text, created, metrics, promoted, author, urls, media, references, referenced_rows: bool,
}

@(private)
reader_needs :: proc(o: ^spec.Operands) -> Reader_Needs {
	if len(o.projection.fields) == 0 {
		return {true, true, true, o.id == .following_timeline, true, true, true, true, true}
	}
	n: Reader_Needs
	n.created = o.id == .following_timeline
	n.promoted = o.id == .following_timeline
	for field in o.projection.fields {
		switch field.field {
		case "text": n.text = true
		case "createdAt": n.created = true
		case "promotionStatus": n.promoted = true
		case "metrics": n.metrics = true
		case "author": n.author = true
		case "urlEntities": n.urls = true
		case "media", "mediaAvailability", "mediaCoverageComplete": n.media = true
		case "references": n.references = true
		case "referencedPosts", "quote", "replyTo", "repost", "referenceAvailability", "referenceCoverageComplete":
			n.references, n.referenced_rows = true, true
		}
	}
	return n
}

@(private)
reader_post_fields :: proc(path: ^Buffer, sep: ^string, o: ^spec.Operands) {
	if len(o.projection.fields) == 0 && o.id == .following_timeline {
		query_pair(path, sep, "tweet.fields", POST_FIELDS + ",promoted_metrics,organic_metrics")
		query_pair(path, sep, "expansions", "author_id,attachments.media_keys,referenced_tweets.id,referenced_tweets.id.author_id")
		query_pair(path, sep, "media.fields", "media_key,type,url,preview_image_url,alt_text,width,height,duration_ms")
		query_pair(path, sep, "user.fields", USER_FIELDS)
		return
	}
	n := reader_needs(o)
	put(path, sep^)
	put(path, "tweet.fields=id")
	sep^ = "&"
	if n.text {put(path, "%2Ctext")}
	if n.author {put(path, "%2Cauthor_id")}
	if n.created {put(path, "%2Ccreated_at")}
	if n.metrics {put(path, "%2Cpublic_metrics")}
	if n.urls {put(path, "%2Centities")}
	if n.media {put(path, "%2Cattachments")}
	if n.references {put(path, "%2Creferenced_tweets")}
	if n.promoted {put(path, "%2Cpromoted_metrics%2Corganic_metrics")}
	expansion := false
	for entry in ([?]struct {on: bool, field: string}{
		{n.author, "author_id"}, {n.media, "attachments.media_keys"}, {n.referenced_rows, "referenced_tweets.id"},
		{n.referenced_rows && n.author, "referenced_tweets.id.author_id"},
	}) {
		if !entry.on {continue}
		put(path, "%2C" if expansion else "&expansions=")
		put(path, entry.field)
		expansion = true
	}
	if n.author {query_pair(path, sep, "user.fields", "id,username,name")}
	if n.media {query_pair(path, sep, "media.fields", "media_key,type,url,preview_image_url,variants")}
}

// Checked GET routes for the three single-exchange roots. Flat callers keep
// their existing wire bytes. No authority, credential or lease is acquired.
reader_build_wire :: proc(input: spec.Operands, host: string, a: mem.Allocator) -> (soc.Wire, bool) {
	return reader_wire(input, host, "", a)
}

@(private)
reader_wire :: proc(input: spec.Operands, host, history: string, a: mem.Allocator) -> (soc.Wire, bool) {
	if input.id != .account_me && input.id != .posts && input.id != .search_posts {return {}, false}
	if host != spec.ORIGIN && host != spec.LEGACY_ORIGIN {return {}, false}
	shape := spec.validate(input.id, input)
	if shape == .Valid && history == "" {return build_wire(input, host, "", a)}
	if shape != .Extended && shape != .Valid {return {}, false}
	if history != "" && (input.id != .search_posts || !spec.clean(history, soc.MAX_CONTINUATION)) {return {}, false}
	o := input
	if history != "" && spec.value(&o, "nextToken") != nil {return {}, false}
	path := buffer_start(soc.MAX_TARGET, a)
	put(&path, spec.get(o.id).path)
	sep := "?"
	if o.id == .account_me {
		query_pair(&path, &sep, "user.fields", "id,username,name")
	} else {
		if o.id == .posts {
			ids, _ := spec.value(&o, "ids").([]string)
			put(&path, "?ids=")
			sep = "&"
			for id, i in ids {
				if i > 0 {put(&path, ",")}
				put(&path, id)
			}
		} else {
			query_pair(&path, &sep, "query", param_text(&o, "query"))
			query_int(&path, &sep, "max_results", param_number(&o, "maxResults", 10))
			for field in ([?][2]string{{"sinceId", "since_id"}, {"nextToken", "next_token"}, {"startTime", "start_time"}, {"endTime", "end_time"}}) {
				value := param_text(&o, field[0])
				if field[0] == "nextToken" && history != "" {value = history}
				if value != "" {query_pair(&path, &sep, field[1], value)}
			}
		}
		if shape == .Valid {
			query_pair(&path, &sep, "tweet.fields", POST_FIELDS)
			query_pair(&path, &sep, "expansions", "author_id,attachments.media_keys,referenced_tweets.id,referenced_tweets.id.author_id")
			query_pair(&path, &sep, "user.fields", USER_FIELDS)
			query_pair(&path, &sep, "media.fields", "media_key,type,url,preview_image_url,alt_text,width,height,duration_ms")
		} else {
			reader_post_fields(&path, &sep, &o)
		}
	}
	if path.failed {return {}, false}
	wire := soc.Wire{method = .GET, authority = host, target = buffer_text(&path), limits = transport.default_limits()}
	wire.limits.error_body = 16 * 1024
	if o.id == .search_posts {wire.limits.body = 8 * 1024 * 1024}
	return wire, true
}
