package x

import "core:math"
import "core:mem"
import "core:slice"
import "core:strconv"
import cf "core:sys/darwin/CoreFoundation"
import soc "../soceffects"
import tr "../../taskreconcile"

@(private)
Collect_Sample_Count :: struct {posts: i64, seconds: f64}

@(private)
Collect_Sample_Author :: struct {
	handle: string,
	through: Collect_Date,
	counts: [7]Collect_Sample_Count,
	volume, probability, auto_volume: f64,
	auto, explicit, drawn, truncated, volume_known: bool,
	fetched: int,
}

@(private)
Collect_Sampling :: struct {
	authors: []Collect_Sample_Author,
	today: i64,
	day: string,
	pending: soc.JSON_Node,
	next_pending: [dynamic]Collect_Sample_Pending,
}

@(private)
Collect_Sample_Pending :: struct {
	key, start, end: string,
	posts: [100]i64,
}

@(private)
collect_day_text :: proc(day: i64, a: mem.Allocator) -> (string, bool) {
	text, text_ok := collect_time_text({seconds = day*86400}, a)
	if !text_ok {return "", false}
	return text[:10], true
}

@(private)
collect_sample_number :: proc(value: soc.JSON_Node) -> (f64, bool) {
	number, ok := strconv.parse_f64(value.text)
	return number, value.kind == .Number && ok && !math.is_inf(number) && number >= 0
}

@(private)
collect_sample_count :: proc(value: soc.JSON_Node) -> (i64, bool) {
	exact, ok := strconv.parse_i64(value.text, 10)
	if value.kind == .Number && ok && exact >= 0 {return exact, true}
	n, valid := collect_sample_number(value)
	if !valid {return 0, false}
	if n >= 9223372036854775808.0 || math.floor(n) != n {return 0, false}
	return i64(n), true
}

@(private)
collect_sample_restore :: proc(s: ^Collect_Sampling, input: ^Collect_Input, zone: cf.TimeZoneRef, a: mem.Allocator) -> bool {
	if input.threshold == 0 {return true}
	prior, found := soc.json_member(input.previous, "author_sampling")
	if !found {return true}
	version := collect_integer(prior, "version", 0, 1, 1) or_return
	if version != 1 {return false}
	if collect_str(prior, "timezone") != input.zone {return true}
	days := collect_object(prior, "days") or_return
	automatic := collect_object(prior, "auto") or_return
	through := collect_object(prior, "through") or_return
	s.pending = collect_object(prior, "pending") or_return
	if len(days.keys) > 7 || len(s.pending.keys) > 100 {return false}
	previous_day := collect_str(prior, "auto_day")
	if len(previous_day) != 10 {return false}
	for key, i in s.pending.keys {
		item := s.pending.items[i]
		start := collect_bound(item, "start") or_return
		end := collect_bound(item, "end") or_return
		if !collect_hex_valid(key, 24) || start.raw == "" || end.raw == "" || !tr.before(start.instant, end.instant) {return false}
		posts := collect_object(item, "posts") or_return
		for value in posts.items {_ = collect_sample_count(value) or_return}
	}
	for &author in s.authors {
		author.through = collect_bound(through, author.handle) or_return
		if author.through.raw != "" && tr.before(input.end.instant, author.through.instant) {return false}
		for d in 0..<7 {
			label := collect_day_text(s.today-i64(d), a) or_return
			bucket, exists := soc.json_member(days, label)
			if !exists {continue}
			if bucket.kind != .Object {return false}
			item, present := soc.json_member(bucket, author.handle)
			if !present {continue}
			posts, _ := soc.json_member(item, "posts")
			seconds, _ := soc.json_member(item, "seconds")
			author.counts[d].posts = collect_sample_count(posts) or_return
			author.counts[d].seconds = collect_sample_number(seconds) or_return
		}
		recent_posts, recent_seconds: f64
		for count in author.counts {
			recent_posts += f64(count.posts)
			recent_seconds += count.seconds
		}
		if recent_seconds >= 86400 {
			author.volume = recent_posts / recent_seconds * 86400
			author.volume_known = !math.is_inf(author.volume) && !math.is_nan(author.volume)
		}
		if author.explicit {continue}
		if old, present := soc.json_member(automatic, author.handle); present {
			probability, _ := soc.json_member(old, "probability")
			volume, _ := soc.json_member(old, "observed_daily_volume")
			author.probability = collect_sample_number(probability) or_return
			observed := collect_sample_number(volume) or_return
			if author.probability > 1 || observed <= 0 {return false}
			author.auto, author.auto_volume = true, observed
			if !author.volume_known {author.volume, author.volume_known = observed, true}
		}
		if previous_day != s.day && recent_seconds >= 86400 && author.volume_known {
			author.auto = author.volume > f64(input.threshold)
			if author.auto {
				author.probability = f64(input.threshold)/author.volume
				author.auto_volume = author.volume
			}
		}
	}
	return true
}

