package youtube

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:sys/posix"
import dates "../../cachepolicy"
import fx "../soceffects"
import "spec"

@(private)
Options :: struct {
	videos, channels: []fx.JSON_Node,
	published_after, liked_after: Maybe(i64),
	per_channel, liked, requests: u32,
	duration: Maybe(u32),
	exclude_live: bool,
}

@(private)
options :: proc(input: []byte, a: mem.Allocator) -> (Options, bool) {
	root, valid := fx.decode_json(string(input), fx.json_bounds(spec.COLLECT_BYTES), a)
	if valid != .Valid || root.kind != .Object {return {}, false}
	opt := Options{per_channel = 10, liked = 50, requests = 100}
	for key in root.keys {
		if key != "options" && key != "context" {return {}, false}
	}
	fields := member_node(root, "options")
	if fields.kind != .Object {return {}, false}
	for key, i in fields.keys {
		v := fields.items[i]
		switch key {
		case "videos", "channels":
			if v.kind != .Array || len(v.items) > 500 {return {}, false}
			for ref in v.items {
				if ref.kind != .String || strings.trim_space(ref.text) == "" {return {}, false}
			}
			if key == "videos" {opt.videos = v.items} else {opt.channels = v.items}
		case "publishedAfter", "likedAfter":
			if v.kind == .Null {continue}
			if v.kind != .String {return {}, false}
			date, ok := dates.parse_rfc3339(v.text)
			if !ok {return {}, false}
			if key == "publishedAfter" {opt.published_after = date} else {opt.liked_after = date}
		case "maxPerChannel", "maxLiked", "maxRequests", "maxDurationSeconds":
			if key == "maxDurationSeconds" && v.kind == .Null {continue}
			if v.kind != .Number {return {}, false}
			limit: u32
			switch key {
			case "maxPerChannel": limit = 50
			case "maxLiked": limit = 500
			case "maxRequests": limit = 1000
			case "maxDurationSeconds": limit = 604800
			}
			n, ok := spec.bounded_decimal(v.text, limit)
			if !ok {return {}, false}
			switch key {
			case "maxPerChannel": opt.per_channel = n
			case "maxLiked": opt.liked = n
			case "maxRequests": opt.requests = n
			case "maxDurationSeconds": opt.duration = n
			}
		case "excludeLive":
			if v.kind != .Bool {return {}, false}
			opt.exclude_live = v.flag
		case: return {}, false
		}
	}
	return opt, len(opt.videos) != 0 || len(opt.channels) != 0 || opt.liked_after != nil
}

@(private)
Reference :: struct {
	id, liked_at: string,
	sources: [dynamic]string,
}

@(private)
Failure :: struct {target, stage, message: string}

@(private)
Collection :: struct {
	call: ^Call,
	a: mem.Allocator,
	page: []byte,
	refs: [dynamic]Reference,
	index: map[string]int,
	failures: [dynamic]Failure,
	requests, successful: u32,
	options: Options,
	retained_bytes: int,
}

@(private)
record_failure :: proc(c: ^Collection, target, stage, message: string) -> bool {
	return append(&c.failures, Failure{target, stage, message}) == 1
}

@(private)
add_reference :: proc(c: ^Collection, id, source, liked_at: string) -> bool {
	if !spec.video_id(id) {return false}
	index, exists := c.index[id]
	if !exists {
		owned, err := strings.clone(id, c.a)
		if err != nil {return false}
		index = len(c.refs)
		if append(&c.refs, Reference{id = owned, sources = make([dynamic]string, c.a)}) != 1 {return false}
		c.index[owned] = index
		if _, stored := c.index[owned]; !stored {return false}
	}
	entry := &c.refs[index]
	if liked_at != "" && entry.liked_at == "" {
		copied, err := strings.clone(liked_at, c.a)
		if err != nil {return false}
		entry.liked_at = copied
	}
	for current in entry.sources {
		if current == source {return true}
	}
	return append(&entry.sources, source) == 1
}

