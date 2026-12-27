#+build darwin
package eventhistory

import "base:runtime"
import "core:unicode/utf8"
import policy "policy"

@(private)
Read_Mode :: enum { List, Exact }

@(private)
Scan :: struct {
	doc:      Doc,
	line:     [dynamic]u8,
	render:   [dynamic]u8,
	window:   policy.Window,
	ring:     []string,
	retained: int,
	status:   policy.Status,
	mode:     Read_Mode,
	wanted:   string, // borrowed from the caller for this read
	key_data: []u8,
	key:      policy.Receipt_Key, // views into key_data only
	has_key:  bool,
}

@(private)
keep :: proc(s: ^Scan, allocator: runtime.Allocator) -> Error {
	record := s.line[:]
	if len(record) == 0 {
		return .None
	}
	if err := doc_parse(&s.doc, record); err != .None {
		return err
	}
	receipt, ok := admit_receipt(&s.doc, s.mode == .Exact)
	if !ok {
		return .Invalid_Record
	}
	if s.mode == .Exact {
		key := policy.Receipt_Key{
			node_string(&s.doc, receipt.source_id),
			node_string(&s.doc, receipt.event_id),
			node_string(&s.doc, receipt.rule_id),
		}
		switch policy.exact_select(s.wanted, node_string(&s.doc, receipt.receipt_id), key,
			node_string(&s.doc, receipt.envelope_event), s.key, s.has_key) {
		case .Invalid: return .Bad_Id
		case .Ignore: return .None
		case .Conflict: return .Receipt_Conflict
		case .Retain:
			if !s.has_key {
				save_key(s, key, allocator) or_return
			}
		}
	} else if !policy.matches(s.status, receipt.kind) {
		return .None
	}
	clear(&s.render)
	if !render_receipt(&s.doc, receipt, s.mode == .Exact, &s.render) {
		return .Resource
	}
	slot := policy.window_push(&s.window)
	s.retained -= len(s.ring[slot])
	delete(s.ring[slot], allocator)
	s.ring[slot] = ""
	if len(s.render) > MAX_RETAINED_BYTES - s.retained {
		return .Resource
	}
	copied, alloc_err := make([]u8, len(s.render), allocator)
	if alloc_err != nil {
		return .Resource
	}
	copy(copied, s.render[:])
	s.ring[slot] = string(copied)
	s.retained += len(copied)
	return .None
}

// Each component is a view into the current decoded document. Copy the three
// separate fields into one allocation before the decoder can reuse its storage.
@(private)
save_key :: proc(s: ^Scan, key: policy.Receipt_Key, allocator: runtime.Allocator) -> Error {
	source_end := len(key.source)
	bound := len(s.doc.text)
	if source_end > bound || len(key.event) > bound - source_end {
		return .Resource
	}
	event_end := source_end + len(key.event)
	if len(key.rule) > bound - event_end {
		return .Resource
	}
	total := event_end + len(key.rule)
	data, err := make([]u8, total, allocator)
	if err != nil {
		return .Resource
	}
	copy(data[:source_end], key.source)
	copy(data[source_end:event_end], key.event)
	copy(data[event_end:], key.rule)
	s.key_data = data
	s.key = {string(data[:source_end]), string(data[source_end:event_end]), string(data[event_end:])}
	s.has_key = true
	return .None
}

// Split on LF as records arrive. Zero-length segments are skipped and a final
// record without LF is accepted.
@(private)
scan_log :: proc(fd: i32, size: u64, s: ^Scan, allocator: runtime.Allocator) -> Error {
	chunk: [32 * 1024]u8
	total := 0
	for {
		n, ok := read_some(fd, chunk[:])
		if !ok {
			return .Io
		}
		if n == 0 {
			break
		}
		if n > MAX_LOG_BYTES - total {
			return .Too_Large
		}
		total += n
		rest := chunk[:n]
		for len(rest) > 0 {
			end := 0
			for end < len(rest) && rest[end] != '\n' {
				end += 1
			}
			before := len(s.line)
			if _, e := append(&s.line, ..rest[:end]); e != nil || len(s.line) != before + end {
				return .Resource
			}
			if end == len(rest) {
				break
			}
			keep(s, allocator) or_return
			clear(&s.line)
			rest = rest[end + 1:]
		}
	}
	if u64(total) != size {
		return .Changed
	}
	return keep(s, allocator)
}

