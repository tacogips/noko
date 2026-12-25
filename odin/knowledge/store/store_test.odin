#+test
#+build darwin
package knowledgestore

import "core:testing"

@(private = "file")
private_file :: proc(inode: u64, links: u64 = 1) -> Meta {
	return Meta{device = 7, inode = inode, links = links, size = 10, uid = 501, mode = 0o100600}
}

@(test)
replacement_by_distinct_private_inode_is_proven :: proc(t: ^testing.T) {
	testing.expect(t, replaced(1, private_file(1, 0), private_file(2), true, 7, 501), "unlinked held descriptor")
	testing.expect(t, replaced(1, private_file(2), private_file(3), true, 7, 501), "held already replaced once")
}

@(test)
unlinked_same_inode_needs_a_distinct_valid_replacement :: proc(t: ^testing.T) {
	testing.expect(t, replaced(1, private_file(1, 0), private_file(2), true, 7, 501), "renamed over after open")
	testing.expect(t, !replaced(1, private_file(1, 0), private_file(1), true, 7, 501), "same inode is no replacement")
	testing.expect(t, !replaced(1, private_file(1, 0), private_file(2), false, 7, 501), "name removed")
	testing.expect(t, !replaced(1, private_file(1, 0), private_file(2, 2), true, 7, 501), "hard linked replacement")
	testing.expect(t, !private_regular(Meta{device = 7, inode = 0, uid = 501, mode = 0o100600}, 7, 501), "zero inode")
	testing.expect(t, private_regular(private_file(1, 0), 7, 501), "link count is the caller's concern")
}

@(test)
replacement_fails_closed_otherwise :: proc(t: ^testing.T) {
	cur := private_file(2)
	testing.expect(t, !replaced(1, private_file(1), private_file(1), true, 7, 501), "same inode is no replacement")
	testing.expect(t, !replaced(1, private_file(1), cur, false, 7, 501), "missing name")
	bad := cur
	bad.mode = 0o100644
	testing.expect(t, !replaced(1, private_file(1), bad, true, 7, 501), "wrong permissions")
	bad = cur
	bad.uid = 0
	testing.expect(t, !replaced(1, private_file(1), bad, true, 7, 501), "wrong owner")
	bad = cur
	bad.links = 2
	testing.expect(t, !replaced(1, private_file(1), bad, true, 7, 501), "hard linked replacement")
	bad = cur
	bad.device = 8
	testing.expect(t, !replaced(1, private_file(1), bad, true, 7, 501), "foreign device")
	held := private_file(1)
	held.mode = 0o100666
	testing.expect(t, !replaced(1, held, cur, true, 7, 501), "held file not private")
	testing.expect(t, !replaced(1, private_file(1, 2), cur, true, 7, 501), "held file hard linked")
	held = private_file(1)
	held.mode = 0o120600
	testing.expect(t, !replaced(1, held, cur, true, 7, 501), "held link")
}
