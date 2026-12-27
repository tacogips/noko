#+test
package webcollect

import "core:testing"

@(private)
max_ref :: proc(s: Source, base: string, tag: u8, kind: Link_Kind) -> Url {
	text: [URL_LIMIT]u8
	start := copy(text[:], s.url)
	start += copy(text[start:], base)
	for &byte in text[start:] {byte = 'a'}
	text[URL_LIMIT-1] = tag
	if kind == .Next {
		text[URL_LIMIT-2] = tag
		text[URL_LIMIT-1] = '/'
	}
	url, _ := link_url(s, string(text[:]), kind)
	return url
}

@(test)
maximum_snapshot :: proc(t: ^testing.T) {
	root: [SOURCE_LIMIT]u8
	start := copy(root[:], "https://page.web.test/")
	for &byte in root[start:] {byte = 's'}
	root[SOURCE_LIMIT-1] = '/'
	s, accepted := source_of(string(root[:]))
	if !testing.expect(t, accepted) {return}
	a, ae := new(State)
	if !testing.expect(t, ae == nil) {return}
	defer free(a)
	b, be := new(State)
	if !testing.expect(t, be == nil) {return}
	defer free(b)
	page, pe := new(Page)
	if !testing.expect(t, pe == nil) {return}
	defer free(page)

	p := max_ref(s, "page/", 'p', .Next)
	q := max_ref(s, "page/", 'q', .Next)
	r := max_ref(s, "page/", 'r', .Next)
	init(a, s)
	for i in 0..<4 {
		page^ = {}
		page.decoded = 49152
		for index in 0..<3 {
			page.links[page.count] = {.Bookmark, max_ref(s, "article/", u8('a' + i*3 + index), .Bookmark)}
			page.count += 1
		}
		switch i {
		case 0:
			page.links[page.count] = {.Next, p}
			page.links[page.count+1] = {.Next, q}
			page.count += 2
		case 1:
			page.links[page.count] = {.Next, r}
			page.count += 1
		}
		for page.count < LINK_LIMIT {
			page.links[page.count] = page.links[0]
			page.count += 1
		}
		for verdict in ( []Disposition{.Retry, .Redirect, .Retry} ) {
			testing.expect_value(t, reserve_next(a), Decision.Ok)
			testing.expect_value(t, settle(a, a.revision, verdict), Decision.Ok)
		}
		if !testing.expect_value(t, reserve_next(a), Decision.Ok) ||
		   !testing.expect_value(t, commit(a, b, a.revision, page), Decision.Ok) {return}
		a^ = b^
	}
	testing.expect(t, a.phase == .Complete && a.pages == 4 && a.count == 12 && a.requests == 16 && a.decoded == DECODED_LIMIT)
	home: [1024]u8
	for &byte, i in home {byte = '/' if i % 200 == 0 else 'h'}
	key :: "kkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkk"
	owner := Binding{string(home[:]), key, 1, 2, 3, 4, 501}
	buffer, e := make([]u8, SNAPSHOT_LIMIT)
	if !testing.expect(t, e == nil) {return}
	defer delete(buffer)
	encoded := encode(buffer, owner, s, a)
	maximum := 8 + len(POLICY) + SOURCE_LIMIT + len(home) + len(key) + 40 + 15 +
	           (3 + SOURCE_LIMIT) + 3 * (3 + URL_LIMIT) + ITEM_LIMIT * (2 + URL_LIMIT) +
	           PAGE_LIMIT * (5 + 2 * LINK_LIMIT) + 9 * REQUEST_LIMIT + 32
	testing.expect_value(t, len(encoded), maximum)
	testing.expect(t, maximum < SNAPSHOT_LIMIT)
	testing.expect_value(t, decode(encoded, owner, s, b), Decision.Ok)
	testing.expect(t, a^ == b^)
	staged, se := new(State)
	if !testing.expect(t, se == nil) {return}
	defer free(staged)
	testing.expect(t, validate(b, a, staged, page, s))
}

@(test)
generation_fence :: proc(t: ^testing.T) {
	s, _ := source_of("https://page.web.test/news/")
	state, err := new(State)
	if !testing.expect(t, err == nil) {return}
	defer free(state)
	init(state, s)
	testing.expect_value(t, reserve_next(state), Decision.Ok)
	first := state.revision
	dispatched: u8
	testing.expect(t, dispatch(state, first, &dispatched))
	testing.expect(t, !dispatch(state, first, &dispatched))
	testing.expect_value(t, settle(state, first, .Lost), Decision.Ok)
	testing.expect_value(t, reserve_next(state), Decision.Ok)
	testing.expect(t, !dispatch(state, first, &dispatched))
	second := state.revision
	stop(state)
	testing.expect_value(t, publication(state, second, dispatched), Decision.Stopped)
	testing.expect(t, !dispatch(state, second, &dispatched))
	testing.expect_value(t, reserve_next(state), Decision.Stopped)
	owner: Owner
	testing.expect_value(t, owner_close(&owner), Decision.Ok)
	testing.expect_value(t, owner_close(&owner), Decision.Ok)
}
