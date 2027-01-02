#+test

package imagenative

import "core:testing"

@(test)
read_create_sibling_order_and_stable_stat_parity :: proc(t: ^testing.T) {
	f := Create_Test_Fixture{}
	s: Create_Test_Script
	c: Read_Checks
	create_test_init(&f, &s, &c)
	unsigned_tail, prefix, longer, upper, duplicate: Held_Metadata_Sibling
	unsigned_tail.name[0], prefix.name[0], upper.name[0], duplicate.name[0] = 0xfe, 'a', 'A', 'a'
	longer.name[0], longer.name[1] = 'a', 'a'
	prefix.stat.st_dev, longer.stat.st_dev, upper.stat.st_dev, unsigned_tail.stat.st_dev = 1, 1, 1, 1
	prefix.stat.st_ino, duplicate.stat.st_ino = 7, 9
	rows := [5]Held_Metadata_Sibling{unsigned_tail, longer, prefix, upper, duplicate}
	legacy := rows
	testing.expect_value(t, held_metadata_sort_siblings(legacy[:], context.allocator, false, nil), Held_Metadata_Failure{})
	testing.expect_value(t, held_metadata_sort_siblings(rows[:], context.allocator, true, &c), Held_Metadata_Failure{})
	testing.expect_value(t, rows, [5]Held_Metadata_Sibling{upper, prefix, duplicate, longer, unsigned_tail})
	testing.expect_value(t, rows, legacy)

	unique := [4]Held_Metadata_Sibling{upper, prefix, longer, unsigned_tail}
	match := unique
	testing.expect_value(t, held_metadata_same_siblings(unique[:], match[:], 1, true, &c), .None)
	match[1].stat.st_gen += 1
	create_test_init(&f, &s, &c)
	s.stop_at = 2
	testing.expect_value(t, held_metadata_same_siblings(unique[:], match[:], 1, true, &c), .Identity)
	testing.expect_value(t, s.samples, 1)
	testing.expect_value(t, s.latch, engine_ok())
	create_test_init(&f, &s, &c)
	duplicate.stat.st_dev = 1
	pair := [2]Held_Metadata_Sibling{prefix, duplicate}
	testing.expect_value(t, held_metadata_same_siblings(pair[:], pair[:], 1, true, &c), .Identity)

	// Both historical parent-link conventions and their count bounds.
	testing.expect(t, held_metadata_parent_links(274, 275, 272, 1, .File))
	testing.expect(t, held_metadata_parent_links(3, 3, 272, 1, .File))
	testing.expect(t, held_metadata_parent_links(3, 4, 272, 1, .Directory))
	testing.expect(t, !held_metadata_parent_links(274, 4, 272, 1, .Directory))
	testing.expect(t, held_metadata_parent_links(3, 3, u64(max(u16)) + 1, 1, .File))
}