@(private)
collect_sampling :: proc(input: ^Collect_Input, a: mem.Allocator) -> (Collect_Sampling, bool) {
	s: Collect_Sampling
	s.next_pending.allocator = a
	if input.threshold == 0 && input.explicit == nil {return s, true}
	zone := collect_zone(input.zone)
	if zone == nil {return {}, false}
	defer cf.Release(cf.TypeRef(zone))
	s.today = collect_day(input.end.instant, zone)
	s_day, s_day_ok := collect_day_text(s.today, a)
	if !s_day_ok {return {}, false}
	s.day = s_day
	authors, err := make([]Collect_Sample_Author, len(input.handles), a)
	if err != nil {return {}, false}
	s.authors = authors
	for handle, i in input.handles {
		author := &s.authors[i]
		author_handle, author_handle_ok := collect_lower(handle, a)
		if !author_handle_ok {return {}, false}
		author.handle = author_handle
		for explicit in input.explicit {
			if explicit.handle == author.handle {author.explicit, author.probability = true, explicit.value; break}
		}
	}
	if !collect_sample_restore(&s, input, zone, a) {return {}, false}
	for &author in s.authors {
		if author.explicit || author.auto {
			draw, draw_ok := collect_draw(author.handle, input.end.raw, a)
			if !draw_ok {return {}, false}
			author.drawn = draw < author.probability
		}
	}
	return s, true
}

@(private)
Collect_Sample_Row :: struct {handle: string, created: tr.Instant}

@(private)
collect_sample_update :: proc(s: ^Collect_Sampling, input: ^Collect_Input, w: ^Collect_Window,
                             rows: []Collect_Sample_Row, sampled: bool, a: mem.Allocator) -> bool {
	if s.authors == nil {return true}
	if sampled {
		for &author in s.authors {
			if !author.drawn {continue}
			for handle in w.handles {
				if collect_equal_handle(handle, author.handle) {author.truncated = w.cursor != ""; break}
			}
			for row in rows {
				if collect_equal_handle(row.handle, author.handle) {author.fetched += 1}
			}
		}
	}
	if input.threshold == 0 || sampled && w.failed {return true}
	key := collect_hash_text(w.query, a, 24) or_return
	pending := Collect_Sample_Pending{key = key, start = w.start.raw, end = w.end.raw}
	lo := w.start.instant
	if sampled && w.cursor != "" {
		if len(rows) == 0 {return true}
		oldest := rows[0].created
		for row in rows[1:] {if tr.before(row.created, oldest) {oldest = row.created}}
		if tr.before(lo, oldest) {lo = oldest}
	}
	zone := collect_zone(input.zone)
	if zone == nil {return false}
	defer cf.Release(cf.TypeRef(zone))
	day_index := s.today - collect_day(w.end.instant, zone)
	prior, _ := soc.json_member(s.pending, key)
	for &author, i in s.authors {
		belongs := false
		for handle in w.handles {
			if collect_equal_handle(author.handle, handle) {belongs = true; break}
		}
		if !belongs {continue}
		first := lo
		if author.through.raw != "" && tr.before(first, author.through.instant) {first = author.through.instant}
		if !tr.before(first, w.end.instant) {continue}
		tally: i64
		if !sampled && w.had_pending && collect_str(prior, "start") == w.start.raw && collect_str(prior, "end") == w.end.raw {
			posts, _ := soc.json_member(prior, "posts")
			if old, ok := soc.json_member(posts, author.handle); ok {tally = collect_sample_count(old) or_return}
		}
		for row in rows {
			if collect_equal_handle(row.handle, author.handle) && !tr.before(row.created, first) && tr.before(row.created, w.end.instant) {
				if tally == max(i64) {return false}
				tally += 1
			}
		}
		pending.posts[i] = tally
		if !sampled && (w.ready || w.failed || tr.before(w.end.instant, input.end.instant)) {continue}
		if day_index >= 0 && day_index < 7 {
			count := &author.counts[int(day_index)]
			if tally > max(i64)-count.posts {return false}
			elapsed := f64(w.end.instant.seconds-first.seconds) + f64(i64(w.end.instant.nanos)-i64(first.nanos))/1e9
			count.posts += tally
			count.seconds += elapsed
			if math.is_inf(count.seconds) {return false}
		}
		author.through = w.end
	}
	if !sampled && w.ready {
		if _, err := append(&s.next_pending, pending); err != nil {return false}
	}
	return true
}

