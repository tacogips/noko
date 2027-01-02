#+build darwin
package workcli

// Darwin host of the deliverable actions. A record reads its whole frame from
// standard input before any lock is taken. The directory walk, the store open
// and the checked writes follow the other work actions. Nothing is created
// outside the private work root and nothing is read from a user supplied path.

import dstore "../workdeliverables/store"
import wd "../workdeliverables"
import "core:c"
import "core:sys/posix"

// Read standard input through EOF with a hard bound. Overflow, a read error
// and an empty stream fail. The result belongs to the caller.
@(private)
read_stdin :: proc(limit: int) -> (data: []u8, why: wd.Reason) {
	buf := make([dynamic]u8, 0, 4096)
	chunk: [4096]u8
	interrupted := 0
	for {
		n := posix.read(posix.FD(0), &chunk[0], c.size_t(len(chunk)))
		if n < 0 {
			if host_errno()^ == EINTR && interrupted < 64 {
				interrupted += 1
				continue
			}
			delete(buf)
			return nil, .IO
		}
		if n == 0 {break}
		got := int(n)
		if got > limit - len(buf) {
			delete(buf)
			return nil, .Limit
		}
		if _, err := append(&buf, ..chunk[:got]); err != .None {
			delete(buf)
			return nil, .Out_Of_Memory
		}
	}
	return buf[:], .None
}

@(private)
fail_with :: proc(p: ^Deliverable_Parsed, rep: ^Deliverable_Report, why: wd.Reason, out: ^Buffer) -> int {
	rep.outcome = outcome_of_deliverable(why)
	rep.reason = wd.reason_slug(why)
	render_deliverable(rep, p.json, out)
	return exit_code(rep.outcome)
}

@(private)
item_of_store :: proc(i: dstore.Item) -> Deliverable_Item {
	return Deliverable_Item{id = i.id, seq = i.seq, kind = i.kind, digest = i.digest, length = i.length, version = i.version}
}

// Run one admitted action against the selected private work directory.
run_deliverable :: proc(p: ^Deliverable_Parsed, rep: ^Deliverable_Report, out: ^Buffer) -> int {
	data: []u8
	defer delete(data)
	meta, payload: []u8
	if p.op == .Record {
		rdata, rwhy := read_stdin(MAX_FRAME)
		if rwhy != .None {return fail_with(p, rep, rwhy, out)}
		data = rdata
		m, pl, fwhy := frame_split(data)
		switch fwhy {
		case .None:
		case .Too_Large: return fail_with(p, rep, .Limit, out)
		case .Truncated, .Bad_Length, .Empty_Payload: return fail_with(p, rep, .Invalid, out)
		}
		meta, payload = m, pl
	}

	dir, derr := open_dir(p.store)
	switch derr {
	case .None:
	case .Missing:
		rep.outcome, rep.reason = .Io, "store_missing"
		render_deliverable(rep, p.json, out)
		return exit_code(rep.outcome)
	case .Unsafe: return fail_with(p, rep, .Unsafe, out)
	case .IO: return fail_with(p, rep, .IO, out)
	}
	h, owhy := dstore.open(dir, context.allocator)
	posix.close(posix.FD(dir))
	if owhy != .None {return fail_with(p, rep, owhy, out)}
	defer dstore.close(h)

	switch p.op {
	case .Record:
		res := dstore.record(h, dstore.Record_Request{fence = p.fence, expected_version = p.cap.expected, meta = meta, payload = payload})
		if res.has_id {
			rep.has_item = true
			rep.item = Deliverable_Item{id = res.id, seq = res.seq, kind = res.kind, digest = res.digest, length = res.length, version = res.version}
			rep.duplicate, rep.checkpoint = res.duplicate, res.checkpoint_failed
		}
		if res.reason == .None {
			rep.has_board, rep.board = true, res.version
			rep.outcome = .Ok
			render_deliverable(rep, p.json, out)
			return 0
		}
		if res.reason != .Indeterminate {
			rep.has_item = false
			rep.has_board, rep.board = res.version != 0, res.version
		}
		return fail_with(p, rep, res.reason, out)
	case .List:
		res := dstore.list(h, dstore.List_Request{fence = p.fence, after = p.after, limit = p.limit})
		defer dstore.list_release(&res, context.allocator)
		if res.reason != .None {return fail_with(p, rep, res.reason, out)}
		items, ierr := make([]Deliverable_Item, len(res.items))
		if ierr != .None {return fail_with(p, rep, .Out_Of_Memory, out)}
		defer delete(items)
		for it, i in res.items {items[i] = item_of_store(it)}
		rep.items, rep.more, rep.high = items, res.more, res.high
		rep.has_board, rep.board = true, res.version
		rep.outcome = len(items) == 0 ? Outcome.Empty : Outcome.Ok
		render_deliverable(rep, p.json, out)
		return 0
	case .Verify:
		res := dstore.verify(h, dstore.Verify_Request{fence = p.fence, id = p.id, export = p.export})
		defer dstore.verify_release(&res, context.allocator)
		if res.reason != .None {return fail_with(p, rep, res.reason, out)}
		if p.export {
			// The staged bytes are the whole result. Nothing else is written.
			put(out, string(res.payload))
			return 0
		}
		rep.has_item, rep.item = true, item_of_store(res.item)
		rep.has_board, rep.board = true, res.version
		rep.outcome = .Ok
		render_deliverable(rep, p.json, out)
		return 0
	}
	return fail_with(p, rep, .Invalid, out)
}
