#+test
#+build darwin
package gmail

import "core:fmt"
import "core:strings"
import "core:sys/posix"
import "core:testing"

// A private directory under the isolated TMPDIR of the test run.
@(private)
make_root ::proc(t: ^testing.T) -> string {
	base := posix.getenv("TMPDIR")
	testing.expect(t, base != nil && len(string(base)) > 0)
	buf: [512]u8
	n := copy(buf[:len(buf) - 1], fmt.tprintf("%s/gmail-store.XXXXXX", string(base)))
	if base == nil || n == 0 || posix.mkdtemp(raw_data(buf[:])) == nil {
		testing.fail_now(t, "cannot create the private test directory")
	}
	return strings.clone(string(buf[:n]), context.temp_allocator)
}

@(private)
drop_root ::proc(root: string) {
	for name in ([]string{"gmail.db", "gmail.db-journal"}) {
		posix.unlink(strings.clone_to_cstring(fmt.tprintf("%s/%s", root, name), context.temp_allocator))
	}
	posix.rmdir(strings.clone_to_cstring(root, context.temp_allocator))
}

@(private)
publish ::proc(s: ^Store, key: string, c: ^Collection, ids: []string, next: string) -> Status {
	before := c.gen
	pg := Page{gen = c.gen, cursor = strings.clone(c.cursor, context.temp_allocator), items = items(..ids), next = next}
	if st := page_admit(c, .Granted, false); st != .Ok {return st}
	if st := page_commit(c, pg, .Granted, false); st != .Ok {return st}
	return store_commit(s, key, before, pg, c)
}

@(test)
store_commits_reload_and_dedup_across_restart :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	path := fmt.tprintf("%s/gmail.db", root)
	req, _ := parse({"collect", "--account", "acct1", "--q", "x"})
	key := collection_key("p1", req, context.temp_allocator)
	{
		s, st := store_open(path, true)
		testing.expect_value(t, st, Status.Ok)
		defer store_close(&s)
		testing.expect_value(t, store_create(&s, key), Status.Ok)
		testing.expect_value(t, store_create(&s, key), Status.Invalid)
		c, found, lst := store_load(&s, key, context.allocator)
		testing.expect(t, found)
		testing.expect_value(t, lst, Status.Ok)
		defer collection_destroy(&c)
		testing.expect_value(t, publish(&s, key, &c, {"A", "B"}, "p2"), Status.Ok)
	}
	// A fresh handle sees exactly the committed prefix and resumes from it.
	s, st := store_open(path, true)
	testing.expect_value(t, st, Status.Ok)
	defer store_close(&s)
	c, found, lst := store_load(&s, key, context.allocator)
	testing.expect(t, found)
	testing.expect_value(t, lst, Status.Ok)
	defer collection_destroy(&c)
	testing.expect_value(t, c.gen, u64(1))
	testing.expect_value(t, c.cursor, "p2")
	testing.expect_value(t, len(c.rows), 2)
	testing.expect_value(t, publish(&s, key, &c, {"B", "C"}, ""), Status.Ok)
	d, dfound, dst := store_load(&s, key, context.allocator)
	testing.expect(t, dfound)
	testing.expect_value(t, dst, Status.Ok)
	defer collection_destroy(&d)
	testing.expect_value(t, len(d.rows), 3)
	testing.expect(t, d.done)
	testing.expect_value(t, d.gen, u64(2))
	testing.expect_value(t, len(d.cursors), 1)
}

@(test)
store_refuses_stale_generation_without_writing :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	path := fmt.tprintf("%s/gmail.db", root)
	req, _ := parse({"collect", "--account", "acct1", "--q", "x"})
	key := collection_key("p1", req, context.temp_allocator)
	s, st := store_open(path, true)
	testing.expect_value(t, st, Status.Ok)
	defer store_close(&s)
	testing.expect_value(t, store_create(&s, key), Status.Ok)
	// Two writers load the same head. The second commit must lose.
	first, _, _ := store_load(&s, key, context.allocator)
	defer collection_destroy(&first)
	second, _, _ := store_load(&s, key, context.allocator)
	defer collection_destroy(&second)
	testing.expect_value(t, publish(&s, key, &first, {"A"}, "p2"), Status.Ok)
	testing.expect_value(t, publish(&s, key, &second, {"Z"}, "p9"), Status.Stale)
	c, found, _ := store_load(&s, key, context.allocator)
	testing.expect(t, found)
	defer collection_destroy(&c)
	testing.expect_value(t, len(c.rows), 1)
	testing.expect_value(t, c.rows[0].id, "A")
	testing.expect_value(t, c.cursor, "p2")
	testing.expect_value(t, c.gen, u64(1))
}

@(test)
store_rejects_a_foreign_or_corrupt_head :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	path := fmt.tprintf("%s/gmail.db", root)
	req, _ := parse({"collect", "--account", "acct1", "--q", "x"})
	key := collection_key("p1", req, context.temp_allocator)
	s, st := store_open(path, true)
	testing.expect_value(t, st, Status.Ok)
	defer store_close(&s)
	testing.expect_value(t, store_create(&s, key), Status.Ok)
	// Another principal or account derives another key and finds no head.
	other := collection_key("p2", req, context.temp_allocator)
	_, found, lst := store_load(&s, other, context.allocator)
	testing.expect(t, !found)
	testing.expect_value(t, lst, Status.Ok)
	// A head whose bound data differs from its key is corrupt.
	testing.expect(t, exec(&s, "UPDATE heads SET bound='tampered'"))
	_, found, lst = store_load(&s, key, context.allocator)
	testing.expect(t, !found)
	testing.expect_value(t, lst, Status.Storage)
	// A read only open of a missing file creates nothing.
	_, ost := store_open(fmt.tprintf("%s/missing.db", root), false)
	testing.expect_value(t, ost, Status.Storage)
}
