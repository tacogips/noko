// The collection grammar is deliberately smaller than the page display reader.
package connector_web

import "core:mem"
import "core:strings"
import "core:unicode/utf8"
import transport "../transport"
import collection "../webcollect"

@(private)
Collect_Admission :: struct {
	arena: mem.Arena,
	failed: bool,
}

@(private)
collect_admission_alloc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
                                old: rawptr, old_size: int, loc := #caller_location) -> ([]u8, mem.Allocator_Error) {
	state := cast(^Collect_Admission)data
	backing := mem.arena_allocator(&state.arena)
	block, err := backing.procedure(backing.data, mode, size, alignment, old, old_size, loc)
	state.failed |= err != nil
	return block, err
}

@(private)
collect_admitted :: proc(url: string) -> Status {
	buf: [4 * (collection.URL_LIMIT + len(collection.ALIAS))]u8
	state: Collect_Admission
	mem.arena_init(&state.arena, buf[:])
	admitted, st := admit_url(url, {collect_admission_alloc, &state})
	if state.failed {return .Memory}
	if st != .Ok {return st}
	return .Ok if admitted == url else .Refused_Url
}

@(private)
collect_trim_start :: proc(s: string) -> string {
	at := 0
	for at < len(s) && is_space(s[at]) {at += 1}
	return s[at:]
}

@(private)
collect_index :: proc(raw: string, source: collection.Source, page: ^collection.Page, command: ^Collection_Context) -> Status {
	page^ = {}
	if !utf8.valid_string(raw) {return .Protocol}
	body := collect_trim_start(raw)
	if !strings.has_prefix(body, "<main>") {return .Protocol}
	body = collect_trim_start(body[len("<main>"):])
	for !strings.has_prefix(body, "</main>") {
		if remaining(command, command.request_end) <= 0 {return .Timeout}
		BOOKMARK :: `<a rel="bookmark" href="`
		NEXT :: `<a rel="next" href="`
		if page.count >= collection.LINK_SLOTS {return .Too_Large}
		kind: collection.Link_Kind
		switch {
		case strings.has_prefix(body, NEXT): kind = .Next; body = body[len(NEXT):]
		case strings.has_prefix(body, BOOKMARK): kind = .Bookmark; body = body[len(BOOKMARK):]
		case: return .Protocol
		}
		quote := strings.index_byte(body, '"')
		if quote < 0 || !strings.has_prefix(body[quote:], `">`) {return .Protocol}
		url, allowed := collection.link_url(source, body[:quote], kind)
		if !allowed {return .Protocol}
		body = body[quote+2:]
		end := strings.index_byte(body, '<')
		if end < 0 || !strings.has_prefix(body[end:], "</a>") {return .Protocol}
		for label := body[:end]; len(label) > 0; {
			r, width := utf8.decode_rune_in_string(label)
			if r < 32 || (r >= 127 && r <= 159) {return .Protocol}
			label = label[width:]
		}
		body = collect_trim_start(body[end+len("</a>"):])
		page.links[page.count] = {kind, url}
		page.count += 1
	}
	if collect_trim_start(body[len("</main>"):]) != "" {return .Protocol}
	if remaining(command, command.request_end) <= 0 {return .Timeout}
	page.decoded = u32(len(raw))
	return .Ok
}

@(private)
collect_media :: proc(media: string) -> Status {
	separator := strings.index_byte(media, ';')
	kind := media if separator < 0 else media[:separator]
	if !strings.equal_fold(strings.trim(kind, " \t"), "text/html") {return .Unsupported_Type}
	if separator < 0 {return .Ok}
	parameter := media[separator+1:]
	equals := strings.index_byte(parameter, '=')
	if equals < 0 || !strings.equal_fold(strings.trim(parameter[:equals], " \t"), "charset") {
		return .Unsupported_Charset
	}
	charset := strings.trim(parameter[equals+1:], " \t")
	if strings.equal_fold(charset, "utf-8") || strings.equal_fold(charset, `"utf-8"`) {return .Ok}
	return .Unsupported_Charset
}

@(private)
Collection_Answer :: struct {
	disposition: collection.Disposition,
	status: Status,
	http: int,
}

@(private)
collect_read_page :: proc(command: ^Collection_Context, source: collection.Source,
                          url: string, entry: collection.Entry, page_url: ^collection.Url,
                          page: ^collection.Page) -> Collection_Answer {
	left := remaining(command, command.request_end)
	if left <= 0 {return {.Failed, .Timeout, 0}}
	request := transport.Request{
		method = .GET, url = url, headers = {{"Accept", "text/html"}, {"User-Agent", AGENT}},
		gzip = true, cancel = command.cancel,
		limits = {body = collection.BODY_LIMIT, error_body = collection.BODY_LIMIT, connect = left, head = left,
		          idle = left, total = left, redirects = 0, attempts = 1},
	}
	resp, failure := transport.perform(command.client, request)
	defer transport.response_destroy(&resp)
	if remaining(command, command.request_end) <= 0 {return {.Failed, .Timeout, 0}}
	if failure.code != .None {
		st := .Too_Large if failure.code == .Too_Large else status_of(failure)
		return {.Failed, st, failure.status if st == .Http_Status else 0}
	}
	switch resp.status {
	case 301, 302, 303, 307, 308:
		location, count := transport.header_counted(&resp, "location")
		if entry.target == .Alias {return {.Refused_Response, .Too_Many_Redirects, 0}}
		allowed := collection.redirect_allowed(source, page_url, location)
		when MUTANT == "collect_redirect_escape" {allowed = true}
		if count != 1 || !allowed {return {.Refused_Response, .Bad_Redirect, 0}}
		return {.Redirect, .Ok, 0}
	case 503:
		_, retry_after := transport.header_counted(&resp, "retry-after")
		if retry_after == 0 {
			return {.Retry, .Ok if entry.attempt == 1 else .Exhausted, 0}
		}
		return {.Refused_Response, .Http_Status, 503}
	case 200:
	case:
		return {.Failed, .Http_Status, resp.status}
	}
	media, media_count := transport.header_counted(&resp, "content-type")
	encoding, enc_count := transport.header_counted(&resp, "content-encoding")
	if media_count != 1 || enc_count > 1 {return {.Failed, .Protocol, 0}}
	if st := collect_media(media); st != .Ok {return {.Failed, st, 0}}
	body := resp.body
	inflated: []u8
	defer delete(inflated)
	if enc_count == 1 && !strings.equal_fold(encoding, "identity") {
		if !strings.equal_fold(encoding, "gzip") {return {.Failed, .Encoding, 0}}
		st: Status
		inflated, st = inflate(body, int(entry.credit))
		if st != .Ok {return {.Failed, st, 0}}
		body = inflated
	}
	if len(body) > int(entry.credit) {return {.Failed, .Too_Large, 0}}
	st := collect_index(string(body), source, page, command)
	return {.Commit if st == .Ok else .Failed, st, 0}
}
