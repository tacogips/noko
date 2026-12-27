// Fixed-size traversal state, independent of filesystem and transport.
package webcollect

PAGE_LIMIT :: 4
DEPTH_LIMIT :: 2
QUEUE_LIMIT :: 2
LINK_LIMIT :: 16
ITEM_LIMIT :: 12
REQUEST_LIMIT :: 16
BODY_LIMIT :: 65536
DECODED_LIMIT :: 196608
MUTANT :: #config(WEB_MUTANT, "")
when MUTANT == "collect_one_more_link" {
	LINK_SLOTS :: LINK_LIMIT + 1
} else {
	LINK_SLOTS :: LINK_LIMIT
}

Phase :: enum u8 { Invalid, Ready, Complete, Failed, Stopped }
Target :: enum u8 { Directory, Alias }
Disposition :: enum u8 { Pending, Lost, Redirect, Retry, Commit, Failed, Stopped, Refused_Response }
Decision :: enum u8 { Invalid, Ok, Missing, Busy, Conflict, Corrupt, Stopped, Exhausted, Uncertain, Io, Expired, Unsupported }

Link :: struct {
	kind: Link_Kind,
	url: Url,
}
Page :: struct {
	count: u8,
	decoded: u32,
	links: [LINK_SLOTS]Link,
}
Page_Key :: struct {
	url: Url,
	depth: u8,
}
Link_Ref :: struct {
	kind: Link_Kind,
	index: u8,
}
History :: struct {
	count: u8,
	decoded: u32,
	links: [LINK_SLOTS]Link_Ref,
}
Entry :: struct {
	ticket: u8,
	page: u8,
	target: Target,
	attempt: u8,
	result: Disposition,
	credit: u32,
}

State :: struct {
	phase: Phase,
	revision: u8,
	pages, scheduled, count, requests: u8,
	target: Target,
	charged, decoded: u32,
	page_keys: [PAGE_LIMIT]Page_Key, // committed prefix, then FIFO
	history: [PAGE_LIMIT]History,
	items: [ITEM_LIMIT]Url,
	ledger: [REQUEST_LIMIT]Entry,
}

init :: proc(s: ^State, source: Source) {
	s^ = {}
	root, ok := link_url(source, source.url, .Next)
	if !ok {return}
	s.phase = .Ready
	s.scheduled = 1
	s.page_keys[0].url = root
}

pending :: proc(s: ^State) -> bool {
	return s.requests > 0 && s.ledger[s.requests-1].result == .Pending
}

attempts :: proc(s: ^State) -> u8 {
	n: u8
	for entry in s.ledger[:s.requests] {
		if entry.page == s.pages && entry.target == s.target {n += 1}
	}
	return n
}

reserve_next :: proc(s: ^State) -> Decision {
	if s.phase == .Stopped {return .Stopped}
	if s.phase != .Ready || pending(s) || s.scheduled <= s.pages {return .Conflict}
	tried := attempts(s)
	if s.requests >= REQUEST_LIMIT || tried >= 2 || s.charged >= DECODED_LIMIT {return .Exhausted}
	credit := min(u32(BODY_LIMIT), DECODED_LIMIT - s.charged)
	s.revision += 1
	s.ledger[s.requests] = {s.revision, s.pages, s.target, tried + 1, .Pending, credit}
	s.requests += 1
	s.charged += credit
	return .Ok
}

permitted :: proc(s: ^State, ticket: u8) -> bool {
	return s.phase == .Ready && s.revision == ticket && pending(s) &&
	       s.ledger[s.requests-1].ticket == ticket && s.ledger[s.requests-1].page == s.pages &&
	       s.ledger[s.requests-1].target == s.target
}

publication :: proc(s: ^State, ticket, dispatched: u8) -> Decision {
	when MUTANT == "collect_late_publication" {
		if s.phase == .Stopped {return .Ok}
	}
	if s.phase == .Stopped {return .Stopped}
	return .Ok if ticket == dispatched && permitted(s, ticket) else .Conflict
}

dispatch :: proc(s: ^State, ticket: u8, dispatched: ^u8) -> bool {
	if !permitted(s, ticket) || ticket <= dispatched^ {return false}
	dispatched^ = ticket
	return true
}

settle :: proc(s: ^State, ticket: u8, result: Disposition) -> Decision {
	if !permitted(s, ticket) {return .Conflict}
	entry := &s.ledger[s.requests-1]
	switch result {
	case .Lost:
	case .Failed:
		s.phase = .Failed
	case .Refused_Response:
		s.phase = .Failed
		s.charged -= entry.credit
	case .Retry:
		if entry.attempt == 2 {s.phase = .Failed}
		s.charged -= entry.credit
	case .Redirect:
		if s.target == .Alias {return .Conflict}
		s.charged -= entry.credit
		s.target = .Alias
	case .Pending, .Commit, .Stopped:
		return .Conflict
	}
	entry.result = result
	s.revision += 1
	return .Ok
}

fail_exhausted :: proc(s: ^State) -> Decision {
	if s.phase != .Ready || pending(s) {return .Conflict}
	if s.charged < DECODED_LIMIT && s.requests < REQUEST_LIMIT && attempts(s) < 2 {return .Conflict}
	s.phase = .Failed
	s.revision += 1
	return .Ok
}

stop :: proc(s: ^State) {
	if s.phase == .Invalid || s.phase == .Stopped || s.phase == .Complete {return}
	if pending(s) {s.ledger[s.requests-1].result = .Stopped}
	s.phase = .Stopped
	s.revision += 1
}

commit :: proc(s: ^State, out: ^State, ticket: u8, page: ^Page) -> Decision {
	out^ = {}
	if !permitted(s, ticket) || s.pages >= PAGE_LIMIT || page.count > LINK_SLOTS || page.decoded == 0 {
		return .Conflict
	}
	entry := &s.ledger[s.requests-1]
	if page.decoded > entry.credit {return .Exhausted}
	out^ = s^
	history := &out.history[s.pages]
	history.count = page.count
	history.decoded = page.decoded
	depth := s.page_keys[s.pages].depth
	for link, slot in page.links[:page.count] {
		switch link.kind {
		case .Bookmark:
			i: u8
			when MUTANT == "collect_forget_pending" {i = s.count}
			for i < out.count && out.items[i] != link.url {i += 1}
			if i == out.count {
				if out.count >= ITEM_LIMIT {return .Exhausted}
				out.items[i] = link.url
				out.count += 1
			}
			history.links[slot] = {.Bookmark, i}
		case .Next:
			i: u8
			for i < out.scheduled && out.page_keys[i].url != link.url {i += 1}
			if i == out.scheduled {
				if depth >= DEPTH_LIMIT || out.scheduled >= PAGE_LIMIT || out.scheduled - s.pages > QUEUE_LIMIT {
					return .Exhausted
				}
				out.page_keys[i] = {link.url, depth + 1}
				out.scheduled += 1
			}
			history.links[slot] = {.Next, i}
		case .Invalid:
			return .Conflict
		}
	}
	out.pages += 1
	out.decoded += page.decoded
	out.charged -= entry.credit - page.decoded
	out.ledger[s.requests-1].result = .Commit
	out.target = .Directory
	out.revision += 1
	if out.pages == out.scheduled {out.phase = .Complete}
	return .Ok
}