@(private)
fetch :: proc(c: ^Collection, id: spec.ID, pairs: []spec.Pair, a: mem.Allocator) -> (fx.JSON_Node, fx.Category) {
	if c.requests >= c.options.requests {return {}, .Denied}
	c.requests += 1
	n, status := read(c.call, 0, id, pairs, c.page, spec.RESPONSE_BYTES, a)
	if status != .Complete {
		if c.call.read_status == 401 || c.call.read_status == 403 || c.call.read_status == 429 ||
		   status == .Denied || status == .Invalid {return {}, .Denied}
		return {}, .Partial
	}
	root, decoded := fx.decode_json(string(c.page[:n]), fx.json_bounds(spec.RESPONSE_BYTES), a)
	if decoded != .Valid || member_node(root, "items").kind != .Array {return {}, .Denied}
	c.successful += 1
	return root, .Complete
}

@(private)
segment :: proc(value: string) -> string {
	part, _, _ := strings.partition(value, "/")
	part, _, _ = strings.partition(part, "?")
	part, _, _ = strings.partition(part, "#")
	return part
}

@(private)
youtube_path :: proc(value: string) -> (string, string) {
	scheme, _, rest := strings.partition(value, "://")
	if scheme != "https" && scheme != "http" {return "", ""}
	host, _, path := strings.partition(rest, "/")
	return host, path
}

@(private)
video_reference :: proc(value: string) -> string {
	if spec.video_id(value) {return value}
	host, path := youtube_path(value)
	if host == "youtu.be" {return segment(path)}
	if host != "youtube.com" && host != "www.youtube.com" && host != "m.youtube.com" {return ""}
	base, _, query := strings.partition(path, "?")
	if base == "watch" {
		query, _, _ = strings.partition(query, "#")
		for pair in strings.split_iterator(&query, "&") {
			key, _, id := strings.partition(pair, "=")
			if key == "v" {return id}
		}
	}
	kind, _, suffix := strings.partition(base, "/")
	if kind == "shorts" || kind == "embed" || kind == "live" {return segment(suffix)}
	return ""
}

@(private)
channel_reference :: proc(value: string) -> string {
	if !strings.contains(value, "/") {return value}
	host, path := youtube_path(value)
	if host != "youtube.com" && host != "www.youtube.com" && host != "m.youtube.com" {return ""}
	if strings.has_prefix(path, "channel/") {return segment(path[len("channel/"):])}
	if strings.has_prefix(path, "@") {return segment(path)}
	return ""
}

@(private)
item_video :: proc(item: fx.JSON_Node) -> string {
	if id := text_member(member_node(item, "contentDetails"), "videoId"); id != "" {return id}
	return text_member(member_node(member_node(item, "snippet"), "resourceId"), "videoId")
}

@(private)
liked :: proc(c: ^Collection, cutoff: i64) -> bool {
	seen: [500]string
	count, liked_count := 0, 0
	cursor := ""
	for {
		page: mem.Dynamic_Arena
		mem.dynamic_arena_init(&page, c.a, c.a)
		defer mem.dynamic_arena_destroy(&page)
		a := mem.dynamic_arena_allocator(&page)
		params := [4]spec.Pair{{"part", "snippet,contentDetails"}, {"playlistId", "LL"}, {"maxResults", "50"}, {"pageToken", cursor}}
		root, status := fetch(c, .Playlist_Items, params[:3 if cursor == "" else 4], a)
		if status == .Denied {return false}
		if status != .Complete {return record_failure(c, "LL", "liked", "YouTube liked videos lookup failed")}
		for item in member_node(root, "items").items {
			at := text_member(member_node(item, "snippet"), "publishedAt")
			date, ok := dates.parse_rfc3339(at)
			if !ok {continue}
			if date < cutoff {return true}
			id := item_video(item)
			if !spec.video_id(id) {continue}
			index, exists := c.index[id]
			if !exists || c.refs[index].liked_at == "" {liked_count += 1}
			if !add_reference(c, id, "liked", at) {return false}
			if liked_count == int(c.options.liked) {return true}
		}
		next, present := fx.json_member(root, "nextPageToken")
		if !present {return true}
		if next.kind != .String || len(next.text) == 0 || len(next.text) > fx.MAX_CURSOR || count == len(seen) {return false}
		for byte in transmute([]u8)next.text {if byte < 32 || byte == 127 {return false}}
		for previous in seen[:count] {if previous == next.text {return false}}
		copied, err := strings.clone(next.text, c.a)
		if err != nil {return false}
		seen[count], cursor = copied, copied
		count += 1
	}
}