@(private)
collect_float :: proc(b: ^Buffer, n: f64, a: mem.Allocator) {
	buf: [64]u8
	value, ok := strconv.write_float(buf[:], n, 'g', -1, 64, nil)
	if !ok {b.failed = true; return}
	put(b, value)
}

@(private)
collect_sampling_output :: proc(out: ^Buffer, s: ^Collect_Sampling, threshold: int, a: mem.Allocator) {
	put(out, `{"version":1,"threshold":`)
	if threshold == 0 {put(out, "null")} else {write_value(out, u64(threshold))}
	put(out, ",")
	collect_string_member(out, "day", s.day)
	put(out, `,"handles":[`)
	first := true
	sorted: [100]Collect_Sample_Author
	ordered := sorted[:len(s.authors)]
	copy(ordered, s.authors)
	slice.sort_by(ordered, proc(a, b: Collect_Sample_Author) -> bool {return a.handle < b.handle})
	for author in ordered {
		if !author.explicit && !author.auto {continue}
		if !first {put(out, ",")}
		first = false
		put(out, "{")
		collect_string_member(out, "handle", author.handle)
		put(out, ",")
		collect_string_member(out, "source", "explicit" if author.explicit else "auto")
		put(out, `,"probability":`)
		collect_float(out, author.probability, a)
		put(out, `,"observedDailyVolume":`)
		if author.volume_known {collect_float(out, author.volume, a)} else {put(out, "null")}
		put(out, ",")
		collect_string_member(out, "status", "drawn" if author.drawn else "skipped")
		put(out, ",")
		collect_number_member(out, "fetchedCount", author.fetched)
		put(out, `,"truncated":`)
		put(out, "true" if author.truncated else "false")
		put(out, "}")
	}
	put(out, "]}")
}

@(private)
collect_sampling_checkpoint :: proc(out: ^Buffer, s: ^Collect_Sampling, zone: string, a: mem.Allocator) -> bool {
	put(out, `{"version":1,`)
	collect_string_member(out, "timezone", zone)
	put(out, ",")
	collect_string_member(out, "auto_day", s.day)
	put(out, `,"auto":{`)
	first := true
	for author in s.authors {
		if !author.auto {continue}
		if !first {put(out, ",")}
		first = false
		quoted(out, author.handle)
		put(out, `:{"probability":`)
		collect_float(out, author.probability, a)
		put(out, `,"observed_daily_volume":`)
		collect_float(out, author.auto_volume, a)
		put(out, "}")
	}
	put(out, `},"through":{`)
	first = true
	for author in s.authors {
		if author.through.raw == "" {continue}
		if !first {put(out, ",")}
		first = false
		stamp := collect_time_text(author.through.instant, a, true) or_return
		collect_string_member(out, author.handle, stamp)
	}
	put(out, `},"pending":{`)
	for pending, i in s.next_pending {
		if i != 0 {put(out, ",")}
		quoted(out, pending.key)
		put(out, ":{")
		collect_string_member(out, "start", pending.start)
		put(out, ",")
		collect_string_member(out, "end", pending.end)
		put(out, `,"posts":{`)
		first = true
		for author, j in s.authors {
			if pending.posts[j] == 0 {continue}
			if !first {put(out, ",")}
			first = false
			quoted(out, author.handle)
			put(out, ":")
			write_value(out, u64(pending.posts[j]))
		}
		put(out, "}}")
	}
	put(out, `},"days":{`)
	first = true
	for d in 0..<7 {
		if !first {put(out, ",")}
		first = false
		day := collect_day_text(s.today-i64(d), a) or_return
		quoted(out, day)
		put(out, ":{")
		first_author := true
		for author in s.authors {
			count := author.counts[d]
			if count.seconds == 0 {continue}
			if !first_author {put(out, ",")}
			first_author = false
			quoted(out, author.handle)
			put(out, `:{"posts":`)
			write_value(out, u64(count.posts))
			put(out, `,"seconds":`)
			collect_float(out, count.seconds, a)
			put(out, "}")
		}
		put(out, "}")
	}
	put(out, "}}")
	return !out.failed
}
