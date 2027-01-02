// Test input adapter. Only the operation chooses links and body size.
package collection_transition

import "core:fmt"
import c "../../../odin/connectors/webcollect"

SOURCE :: "https://page.web.test/news/"

Runner :: struct {
	value, candidate: c.State,
	page: c.Page,
	open: bool,
	sent, high: u8,
}

page_name :: proc(id: int) -> string {
	names := [4]string{SOURCE, SOURCE + "page/p/", SOURCE + "page/q/", SOURCE + "page/r/"}
	return names[id]
}

item_name :: proc(id: int) -> string {
	names := [4]string{"", SOURCE + "article/a", SOURCE + "article/b", SOURCE + "article/c"}
	return names[id]
}

@(private)
stage :: proc(r: ^Runner, shape: int) {
	page := &r.page
	page^ = {}
	page.decoded = 65536 if shape == 2 else 49152
	s, _ := c.source_of(SOURCE)
	id := c.url_text(&r.value.page_keys[r.value.pages].url)
	bookmarks, successors: []int
	switch id {
	case SOURCE: bookmarks, successors = {1, 2}, {1, 2, 1}
	case SOURCE + "page/p/": bookmarks, successors = {2, 3}, {0, 3}
	case SOURCE + "page/q/":
	case SOURCE + "page/r/": bookmarks, successors = {1}, {1}
	}
	if shape == 1 {successors = {1, 2, 3}}
	for x in bookmarks {
		url, _ := c.link_url(s, item_name(x), .Bookmark)
		page.links[page.count] = {.Bookmark, url}
		page.count += 1
	}
	for x in successors {
		url, _ := c.link_url(s, page_name(x), .Next)
		page.links[page.count] = {.Next, url}
		page.count += 1
	}
}

apply :: proc(r: ^Runner, operation: string, number, shape: int) -> c.Decision {
	s := &r.value
	ticket := u8(number) if number >= 0 && number < 255 else 255
	if operation == "init" {
		r^ = {}
		source, _ := c.source_of(SOURCE)
		c.init(s, source)
		r.open = true
		return .Ok
	}
	if operation == "read" {return .Ok}
	if operation == "reopen" {
		if r.open {return .Conflict}
		r.open = true
		if c.pending(s) {return c.settle(s, s.revision, .Lost)}
		return .Ok
	}
	if !r.open {return .Conflict}
	switch operation {
	case "cut":
		r.open = false
		r.high = 0
		return .Ok
	case "stop":
		c.stop(s)
		return .Ok
	case "reserve": return c.reserve_next(s)
	case "exhaust": return c.fail_exhausted(s)
	case "publish": return c.publication(s, ticket, r.high)
	case "dispatch":
		if !c.dispatch(s, ticket, &r.high) {return .Conflict}
		r.sent += 1
		return .Ok
	case "commit":
		if c.publication(s, ticket, r.high) != .Ok {return .Conflict}
		stage(r, shape)
		status := c.commit(s, &r.candidate, ticket, &r.page)
		if status == .Ok {s^ = r.candidate}
		return status
	case "redirect":
		if c.publication(s, ticket, r.high) != .Ok {return .Conflict}
		return c.settle(s, ticket, .Redirect)
	case "retry":
		if c.publication(s, ticket, r.high) != .Ok {return .Conflict}
		return c.settle(s, ticket, .Retry)
	}
	return .Invalid
}

print_row :: proc(r: ^Runner, decision: c.Decision) {
	s := &r.value
	pending_ticket, credit: u32
	if c.pending(s) {
		entry := s.ledger[s.requests-1]
		pending_ticket, credit = u32(entry.ticket), entry.credit
	}
	fmt.printf("%v %v %d %d %d %d %d %d %d", decision, s.phase, s.revision, s.pages,
	           s.requests, s.charged, s.decoded, pending_ticket, credit)
	for &key in s.page_keys[:s.scheduled] {
		for id in 0..<4 {if page_name(id) == c.url_text(&key.url) {fmt.printf(" %d", id)}}
	}
	fmt.print(" |")
	for &item in s.items[:s.count] {
		for id in 1..<4 {if item_name(id) == c.url_text(&item) {fmt.printf(" %d", id)}}
	}
	fmt.println()
}
