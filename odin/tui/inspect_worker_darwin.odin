#+build darwin
package tui

import "core:mem"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:unicode/utf8"
import tc "../tuicontrol"

INSPECT_ROWS :: 103
INSPECT_TEXT :: 2048

Inspect_Status :: enum u8 {Failed, Ready, Empty, Unconfigured, Refused, Busy, Truncated, Removed}

Inspect_Row :: struct {
	target: tc.Inspect_Key,
	cursor: i64,
	text: string,
}

Inspect_Page :: struct {
	rows: [INSPECT_ROWS]Inspect_Row,
	count: int,
	status: Inspect_Status,
	allocator: mem.Allocator,
	allocation_failed: bool,
}

Inspect_Source :: struct {
	// lifetime: run_inspect joins its reader before returning to this owner.
	user: rawptr,
	read: proc(user: rawptr, stamp: tc.Inspect_Stamp, stop: Inspect_Stop, page: ^Inspect_Page) -> Inspect_Status,
}

Inspect_Stop :: struct {
	// lifetime: reader borrows the worker only for one synchronous read.
	worker: ^Inspect_Worker,
	stamp: tc.Inspect_Stamp,
}

inspect_stopped :: proc(stop: Inspect_Stop) -> bool {
	w := stop.worker
	if w == nil {return false}
	sync.mutex_lock(&w.mutex)
	defer sync.mutex_unlock(&w.mutex)
	return w.stop || !tc.inspect_current(w.wanted, stop.stamp)
}

inspect_add :: proc(p: ^Inspect_Page, text: string, target := tc.Inspect_Key{}, cursor: i64 = 0) -> bool {
	if p.allocation_failed || p.count >= len(p.rows) {return false}
	variable: [INSPECT_TEXT]u8
	n := inspect_escape(variable[:], text)
	cloned, err := strings.clone(string(variable[:n]), p.allocator)
	if err != nil || len(cloned) != n {
		p.allocation_failed = true
		return false
	}
	p.rows[p.count] = {target, cursor, cloned}
	p.count += 1
	return true
}

// Encode terminal controls and invalid scalars before filtering or painting.
// Normal clusters are kept whole at the page byte boundary. Neko then clips
// them by display cells at the current terminal width.
@(private)
inspect_escape :: proc(buf: []u8, text: string) -> int {
	used := 0
	iterator := utf8.decode_grapheme_iterator_make(text)
	for cluster, _ in utf8.decode_grapheme_iterate(&iterator) {
		escaped: [128]u8
		n := 0
		for r in cluster {
			control := r < 0x20 || (r >= 0x7f && r <= 0x9f) ||
				(r >= 0x2028 && r <= 0x202e) || (r >= 0x2066 && r <= 0x2069) ||
				r == 0x61c || r == 0x200e || r == 0x200f || r == 0xfeff || r == utf8.RUNE_ERROR
			if control {
				if n > len(escaped) - 8 {n = len(escaped) + 1; break}
				hex := "0123456789abcdef"
				escaped[n], escaped[n + 1] = '\\', 'u'
				for j in 0 ..< 6 {escaped[n + 2 + j] = hex[(u32(r) >> u32(20 - 4 * j)) & 15]}
				n += 8
			} else {
				bytes, width := utf8.encode_rune(r)
				if width > len(escaped) - n {n = len(escaped) + 1; break}
				copy(escaped[n:n + width], bytes[:width])
				n += width
			}
		}
		if n > len(escaped) {continue}
		if n > len(buf) - used {break}
		copy(buf[used:used + n], escaped[:n])
		used += n
	}
	return used
}

@(private)
inspect_clear :: proc(p: ^Inspect_Page) {
	for i in 0 ..< p.count {delete(p.rows[i].text, p.allocator)}
	p.count = 0
}

@(private)
Inspect_Result :: struct {
	stamp: tc.Inspect_Stamp,
	page: ^Inspect_Page,
}

@(private)
inspect_release :: proc(p: ^Inspect_Page) {
	if p == nil {return}
	a := p.allocator
	inspect_clear(p)
	free(p, a)
}

@(private)
Inspect_Worker :: struct {
	source: Inspect_Source,
	mutex: sync.Mutex,
	changed: sync.Cond,
	thread: ^thread.Thread,
	stop: bool,
	wanted, queued: tc.Inspect_Stamp,
	result: Inspect_Result,
}

@(private)
inspect_reader :: proc(w: ^Inspect_Worker) {
	for {
		sync.mutex_lock(&w.mutex)
		for !w.stop && (w.queued.ticket == 0 || w.result.stamp.ticket != 0) {
			sync.cond_wait(&w.changed, &w.mutex)
		}
		if w.stop {
			sync.mutex_unlock(&w.mutex)
			return
		}
		stamp := w.queued
		w.queued = {}
		sync.mutex_unlock(&w.mutex)

		// A thread-local heap page is moved through the result slot to the UI.
		cancel := Inspect_Stop{w, stamp}
		if inspect_stopped(cancel) {continue}
		page, err := new(Inspect_Page)
		if err == nil {
			page.allocator = context.allocator
			page.status = w.source.read(w.source.user, stamp, cancel, page)
			if page.allocation_failed {page.status = .Failed}
			#partial switch page.status {
			case .Ready, .Truncated:
				if page.count == 0 && page.status == .Ready {page.status = .Empty}
			case:
				inspect_clear(page)
			}
		}
		free_all(context.temp_allocator)

		sync.mutex_lock(&w.mutex)
		publish := !w.stop && tc.inspect_current(w.wanted, stamp)
		if publish {w.result = {stamp, page}}
		sync.mutex_unlock(&w.mutex)
		if !publish {inspect_release(page)}
	}
}

@(private)
inspect_start :: proc(w: ^Inspect_Worker) -> bool {
	if w.source.read == nil {return false}
	w.stop = false
	// lifetime: run_inspect owns w until inspect_join destroys this thread.
	w.thread = thread.create_and_start_with_poly_data(w, inspect_reader)
	return w.thread != nil
}

@(private)
inspect_join :: proc(w: ^Inspect_Worker) {
	if w.thread == nil {return}
	sync.mutex_lock(&w.mutex)
	w.stop = true
	w.wanted = {}
	sync.cond_broadcast(&w.changed)
	sync.mutex_unlock(&w.mutex)
	thread.destroy(w.thread)
	w.thread = nil
	inspect_release(w.result.page)
	w.result = {}
	w.queued = {}
}

@(private)
inspect_invalidate :: proc(w: ^Inspect_Worker, stamp: tc.Inspect_Stamp) {
	sync.mutex_lock(&w.mutex)
	w.wanted = stamp
	sync.mutex_unlock(&w.mutex)
}

@(private)
Inspect_Submit :: enum u8 {Disconnected, Full, Queued}

@(private)
inspect_submit :: proc(w: ^Inspect_Worker, stamp: tc.Inspect_Stamp) -> Inspect_Submit {
	if !sync.mutex_try_lock(&w.mutex) {return .Full}
	defer sync.mutex_unlock(&w.mutex)
	if w.thread == nil {return .Disconnected}
	if w.queued.ticket != 0 {return .Full}
	w.queued = stamp
	sync.cond_signal(&w.changed)
	return .Queued
}

@(private)
inspect_take :: proc(w: ^Inspect_Worker) -> Inspect_Result {
	if !sync.mutex_try_lock(&w.mutex) {return {}}
	defer sync.mutex_unlock(&w.mutex)
	result := w.result
	if result.stamp.ticket != 0 {
		w.result = {}
		sync.cond_signal(&w.changed)
	}
	return result
}
