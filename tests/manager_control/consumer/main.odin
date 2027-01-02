package main

// Direct consumer of the public owner and journal boundaries: it borrows the
// committed evidence of one run and prints the session's publications.
//
//   consumer ROOT RUN_ID MANAGER

import "core:fmt"
import "core:os"
import mj "../../../odin/managerjournal"
import runhost "../../../odin/runhost"

Query :: struct {
	root, manager: string,
	ok:            bool,
}

use :: proc(ctx: rawptr, evidence: ^runhost.Manager_Evidence) {
	query := cast(^Query)ctx
	journal := mj.Evidence{
		root = query.root, root_fd = evidence.root_fd, root_device = evidence.device, root_inode = evidence.inode,
		run_id = evidence.run_id, revision = evidence.revision, binding = evidence.binding,
		terminal = evidence.terminal, outstanding = evidence.outstanding, digests = evidence.digests,
	}
	after: i64
	for {
		reply := mj.read(&journal, query.manager, after, 2)
		if reply.code != .None || !reply.found {
			mj.destroy(&reply)
			return
		}
		for i in 0 ..< reply.count {
			fmt.println(reply.messages[i].id, reply.messages[i].order, reply.messages[i].status)
		}
		after = reply.next
		more := reply.has_more
		mj.destroy(&reply)
		if !more { break }
	}
	query.ok = true
}

main :: proc() {
	if len(os.args) != 4 { os.exit(2) }
	id, valid := runhost.canonical_run_id(os.args[2])
	if !valid { os.exit(2) }
	query := Query{root = os.args[1], manager = os.args[3]}
	borrowed := runhost.manager_borrow(query.root, id, use, &query, context.allocator)
	if borrowed != .Used || !query.ok { os.exit(1) }
}
