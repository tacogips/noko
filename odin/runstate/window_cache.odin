package runstate

import "core:mem"
import fc "../flowcore"

// Host owned cache of one durable window (docs/migration/noko-window-durable.md,
// One committed cursor). The cache is never serialized and holds no pointer into
// committed state. It is always the fold of the selected prefix. Each head and
// each scratch Workspace is paired with its own cache by the host, and a swap of
// the two workspaces swaps the two caches with them. The general Workspace keeps
// its old size. Worker bytes live here, indexed by item, at most 254 by 4096.
//
// Lifetime. `window_cache_init` allocates once from the caller allocator.
// `window_cache_clear` wipes the committed bytes and keeps the allocation.
// `window_cache_release` wipes everything and frees. Both are safe to repeat.

WINDOW_CACHE_BYTES :: fc.WINDOW_MAX_ITEMS * fc.MAX_TEXT_BYTES

Window_Cache :: struct {
	cursor:      Window_Cursor,
	refs:        [fc.WINDOW_MAX_ITEMS]Ref, // size zero means the index is not committed
	data:        []u8,                     // WINDOW_CACHE_BYTES once initialized
	source_step: u32,
	opened:      bool,                     // the source completed and the window is pinned
	a:           mem.Allocator,
}

window_cache_init :: proc(c: ^Window_Cache, a: mem.Allocator) -> bool {
	if c == nil || c.data != nil || a.procedure == nil {return false}
	data, err := make([]u8, WINDOW_CACHE_BYTES, a)
	if err != nil {return false}
	c^ = {data = data, a = a}
	return true
}

// Wipes every committed item and the cursor. The allocation stays.
window_cache_clear :: proc(c: ^Window_Cache) {
	if c == nil {return}
	for i in 0 ..< fc.WINDOW_MAX_ITEMS {
		size := int(c.refs[i].size)
		if size > 0 && size <= fc.MAX_TEXT_BYTES && len(c.data) >= (i + 1) * fc.MAX_TEXT_BYTES {
			mem.zero_explicit(raw_data(c.data[i * fc.MAX_TEXT_BYTES:]), size)
		}
	}
	data, a := c.data, c.a
	c^ = {data = data, a = a}
}

window_cache_release :: proc(c: ^Window_Cache) {
	if c == nil {return}
	if c.data != nil {
		mem.zero_explicit(raw_data(c.data), len(c.data))
		delete(c.data, c.a)
	}
	c^ = {}
}

// Makes `dst` equal to `src`. Only committed bytes move. A failure clears dst.
window_cache_copy :: proc(dst, src: ^Window_Cache) -> bool {
	if dst == nil || src == nil || dst == src || len(dst.data) != WINDOW_CACHE_BYTES || len(src.data) != WINDOW_CACHE_BYTES {return false}
	window_cache_clear(dst)
	for i in 0 ..< fc.WINDOW_MAX_ITEMS {
		size := int(src.refs[i].size)
		if size > fc.MAX_TEXT_BYTES {
			window_cache_clear(dst)
			return false
		}
		if size > 0 {
			at := i * fc.MAX_TEXT_BYTES
			copy(dst.data[at:][:size], src.data[at:][:size])
		}
	}
	dst.cursor, dst.refs, dst.source_step, dst.opened = src.cursor, src.refs, src.source_step, src.opened
	return true
}

// The committed bytes of item i, borrowed until the cache changes. Nil when the
// index is not committed.
window_cache_item :: proc(c: ^Window_Cache, i: u32) -> []u8 {
	if c == nil || i >= fc.WINDOW_MAX_ITEMS || len(c.data) != WINDOW_CACHE_BYTES {return nil}
	size := int(c.refs[i].size)
	if size == 0 || size > fc.MAX_TEXT_BYTES {return nil}
	return c.data[int(i) * fc.MAX_TEXT_BYTES:][:size]
}

// Stores one item once. A second store of an index is refused, so equal values
// from different indices stay distinct and no index is rewritten.
@(private)
window_cache_store :: proc(c: ^Window_Cache, i: u32, bytes: []u8, ref: Ref) -> bool {
	if c == nil || i >= fc.WINDOW_MAX_ITEMS || len(c.data) != WINDOW_CACHE_BYTES ||
	   len(bytes) == 0 || len(bytes) > fc.MAX_TEXT_BYTES || ref.size != u32(len(bytes)) ||
	   c.refs[i].size != 0 {return false}
	copy(c.data[int(i) * fc.MAX_TEXT_BYTES:], bytes)
	c.refs[i] = ref
	return true
}

// Full check of a head and its cache after replay. Every committed item must
// hash to its ref and to the receipt the head holds for that ticket, and no
// ref may exist beyond the committed set. Cost is linear in the cached bytes.
window_cache_verify :: proc(s: ^Workspace, c: ^Window_Cache) -> bool {
	if s == nil || c == nil || s.revision == 0 || len(c.data) != WINDOW_CACHE_BYTES {return false}
	if !c.opened {
		return c.cursor == Window_Cursor{} && c.refs == [fc.WINDOW_MAX_ITEMS]Ref{}
	}
	w := &c.cursor.window
	if w.phase == .Idle {return false}
	// A finished join clears the wave. Only a successful run reaches it.
	if w.phase == .Closed {return s.terminal.cause == .Succeeded}
	if w.n > fc.WINDOW_MAX_ITEMS || !fc.window_invariant(w) {return false}
	done: u32
	for i in 0 ..< u32(fc.WINDOW_MAX_ITEMS) {
		ref := c.refs[i]
		if i >= w.n || !fc.window_committed(w, i) {
			if ref != (Ref{}) {return false}
			continue
		}
		item := window_cache_item(c, i)
		if len(item) == 0 || result_ref(item) != ref {return false}
		done += 1
	}
	if done != w.done || int(s.scheduler.used) > len(s.receipts) {return false}
	good: u32
	for serial in 1 ..= int(s.scheduler.used) {
		r := s.receipts[serial - 1]
		if r.disposition != .Success || r.ticket.step != w.worker || r.ticket.wave != w.id {continue}
		if r.ticket.item >= w.n || r.output != c.refs[r.ticket.item] {return false}
		good += 1
	}
	return good == done
}
