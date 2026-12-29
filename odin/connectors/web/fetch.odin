// The request loop (W1 to W5) and the choice of reader.
package connector_web

import "core:compress/deflate"
import "core:bytes"
import "core:mem"
import "core:mem/virtual"
import "core:strings"
import "core:unicode"
import "core:time"
import transport "../transport"

@(private)
ACCEPT :: "text/html,application/xhtml+xml,application/rss+xml,application/atom+xml,application/xml;q=0.9,text/*;q=0.8,application/json;q=0.7"
@(private)
AGENT :: "noko-web/1"
@(private)
ERROR_BODY :: 1024 * 1024

@(private)
status_of :: proc(f: transport.Failure) -> Status {
	switch f.code {
	case .Invalid_Request:  return .Refused_Url
	case .Host_Refused:     return .Host_Refused
	case .Address_Refused:  return .Address_Refused
	case .Resolution:       return .Resolution
	case .Timeout, .Cancelled: return .Timeout
	case .Encoding:         return .Encoding
	case .Memory:           return .Memory
	case .Unsupported:      return .Unsupported
	case .Connect, .Io:     return .Connect
	case .Tls_Validation, .Tls_Protocol: return .Tls
	case .Too_Large:
		return f.status != 0 && f.status != 200 && f.status != 203 ? .Http_Status : .Too_Large
	case .None, .Protocol, .Redirect_Refused, .Redirect_Limit, .Rate_Limited, .Stopped, .File:
	}
	return .Protocol
}

@(private)
inflate :: proc(data: []u8, cap: int, allocator := context.allocator) -> ([]u8, Status) {
	limit := cap
	when MUTANT == "inflate_unbounded" {
		limit = 64 * 1024 * 1024
	}
	out, aerr := make([dynamic]u8, allocator)
	if aerr != nil {return nil, .Memory}
	err := deflate.decompress_gzip(&out, data, -1, {max_output_size = limit}, allocator)
	if err != nil {
		delete(out)
		return nil, err == .Output_Too_Short ? .Too_Large : .Encoding
	}
	if len(out) > limit {
		delete(out)
		return nil, .Too_Large
	}
	if _, e := shrink(&out); e != nil {
		delete(out)
		return nil, .Memory
	}
	// safety: shrunk to its length, so the caller's delete passes the allocated size.
	return out[:], .Ok
}

@(private)
Answer :: struct {
	url, content_type: string,
	body:              []u8, // decompressed
	status, redirects: int,
}

// A guarded reader admits a public HTTPS URL before every request, including
// the resolved target of a relative Location. The hook borrows the URL.
Hop_Guard :: struct {
	ctx: rawptr,
	allow: proc(ctx: rawptr, url: string) -> bool,
	deadline: time.Tick,
	live: transport.Live_Admission,
}

// Public workflow DNS destinations are HTTPS only. A terminal DNS dot
// has the same authority as the undotted spelling.
admit_public_https :: proc(raw: string, allocator := context.allocator) -> (string, Status) {
	if len(raw) < 8 || len(raw) > MAX_URL || !strings.equal_fold(raw[:8], "https://") {return "", .Refused_Url}
	for c in raw {
		if unicode.is_control(c) || unicode.is_space(c) {return "", .Refused_Url}
	}
	rest := raw[8:]
	end := index_of_any(rest, '/', '?', '#')
	host_end := end
	if strings.has_suffix(rest[:end], ":443") {host_end -= 4}
	if host_end > 0 && rest[host_end-1] == '.' {
		normalized, err := strings.concatenate({raw[:8+host_end-1], raw[8+host_end:]}, allocator)
		if err != nil {return "", .Memory}
		defer delete(normalized, allocator)
		return admit_url(normalized, allocator)
	}
	return admit_url(raw, allocator)
}

@(private)
admit_hop :: proc(raw: string, guard: Hop_Guard) -> (string, Status) {
	if guard.allow == nil {return admit_url(raw)}
	return admit_public_https(raw)
}

