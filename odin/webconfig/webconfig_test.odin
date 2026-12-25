#+test
#+build darwin
package webconfig

// Regressions over one private adopted synthetic root per test.

import "core:sys/posix"
import "core:testing"
import ca "../configadmin"
import lc "../localconfig"

@(private = "file")
Root :: struct {
	buf: [posix.PATH_MAX]u8,
	n:   int,
}

@(private = "file")
path_of :: proc(r: ^Root) -> string {
	return string(r.buf[:r.n])
}

// A NUL terminated spelling of a path plus suffix.
@(private = "file")
c_path :: proc(dst: ^[posix.PATH_MAX]u8, path, suffix: string) -> cstring {
	dst^ = {}
	n := copy(dst[:posix.PATH_MAX - 1], path)
	copy(dst[n:posix.PATH_MAX - 1], suffix)
	return cstring(raw_data(dst[:]))
}

@(private = "file")
initialize :: proc(t: ^testing.T, root: string) -> bool {
	loc, reason := lc.resolve(root, "default")
	if !testing.expect_value(t, reason, lc.Reason.None) {return false}
	_, reason = lc.init(&loc)
	return testing.expect_value(t, reason, lc.Reason.None)
}

// A canonical private directory with an initialized default profile.
@(private = "file")
fresh_root :: proc(t: ^testing.T, r: ^Root) -> bool {
	resolved: [posix.PATH_MAX]u8
	parent := posix.realpath(".raven", raw_data(resolved[:]))
	if !testing.expect(t, parent != nil) {return false}
	template: [posix.PATH_MAX]u8
	c_path(&template, string(parent), "/webconfig.XXXXXX")
	if !testing.expect(t, posix.mkdtemp(raw_data(template[:])) != nil) {return false}
	r.n = copy(r.buf[:], string(cstring(raw_data(template[:]))))
	return initialize(t, path_of(r))
}

// Publish desired settings through the real owner.
@(private = "file")
commit :: proc(t: ^testing.T, root: string, port: u16, enabled: ca.Tri) -> bool {
	txn: lc.Owner_Txn
	if !testing.expect_value(t, lc.owner_begin(root, &txn), lc.Owner_Outcome.Admit) {return false}
	defer lc.owner_end(&txn)
	txn.state.port, txn.state.enabled = port, enabled
	if !testing.expect_value(t, lc.shared_switch(txn.state, "default"), lc.Owner_Outcome.Admit) {return false}
	return testing.expect_value(t, lc.owner_commit(&txn), lc.Owner_Outcome.Admit)
}

@(test)
granted_reads_follow_each_commit_of_the_shared_owner :: proc(t: ^testing.T) {
	root: Root
	if !fresh_root(t, &root) {return}
	_, unadopted := open(path_of(&root), "default")
	testing.expect(t, !unadopted)
	if !commit(t, path_of(&root), 0, .Unset) {return}
	source, ok := open(path_of(&root), "default")
	if !testing.expect(t, ok) {return}
	first, first_ok := read(source)
	testing.expect(t, first_ok && first.port == ca.DEFAULT_PORT && !first.enabled && first.revision > 0)
	again, _ := read(source)
	testing.expect_value(t, again, first)
	if !commit(t, path_of(&root), 4100, .True) {return}
	second, second_ok := read(source)
	testing.expect(t, second_ok && second.port == 4100 && second.enabled && second.revision == first.revision + 1)
	_, other := open(path_of(&root), "team")
	testing.expect(t, !other)
}

@(test)
granted_reads_refuse_a_replaced_or_unsafe_root :: proc(t: ^testing.T) {
	root: Root
	if !fresh_root(t, &root) || !commit(t, path_of(&root), 4100, .True) {return}
	source, ok := open(path_of(&root), "default")
	if !testing.expect(t, ok) {return}

	name_buf, kept_buf: [posix.PATH_MAX]u8
	name := c_path(&name_buf, path_of(&root), "")
	kept := c_path(&kept_buf, path_of(&root), ".kept")
	testing.expect(t, posix.chmod(name, {.IRUSR, .IWUSR, .IXUSR, .IRGRP, .IXGRP}) == .OK)
	_, loose := read(source)
	testing.expect(t, !loose)
	testing.expect(t, posix.chmod(name, {.IRUSR, .IWUSR, .IXUSR}) == .OK)
	_, restored := read(source)
	testing.expect(t, restored)

	// Another adopted root under the same name is not the pinned one.
	testing.expect(t, posix.rename(name, kept) == 0)
	testing.expect(t, posix.mkdir(name, {.IRUSR, .IWUSR, .IXUSR}) == .OK)
	if !initialize(t, path_of(&root)) || !commit(t, path_of(&root), 4100, .True) {return}
	_, replaced := read(source)
	testing.expect(t, !replaced)
}