@(private)
channels :: proc(c: ^Collection) -> bool {
	seen: [500]string
	count := 0
	for ref in c.options.channels {
		page: mem.Dynamic_Arena
		mem.dynamic_arena_init(&page)
		defer mem.dynamic_arena_destroy(&page)
		a := mem.dynamic_arena_allocator(&page)
		reference := strings.trim_space(ref.text)
		id := channel_reference(reference)
		key := "id"
		if strings.has_prefix(id, "@") {key = "forHandle"}
		if !spec.identifier(id) && !(key == "forHandle" && len(id) > 1 && len(id) <= 512) {
			if !record_failure(c, reference, "reference", "Unparseable channel reference") {return false}
			continue
		}
		root, status := fetch(c, .Channels, {{"part", "snippet,contentDetails"}, {key, id}}, a)
		if status == .Denied {return false}
		if status != .Complete {
			if !record_failure(c, reference, "channel", "YouTube channel lookup failed") {return false}
			continue
		}
		entries := member_node(root, "items").items
		channel, playlist: string
		if len(entries) == 1 {
			channel = text_member(entries[0], "id")
			playlist = text_member(member_node(member_node(entries[0], "contentDetails"), "relatedPlaylists"), "uploads")
		}
		if !spec.identifier(channel) || key == "id" && channel != id || !spec.identifier(playlist) {
			if !record_failure(c, reference, "channel", "Channel uploads playlist was unavailable") {return false}
			continue
		}
		if slice.contains(seen[:count], channel) {continue}
		source, err := strings.concatenate({"channel:", channel}, c.a)
		if err != nil {return false}
		seen[count] = source[len("channel:"):]
		count += 1
		limit: [3]byte
		root, status = fetch(c, .Playlist_Items, {{"part", "snippet,contentDetails"},
			{"playlistId", playlist}, {"maxResults", fmt.bprintf(limit[:], "%d", c.options.per_channel)}}, a)
		if status == .Denied {return false}
		if status != .Complete {
			if !record_failure(c, reference, "uploads", "YouTube uploads lookup failed") {return false}
			continue
		}
		entries = member_node(root, "items").items
		for item in entries[:min(len(entries), int(c.options.per_channel))] {
			if cutoff, filter := c.options.published_after.?; filter {
				date := text_member(member_node(item, "contentDetails"), "videoPublishedAt")
				if date == "" {date = text_member(member_node(item, "snippet"), "publishedAt")}
				at, parsed := dates.parse_rfc3339(date)
				if !parsed || at < cutoff {continue}
			}
			video := item_video(item)
			if spec.video_id(video) && !add_reference(c, video, source, "") {return false}
		}
	}
	return true
}

@(private)
duration_seconds :: proc(value: string) -> Maybe(u64) {
	if len(value) < 2 || value[0] != 'P' {return nil}
	total, number: u64
	rank := 0
	clock, digits, found: bool
	for byte in transmute([]u8)value[1:] {
		if byte == 'T' && !clock && !digits {clock = true; continue}
		if byte >= '0' && byte <= '9' {
			d := u64(byte-'0')
			if number > (max(u64)-d)/10 {return nil}
			number = number*10+d
			digits = true
			continue
		}
		factor: u64
		next: int
		switch byte {
		case 'D': if !clock {factor, next = 86400, 1}
		case 'H': if clock {factor, next = 3600, 2}
		case 'M': if clock {factor, next = 60, 3}
		case 'S': if clock {factor, next = 1, 4}
		}
		if !digits || next <= rank || factor == 0 || number > (max(u64)-total)/factor {return nil}
		total += number*factor
		number, rank, digits, found = 0, next, false, true
	}
	return total if found && !digits && (!clock || rank >= 2) else nil
}

@(private)
nullable_text :: proc(node: fx.JSON_Node, key: string) -> Maybe(string) {
	v, found := fx.json_member(node, key)
	return v.text if found && v.kind == .String else nil
}

