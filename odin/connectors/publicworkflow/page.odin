package publicworkflow

import "core:mem"
import "core:strings"
import "core:time"
import fp "../../flowplan"
import transport "../transport"
import web "../web"

@(private)
Page_Guard :: struct {
	rights: Authority,
	blocks: []string,
}

@(private)
allow_page :: proc(ctx: rawptr, url: string) -> bool {
	g := (^Page_Guard)(ctx)
	host := host_of(url)
	return alive(g.rights) && g.rights.host != nil && g.rights.host(g.rights.ctx, host) &&
		!blocked(host, g.blocks) && !provider_endpoint(url)
}

page :: proc(view: fp.Public_Page_View, rights: Authority, dst: []u8, a: mem.Allocator, fixture: ^transport.Test_Setup = nil) -> (int, Result) {
	if !alive(rights) {return 0, .Stopped}
	if view.blocked_count > len(view.blocked_hosts) || view.max_text_chars < 1 || view.max_text_chars > 20000 ||
	   view.timeout_ms < 1000 || view.timeout_ms > 30000 {return 0, .Failed}
	view := view
	client: transport.Client
	if transport.client_open(&client, {any_host = true, test = fixture}, a) != .None {return 0, .Failed}
	defer transport.client_close(&client)
		limit := time.Duration(view.timeout_ms) * time.Millisecond
	now := time.tick_now()
	end := time.tick_add(now, min(limit, time.tick_diff(now, rights.deadline)))
	rights := rights
	rights.deadline = end
	guard := Page_Guard{rights, view.blocked_hosts[:view.blocked_count]}
	result, _, status := web.fetch(&client, view.url,
		{max_bytes = 2_000_000, max_chars = int(view.max_text_chars), redirects = 5, timeout = limit, limit = 1},
		rights.cancel, {&guard, allow_page, end, {rights.ctx, rights.live}})
	defer web.result_destroy(&result)
	if !alive(rights) {return 0, .Stopped}
	if status != .Ok || result.kind == "feed" || result.body != nil ||
	   result.content_type == "application/json" || strings.has_suffix(result.content_type, "+json") {
		return 0, .Failed
	}
	links: [128]string
	n := 0
	for link in result.links {
		if n == len(links) {break}
		filtered, ok := candidate_url(link, guard.blocks, a, false)
		if !ok {continue}
		links[n] = filtered
		n += 1
	}
	defer for link in links[:n] {delete(link, a)}
	Record :: struct {
		kind, url: string,
		title: string,
		text: string,
		links: []string,
		published_at: Maybe(string),
		fetched_at: string,
		truncated: bool,
		method, content_scope, notice: string,
		untrusted: bool,
	}
	title, _ := result.title.?
	reply := Record{"web-page", result.url, title, result.text, links[:n], result.published_at, result.fetched_at,
		result.truncated || n == len(links), "http", "page", web.NOTICE, true}
	if time.tick_diff(time.tick_now(), end) <= 0 {return 0, .Stopped}
	return publish(reply, rights, dst)
}
