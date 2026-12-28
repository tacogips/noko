#+build darwin
package main

import rs "../../research"
import "../../runhost"

@(private)
research_read_run :: proc(root: string, id: u64, buffer: []u8) -> (rs.Run_Stamp, bool) {
	run_id, inode, revision, head, binding, size, ok := runhost.research_run_read(root, id, buffer)
	if !ok {return {}, false}
	return {id = run_id, inode = inode, revision = revision, head = head, binding = binding, size = size}, true
}