@(private)
Video :: struct {
	id, url: string,
	title, description, channelId, channelTitle, publishedAt: Maybe(string),
	durationSeconds: Maybe(u64),
	thumbnailUrl, liveBroadcastContent, defaultAudioLanguage: Maybe(string),
	tags: []string,
	sources: []string,
	likedAt: Maybe(string) `json:"likedAt,omitempty"`,
}

@(private)
projection :: proc(c: ^Collection, ref: ^Reference, value: fx.JSON_Node, duration: Maybe(u64)) -> (Video, bool) {
	s := member_node(value, "snippet")
	thumbs := member_node(s, "thumbnails")
	projected := Video{id = ref.id, durationSeconds = duration, sources = ref.sources[:]}
	if ref.liked_at != "" {projected.likedAt = ref.liked_at}
	url, err := strings.concatenate({"https://www.youtube.com/watch?v=", ref.id}, c.a)
	if err != nil {return {}, false}
	projected.url = url
	fields := [?]string{"title", "description", "channelId", "channelTitle", "publishedAt", "liveBroadcastContent", "defaultAudioLanguage"}
	slots := [?]^Maybe(string){&projected.title, &projected.description, &projected.channelId, &projected.channelTitle,
		&projected.publishedAt, &projected.liveBroadcastContent, &projected.defaultAudioLanguage}
	for key, i in fields {
		if text, present := nullable_text(s, key).?; present {
			copied, ok := selected_text(c, text)
			if !ok {return {}, false}
			slots[i]^ = copied
		}
	}
	for size in ([?]string{"maxres", "standard", "high", "medium", "default"}) {
		if thumbnail, exists := nullable_text(member_node(thumbs, size), "url").?; exists {
			copied, ok := selected_text(c, thumbnail)
			if !ok {return {}, false}
			projected.thumbnailUrl = copied
			break
		}
	}
	tags := member_node(s, "tags").items
	projected.tags, err = make([]string, len(tags), c.a)
	if err != nil {return {}, false}
	for tag, i in tags {
		if tag.kind != .String {return {}, false}
		copied, ok := selected_text(c, tag.text)
		if !ok {return {}, false}
		projected.tags[i] = copied
	}
	return projected, true
}

@(private)
selected_text :: proc(c: ^Collection, text: string) -> (string, bool) {
	if len(text) > spec.COLLECT_BYTES-c.retained_bytes {return "", false}
	copied, err := strings.clone(text, c.a)
	if err != nil {return "", false}
	c.retained_bytes += len(text)
	return copied, true
}

@(private)
Excluded :: struct {count: int, live, duration: []string}

@(private)
collect_result :: proc(c: ^Collection, out: []byte, priority: int, context_json: json.Value) -> (int, bool) {
	videos := make([dynamic]Video, c.a)
	excluded_live := make([dynamic]string, c.a)
	excluded_duration := make([dynamic]string, c.a)
	split := 0
	for start := 0; start < len(c.refs); start += 50 {
		page: mem.Dynamic_Arena
		mem.dynamic_arena_init(&page)
		defer mem.dynamic_arena_destroy(&page)
		a := mem.dynamic_arena_allocator(&page)
		refs := c.refs[start:min(start+50, len(c.refs))]
		batch: [600]byte
		n := 0
		for ref, i in refs {
			if i != 0 {batch[n] = ','; n += 1}
			n += copy(batch[n:], ref.id)
		}
		root, status := fetch(c, .Videos, {{"part", "snippet,contentDetails,liveStreamingDetails"},
			{"id", string(batch[:n])}}, a)
		if status == .Denied {return 0, false}
		if status != .Complete {
			id_list, ok := selected_text(c, string(batch[:n]))
			if !ok || !record_failure(c, id_list, "videos", "YouTube video lookup failed") {return 0, false}
			continue
		}
		for &ref, i in refs {
			video: fx.JSON_Node
			found := false
			for entry in member_node(root, "items").items {
				if text_member(entry, "id") == ref.id {
					if found {return 0, false}
					video, found = entry, true
				}
			}
			if !found {
				if !record_failure(c, ref.id, "videos", "Video was not returned; it may be private or deleted") {return 0, false}
				continue
			}
			live_status := text_member(member_node(video, "snippet"), "liveBroadcastContent")
			if c.options.exclude_live && (live_status == "live" || live_status == "upcoming") {
				if append(&excluded_live, ref.id) != 1 {return 0, false}
				continue
			}
			duration := duration_seconds(text_member(member_node(video, "contentDetails"), "duration"))
			if n, known := duration.?; known {
				if max_seconds, filter := c.options.duration.?; filter && n > u64(max_seconds) {
					if append(&excluded_duration, ref.id) != 1 {return 0, false}
					continue
				}
			}
			projected, ok := projection(c, &ref, video, duration)
			if !ok || append(&videos, projected) != 1 {return 0, false}
			if start+i < priority {split = len(videos)}
		}
	}
	if c.requests != 0 && c.successful == 0 {return 0, false}
	slice.stable_sort_by(videos[split:], proc(a, b: Video) -> bool {
		left, _ := a.publishedAt.?
		right, _ := b.publishedAt.?
		return left > right
	})
	report := struct {
		videos: []Video, failures: []Failure, requests: u32, ctx: json.Value `json:"context"`,
		excluded: Maybe(Excluded) `json:"excluded,omitempty"`,
	}{videos[:], c.failures[:], c.requests, context_json, nil}
	if c.options.exclude_live || c.options.duration != nil {
		report.excluded = Excluded{len(excluded_live)+len(excluded_duration), excluded_live[:], excluded_duration[:]}
	}
	body, err := json.marshal(report, allocator = c.a)
	if err != nil || len(body) > min(len(out), spec.COLLECT_BYTES) ||
	   !authorize(c.call, {point = .Publish, purpose = .Read, access = c.call.access,
		file_path = c.call.cmd.read_grant}) {return 0, false}
	return copy(out, body), true
}

