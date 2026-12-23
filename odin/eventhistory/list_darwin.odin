#+build darwin
package eventhistory

import "base:runtime"
import policy "policy"

@(private)
Scan :: struct {
	doc:      Doc,
	line:     [dynamic]u8,
	render:   [dynamic]u8,
	window:   policy.Window,
	ring:     []string,
	retained: int,
	status:   policy.Status,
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
	receipt, ok := admit_receipt(&s.doc)
	if !ok {
		return .Invalid_Record
	}
	if !policy.matches(s.status, receipt.kind) {
		return .None
	}
	clear(&s.render)
	if !render_receipt(&s.doc, receipt, &s.render) {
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
list :: proc(root: string, status: policy.Status, limit: int, allocator := context.allocator) -> (result: Snapshot, err: Error) {
	window, admitted := policy.window_init(limit)
	if !admitted {
		return {}, .Bad_Limit
	}
	dirs, absent := dirs_open(root, RECEIPTS_DIR) or_return
	defer dirs_close(&dirs)
	if absent {
		return {}, .None
	}
	fd, before, open_err := open_leaf(dirs.data, RECEIPTS_LEAF)
	if open_err == .Missing {
		return {}, .None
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

	s := Scan{window = window, status = status}
	ring_err, line_err, render_err: runtime.Allocator_Error
	s.ring, ring_err = make([]string, limit, allocator)
	s.line, line_err = make([dynamic]u8, 0, 4096, allocator)
	s.render, render_err = make([dynamic]u8, 0, 4096, allocator)
	doc_ok := doc_init(&s.doc, allocator)
	defer {
		for row in s.ring {
			delete(row, allocator)
		}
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
	if !policy.publishable(scan_err == .None, stable, scan_err != .None) {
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