// Everything in a is allocated with context.allocator.
@(private)
request :: proc(client: ^transport.Client, first: string, o: Options, cancel: ^transport.Cancel, origin := "", guard := Hop_Guard{}) -> (a: Answer, http_status: int, st: Status) {
	current, admitted := admit_hop(first, guard)
	if admitted != .Ok {return {}, 0, admitted}
	end := time.tick_add(time.tick_now(), o.timeout)
	if guard.allow != nil {end = guard.deadline}
	max_redirects := o.redirects
	when MUTANT == "one_more_hop" {
		max_redirects += 1
	}
	for hop := 0; ; hop += 1 {
		if guard.allow != nil && !guard.allow(guard.ctx, current) {
			delete(current)
			return {}, 0, .Host_Refused
		}
		left := time.tick_diff(time.tick_now(), end)
		if left <= 0 {
			delete(current)
			return {}, 0, .Timeout
		}
		r: transport.Request
		r.method = .GET
		r.url = current
		r.headers = {{"Accept", ACCEPT}, {"User-Agent", AGENT}}
		r.gzip = true
		r.cancel = cancel
		r.admission = guard.live
		r.limits = {
			body       = u64(o.max_bytes),
			error_body = ERROR_BODY,
			connect    = min(10 * time.Second, left),
			head       = left,
			idle       = left,
			total      = left,
			redirects  = 0,
			attempts   = 1,
		}
		resp, failure := transport.perform(client, r)
		defer transport.response_destroy(&resp)
		if failure.code != .None {
			delete(current)
			code := status_of(failure)
			return {}, code == .Http_Status ? failure.status : 0, code
		}
		switch resp.status {
		case 301, 302, 303, 307, 308:
			location: string
			locations := 0
			for f in resp.inner.head.fields {
				if strings.equal_fold(f.name, "location") {
					location = strings.trim(f.value, " \t")
					locations += 1
				}
			}
			if locations != 1 {
				delete(current)
				return {}, 0, .Bad_Redirect
			}
			if hop >= max_redirects {
				delete(current)
				return {}, 0, .Too_Many_Redirects
			}
			next, joined := join_url(current, location)
			delete(current)
			if !joined {return {}, 0, .Bad_Redirect}
			if origin != "" && !explicit_https(next) {
				delete(next)
				return {}, 0, .Bad_Redirect
			}
			current, admitted = admit_hop(next, guard)
			delete(next)
			if admitted != .Ok {return {}, 0, admitted}
			if origin != "" && url_origin(current) != origin {
				delete(current)
				return {}, 0, .Bad_Redirect
			}
			continue
		case 200, 203:
		case:
			delete(current)
			return {}, resp.status, .Http_Status
		}
		a.url, a.status, a.redirects = current, resp.status, hop
		gzipped := false
		for f in resp.inner.head.fields {
			switch {
			case strings.equal_fold(f.name, "content-type") && a.content_type == "":
				value, err := strings.clone(strings.trim(f.value, " \t"))
				if err != nil {answer_destroy(&a); return {}, 0, .Memory}
				a.content_type = value
			case strings.equal_fold(f.name, "content-encoding"):
				gzipped |= strings.equal_fold(strings.trim(f.value, " \t"), "gzip")
			}
		}
		if gzipped {
			a.body, st = inflate(resp.body, o.max_bytes)
		} else {
			err: mem.Allocator_Error
			a.body, err = make([]u8, len(resp.body))
			if err != nil {st = .Memory} else {copy(a.body, resp.body)}
		}
		if st != .Ok {
			answer_destroy(&a)
			return {}, 0, st
		}
		return a, 0, .Ok
	}
}

@(private)
answer_destroy :: proc(a: ^Answer) {
	delete(a.url)
	delete(a.content_type)
	delete(a.body)
	a^ = {}
}

// After whitespace, comments, instructions and a document type, a first tag
// rss, feed or rdf:RDF.
@(private)
looks_like_feed :: proc(body: []u8) -> bool {
	s := string(body)
	if strings.has_prefix(s, "\xef\xbb\xbf") {s = s[3:]}
	for i := 0; i < len(s); {
		if is_space(s[i]) {
			i += 1
			continue
		}
		rest := s[i:]
		end := -1
		switch {
		case strings.has_prefix(rest, "<!--"):
			if at := strings.index(rest[4:], "-->"); at >= 0 {end = 4 + at + 3}
		case strings.has_prefix(rest, "<?"):
			if at := strings.index(rest, "?>"); at >= 0 {end = at + 2}
		case strings.has_prefix(rest, "<!"):
			close := strings.index_byte(rest, '>')
			subset := strings.index_byte(rest, '[')
			if subset >= 0 && subset < close {
				if at := strings.index(rest[subset:], "]>"); at >= 0 {end = subset + at + 2}
			} else if close >= 0 {
				end = close + 1
			}
		case rest[0] == '<':
			n := 1
			for n < len(rest) && !is_space(rest[n]) && rest[n] != '>' && rest[n] != '/' {n += 1}
			name := rest[1:n]
			return name == "rss" || name == "feed" || name == "rdf:RDF"
		case:
			return false
		}
		if end < 0 {return false}
		i += end
	}
	return false
}