@(private)
collect_file :: proc(call: ^Call, out: []byte, allocator: mem.Allocator) -> (code: int, result: fx.Outcome) {
	file := spec.file_of(call.cmd.operands)
	ref, status := fx.file_preview(&call.ctx, call.access, call.host.root, file.path, spec.COLLECT_BYTES, allocator)
	if status != .Complete || file.length != 0 && (ref.length != file.length || ref.digest != file.sha256) {
		return 1, {category = .Denied}
	}
	snapshot: fx.Checked_File
	status = fx.file_pin(&call.ctx, call.access, call.host.root, ref, spec.COLLECT_BYTES, &snapshot, allocator)
	if status != .Complete {return 1, {category = status}}
	defer if !fx.file_close(&snapshot) {code, result = 1, {category = .Unsent}}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, allocator, allocator)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	input, err := make([]byte, int(ref.length), a)
	if err != nil {return 1, {category = .Unsent}}
	for used := 0; used < len(input); {
		n := posix.pread(snapshot.fd, raw_data(input[used:]), uint(len(input))-uint(used), posix.off_t(used))
		if n < 0 && posix.errno() == .EINTR {continue}
		if n <= 0 {return 1, {category = .Unsent}}
		used += int(n)
	}
	opt, parsed := options(input, a)
	if !parsed {return 2, {category = .Invalid}}
	raw, parsed_json := json.parse(input, .JSON, true, a)
	if parsed_json != nil {return 2, {category = .Invalid}}
	object, is_object := raw.(json.Object)
	if !is_object {return 2, {category = .Invalid}}
	page, alloc_error := make([]byte, spec.RESPONSE_BYTES, a)
	if alloc_error != nil {return 1, {category = .Unsent}}
	c := Collection{call = call, a = a, page = page, options = opt,
		refs = make([dynamic]Reference, a), failures = make([dynamic]Failure, a), index = make(map[string]int, a)}
	for ref in opt.videos {
		id := video_reference(strings.trim_space(ref.text))
		if !spec.video_id(id) {
			if !record_failure(&c, ref.text, "reference", "Unparseable video reference") {return 1, {category = .Unsent}}
		} else if !add_reference(&c, id, "video", "") {return 1, {category = .Unsent}}
	}
	if cutoff, present := opt.liked_after.?; present && !liked(&c, cutoff) {return 1, {category = .Partial}}
	priority := len(c.refs)
	if !channels(&c) {return 1, {category = .Partial}}
	n, completed := collect_result(&c, out, priority, object["context"])
	if !completed {return 1, {category = .Partial}}
	return 0, {category = .Complete, written = n}
}
