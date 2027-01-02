#+build darwin
package memorycli

import store "../memory/store"
import "core:mem"

// One snapshot or restore command. The complete result is built in memory and
// verified by the store before the first byte reaches stdout.
run_snapshot :: proc(req: Request, out: ^Out, s: Streams, allocator: mem.Allocator) -> int {
	switch req.cmd {
	case .Snapshot_Capture:
		h, err := store.snapshot_capture(req.store, req.scope, req.id, req.expected, req.delivery, req.expires, allocator)
		if err != .None {
			return fail(s, err)
		}
		out_header(out, &h)
		return finish_out(out, s)
	case .Snapshot_List:
		epoch, rows, err := store.snapshot_list(req.store, req.scope, req.after, req.limit, allocator)
		if err != .None {
			return fail(s, err)
		}
		defer store.destroy_headers(rows, allocator)
		out_str(out, "epoch\t")
		out_u64(out, epoch)
		out_str(out, "\n")
		for i in 0 ..< len(rows) {
			out_header(out, &rows[i])
		}
		return finish_out(out, s)
	case .Snapshot_Inspect:
		h, members, err := store.snapshot_inspect(req.store, req.scope, req.id, allocator)
		if err != .None {
			return fail(s, err)
		}
		defer store.destroy_entries(members, allocator)
		out_header(out, &h)
		for i in 0 ..< len(members) {
			out_member(out, &members[i])
		}
		return finish_out(out, s)
	case .Restore:
		res, err := store.snapshot_restore(req.store, req.scope, req.id, req.expected, req.delivery, allocator)
		if err != .None {
			return fail(s, err)
		}
		out_str(out, req.id)
		out_str(out, "\t")
		out_u64(out, res.expected)
		out_str(out, "\t")
		out_u64(out, res.committed)
		out_str(out, "\t")
		out_u64(out, res.changed)
		out_str(out, "\n")
		return finish_out(out, s)
	case .Get, .Put, .Update, .Delete, .History, .Diff, .Snapshot, .Snapshot_Get, .Pin, .Unpin, .Stage, .Release, .Rebuild, .Query, .Gc:
	}
	return fail(s, .Io)
}