// The last `limit` matching receipts of the physical log, newest first. A
// missing log below an admitted base is an empty result.
list :: proc(root: string, status: policy.Status, limit: int, allocator := context.allocator) -> (Snapshot, Error) {
	return read_receipts(root, status, limit, .List, "", allocator)
}

// The last committed correction for the decoded ID. The caller owns the
// snapshot and destroys it with the same allocator.
lookup :: proc(root, id: string, allocator := context.allocator) -> (Snapshot, Error) {
	if !receipt_id_valid(id) {
		return {}, .Bad_Id
	}
	return read_receipts(root, .Any, 1, .Exact, id, allocator)
}

receipt_id_valid :: proc(id: string) -> bool {
	return len(id) != 0 && utf8.valid_string(id)
}

@(private)
read_receipts :: proc(root: string, status: policy.Status, limit: int, mode: Read_Mode, id: string,
	allocator: runtime.Allocator) -> (result: Snapshot, err: Error) {
	window, admitted := policy.window_init(limit)
	if !admitted {
		return {}, .Bad_Limit
	}
	dirs, absent := dirs_open(root, RECEIPTS_DIR) or_return
	defer dirs_close(&dirs)
	if absent {
		return {}, mode == .Exact ? .Receipt_Not_Found : .None
	}
	fd, before, open_err := open_leaf(dirs.data, RECEIPTS_LEAF)
	if open_err == .Missing {
		return {}, mode == .Exact ? .Receipt_Not_Found : .None
	}
	if open_err != .None {
		return {}, open_err
	}
	defer close_fd(fd)
	lock_shared(fd) or_return
	locked, ok := stat_fd(fd)
	if !ok || !regular_private(locked) || locked.inode != before.inode {
		return {}, .Changed
	}
	if locked.size > MAX_LOG_BYTES {
		return {}, .Too_Large
	}

	s := Scan{window = window, status = status, mode = mode, wanted = id}
	ring_err, line_err, render_err: runtime.Allocator_Error
	s.ring, ring_err = make([]string, limit, allocator)
	s.line, line_err = make([dynamic]u8, 0, 4096, allocator)
	s.render, render_err = make([dynamic]u8, 0, 4096, allocator)
	doc_ok := doc_init(&s.doc, allocator)
	defer {
		for row in s.ring {
			delete(row, allocator)
		}
		delete(s.key_data, allocator)
		delete(s.ring, allocator)
		delete(s.line)
		delete(s.render)
		doc_destroy(&s.doc)
	}
	if ring_err != nil || line_err != nil || render_err != nil || !doc_ok {
		return {}, .Resource
	}

	scan_err := scan_log(fd, locked.size, &s, allocator)
	before_publish()
	after, after_ok := stat_fd(fd)
	named, found, named_ok := stat_at(dirs.data, RECEIPTS_LEAF)
	stable := after_ok && named_ok && found && same_identity(after, locked) && same_identity(named, locked) &&
		dirs_unchanged(&dirs, root, RECEIPTS_DIR)
	ready := policy.publishable(scan_err == .None, stable, scan_err != .None)
	if mode == .Exact {
		switch policy.exact_finish(ready, s.has_key) {
		case .Refuse: return {}, scan_err != .None ? scan_err : .Changed
		case .Miss: return {}, .Receipt_Not_Found
		case .Release:
		}
	} else if !ready {
		return {}, scan_err != .None ? scan_err : .Changed
	}

	rows, rows_err := make([]string, s.window.count, allocator)
	if rows_err != nil {
		return {}, .Resource
	}
	for i in 0 ..< s.window.count {
		slot := policy.window_newest(s.window, i)
		rows[i] = s.ring[slot]
		s.ring[slot] = "" // ownership moves to the snapshot
	}
	return Snapshot{rows = rows}, .None
}