@(private)
Kind :: enum u8 {
	None,
	Page,
	Feed,
	Text,
}

// Which reader takes a body of this media type (section 5.4).
@(private)
kind_of :: proc(media: string, body: []u8) -> Kind {
	html := media == "text/html" || media == "application/xhtml+xml"
	xml := media == "application/xml" || strings.has_suffix(media, "+xml")
	text := strings.has_prefix(media, "text/")
	if (html || xml || text || media == "") && looks_like_feed(body) {return .Feed}
	first: u8
	for c in body {
		if !is_space(c) {
			first = c
			break
		}
	}
	if html || xml || media == "text/xml" || (media == "" && first == '<') {return .Page}
	if text || media == "application/json" || strings.has_suffix(media, "+json") {return .Text}
	if media == "" {
		utf16 := len(body) >= 2 && ((body[0] == 0xff && body[1] == 0xfe) || (body[0] == 0xfe && body[1] == 0xff))
		if utf16 || bytes.index_byte(body, 0) < 0 {return .Text}
	}
	return .None
}

@(private)
read_answer :: proc(r: ^Result, a: ^Answer, o: Options, allocator := context.allocator) -> Status {
	media := media_of(a.content_type, context.temp_allocator)
	kind := kind_of(media, a.body)
	if o.feed_only && kind != .Feed {return .Invalid_Feed}
	if kind == .None {return .Unsupported_Type}
	text, charset, source, st := decode_body(a.body, a.content_type)
	if st != .Ok {return st}
	defer delete(text)
	cerr: Status
	if r.content_type, cerr = clean_text(media, allocator); cerr != .Ok {return cerr}
	r.charset, r.charset_source = charset, source
	r.status, r.redirects, r.bytes = a.status, a.redirects, len(a.body)
	url, url_err := strings.clone(a.url, allocator)
	if url_err != nil {return .Memory}
	r.url = url
	r.fetched_at = format_time(time.to_unix_seconds(time.now()), allocator)
	switch kind {
	case .Page:    r.kind = "page"
	case .Feed:    r.kind = "feed"
	case .Text:    r.kind = "text"
	case .None:
	}
	if o.raw {
		short, was_cut := cut(text, o.max_chars, max(int))
		r.body = strings.clone(short, allocator)
		r.truncated = was_cut
		return .Ok
	}
	switch kind {
	case .Feed:
		return read_feed(text, a.url, r.fetched_at, o, r, allocator)
	case .Page:
		x, hst := html_to_text(text, a.url, o.max_chars, allocator)
		if hst != .Ok {return hst}
		r.text, r.links, r.truncated = x.text, x.links, x.truncated
		r.title, r.description, r.published_at, r.canonical = x.title, x.description, x.published_at, x.canonical
	case .Text:
		short, was_cut := cut(text, o.max_chars, max(int))
		excerpt, err := strings.clone(short, allocator)
		if err != nil {return .Memory}
		r.text = excerpt
		r.truncated = was_cut
	case .None:
	}
	return .Ok
}

// Reads one address. On failure the result is empty and http_status is set for
// Http_Status. Free a result with result_destroy.
fetch :: proc(client: ^transport.Client, url: string, o: Options, cancel: ^transport.Cancel = nil, guard := Hop_Guard{}) -> (r: Result, http_status: int, st: Status) {
	if o.max_bytes < 1 || o.max_bytes > MAX_BYTES || o.max_chars < 1 || o.max_chars > MAX_CHARS || o.redirects < 0 ||
	   o.redirects > 10 || o.timeout < time.Second || o.timeout > 120 * time.Second || o.limit < 1 || o.limit > 200 {
		return {}, 0, .Usage
	}
	answer: Answer
	answer, http_status, st = request(client, url, o, cancel, "", guard)
	if st != .Ok {return {}, http_status, st}
	defer answer_destroy(&answer)
	if guard.allow != nil && (o.raw || o.feed_only || looks_like_feed(answer.body)) {return {}, 0, .Unsupported_Type}

	arena, err := new(virtual.Arena)
	if err != nil {return {}, 0, .Memory}
	r.arena, r.backing = arena, context.allocator
	if virtual.arena_init_growing(arena) != nil {
		free(arena)
		return {}, 0, .Memory
	}
	a := virtual.arena_allocator(arena)
	if r.requested_url, st = clean_text(url, a); st == .Ok {st = read_answer(&r, &answer, o, a)}
	if st != .Ok {
		result_destroy(&r)
		return {}, 0, st
	}
	r.notice = NOTICE
	r.untrusted = true
	when MUTANT == "unmarked" {
		r.untrusted = false
	}
	return r, 0, .Ok
}
