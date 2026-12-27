package research

import wb "../workboard"
import "core:strings"

PAGE_DEFAULT :: 20
PAGE_MAX :: 100
PAGE_TOPIC_BYTES :: len(wb.TOPIC_PREFIX) + wb.MAX_TOPIC_SLUG
PAGE_DIGEST_AT :: 2 + REF_BYTES + 1
PAGE_TOKEN_BYTES :: PAGE_DIGEST_AT + 64
PAGE_HEX :: "0123456789abcdef"

Page_Token :: [PAGE_TOKEN_BYTES]u8
Page_Digest :: [32]u8
Page_Cursor :: struct {
	anchor: Thread_Ref,
	digest: Page_Digest,
}

Page_Request :: struct {
	limit: int,
	cursor: Maybe(Page_Cursor),
}

Page_Row :: struct {
	owner: u64,
	ref: Thread_Ref,
	topic: [PAGE_TOPIC_BYTES]u8,
	topic_len: int,
	status: Status,
	failed: bool,
	revision: u64,
}

page_limit_valid :: proc(limit: int) -> bool {
	return limit >= 1 && limit <= PAGE_MAX
}

page_ref_parse :: proc(text: string) -> (Thread_Ref, bool) {
	ref, ok := thread_ref_parse(text)
	if !ok || string(ref.bytes[:]) != text {return {}, false}
	return ref, true
}

page_cursor_parse :: proc(text: string) -> (Page_Cursor, bool) {
	if len(text) != PAGE_TOKEN_BYTES || text[:2] != "1." || text[PAGE_DIGEST_AT - 1] != '.' {
		return {}, false
	}
	ref, ok := page_ref_parse(text[2:PAGE_DIGEST_AT - 1])
	if !ok {return {}, false}
	cursor := Page_Cursor{anchor = ref}
	for i in 0 ..< len(cursor.digest) {
		at := PAGE_DIGEST_AT + 2 * i
		hi := strings.index_byte(PAGE_HEX, text[at])
		lo := strings.index_byte(PAGE_HEX, text[at + 1])
		if hi < 0 || lo < 0 {return {}, false}
		cursor.digest[i] = u8(16 * hi + lo)
	}
	return cursor, true
}

page_cursor_token :: proc(cursor: Page_Cursor) -> Page_Token {
	token: Page_Token
	copy(token[:], "1.")
	anchor := cursor.anchor
	copy(token[2:], anchor.bytes[:])
	digits := PAGE_HEX
	token[PAGE_DIGEST_AT - 1] = '.'
	for b, i in cursor.digest {
		at := PAGE_DIGEST_AT + 2 * i
		token[at], token[at + 1] = digits[b >> 4], digits[b & 15]
	}
	return token
}

page_scope_matches :: proc(cursor: Page_Cursor, actual: Page_Digest, anchor_exists: bool) -> bool {
	return anchor_exists && cursor.digest == actual
}

// SQL provides at most limit+1 candidates. Check every one, including the
// lookahead, before the adapter can publish a page.
Page_Builder :: struct {
	owner: u64,
	last: Maybe(Thread_Ref),
	count: int,
	more: bool,
}

Page_Decision :: enum { Reject, Emit, Lookahead }

page_owner_matches :: proc(owner, candidate: u64) -> bool {
	return owner == candidate || MUTANT == "page_owner_omitted"
}

page_key_after :: proc(key: ^Thread_Ref, previous: Maybe(Thread_Ref), at_anchor: bool) -> bool {
	if prior, ok := previous.?; ok {
		order := strings.compare(string(prior.bytes[:]), string(key.bytes[:]))
		return order < 0 || (order == 0 && at_anchor && MUTANT == "page_inclusive")
	}
	return true
}

page_add :: proc(builder: ^Page_Builder, limit: int, row: ^Page_Row) -> Page_Decision {
	if !page_limit_valid(limit) || builder.more || builder.count > limit {return .Reject}
	if !page_owner_matches(builder.owner, row.owner) ||
	   !page_key_after(&row.ref, builder.last, builder.count == 0) {return .Reject}
	if builder.count == limit {
		builder.more = true
		return .Lookahead
	}
	builder.last = row.ref
	builder.count += 1
	return .Emit
}

page_next :: proc(builder: Page_Builder) -> Maybe(Thread_Ref) {
	return builder.more ? builder.last : nil
}

page_status :: proc(status: Status, failed: bool) -> string {
	return failed ? "Failed" : status == .Closed ? "Closed" : "Open"
}
