// Guards one pagination loop. The caller fetches and processes one page at a
// time, so no more than one page is held in memory.
package connector_transport

import "core:crypto/hash"
import "core:mem"

Pager :: struct {
	max_pages, pages: int,
	max_bytes, bytes: u64,
	seen:             [dynamic][32]u8,
}

Page_Step :: enum u8 {
	More,
	Done,
	Cycle,
	Limit,
	Memory,
}

pager_open :: proc(p: ^Pager, max_pages: int, max_bytes: u64, allocator := context.allocator) {
	p^ = {max_pages = max_pages, max_bytes = max_bytes}
	p.seen.allocator = allocator
}

// Records the continuation that the first request sends, so that its return
// counts as a repeat. Empty records nothing. False when there is no memory.
pager_seed :: proc(p: ^Pager, start: string) -> bool {
	if start == "" {return true}
	digest: [32]u8
	hash.hash_string_to_buffer(.SHA256, start, digest[:])
	_, err := append(&p.seen, digest)
	return err == nil
}

// next is the continuation of the page just processed; empty means the last one.
// A repeated continuation is a cycle even when a limit is also reached.
pager_advance :: proc(p: ^Pager, next: string, page_bytes: u64) -> Page_Step {
	if p.pages < max(int) {p.pages += 1}
	p.bytes = page_bytes > max(u64) - p.bytes ? max(u64) : p.bytes + page_bytes
	digest: [32]u8
	if next != "" {
		hash.hash_string_to_buffer(.SHA256, next, digest[:])
		for d in p.seen {
			if d == digest {return .Cycle}
		}
	}
	if p.bytes > p.max_bytes {return .Limit}
	if next == "" {return .Done}
	if p.pages >= p.max_pages {return .Limit}
	if _, err := append(&p.seen, digest); err != mem.Allocator_Error.None {return .Memory}
	return .More
}

pager_close :: proc(p: ^Pager) {
	delete(p.seen)
	p^ = {}
}
