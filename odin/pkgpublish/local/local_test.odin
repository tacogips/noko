#+test
#+build darwin
package pkgpublish_local

import "core:strings"
import "core:sys/posix"
import "core:testing"

// A private folder below TMPDIR with a source package tree and a registry.
@(private = "file")
fixture :: proc(t: ^testing.T) -> (base, source, registry: string) {
	template := strings.concatenate({string(posix.getenv("TMPDIR")), "/pkgpublish.XXXXXX"})
	buf := make([]u8, len(template) + 1)
	copy(buf, template)
	testing.expect(t, posix.mkdtemp(raw_data(buf)) != nil)
	resolved: [posix.PATH_MAX]u8
	testing.expect(t, posix.realpath(cstring(raw_data(buf)), raw_data(resolved[:])) != nil)
	base = strings.clone(string(cstring(raw_data(resolved[:]))))
	source = strings.concatenate({base, "/source"})
	registry = strings.concatenate({base, "/registry"})
	for dir in ([]string{source, registry, strings.concatenate({source, "/.git"}), strings.concatenate({source, "/bin"})}) {
		testing.expect(t, posix.mkdir(cstr(dir), mode_bits(0o755)) == .OK, dir)
	}
	return
}

@(private = "file")
put_file :: proc(t: ^testing.T, folder, name, content: string, mode: u16) {
	fd := open_absolute(folder)
	defer close_fd(fd)
	_, ok := create_file(fd, name, transmute([]u8)content, mode)
	testing.expect(t, ok, name)
}

@(private = "file")
entries :: proc(path: string) -> []string {
	fd := open_absolute(path)
	defer close_fd(fd)
	names, _ := list_dir(fd)
	return names
}

@(private = "file")
discard :: proc(base: string) {
	slash := strings.last_index_byte(base, '/')
	parent := open_absolute(base[:slash])
	defer close_fd(parent)
	remove_tree(parent, base[slash + 1:], 0)
}

@(test)
staging_omits_vcs_data_and_rollback_leaves_nothing :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	base, source, registry := fixture(t)
	defer discard(base)
	put_file(t, strings.concatenate({source, "/.git"}), "config", "secret", 0o644)
	put_file(t, strings.concatenate({source, "/bin"}), "tool", "#!/bin/sh\n", 0o755)

	r, err := open(registry)
	defer close(&r)
	testing.expect_value(t, err, "")
	staged, problem := stage(&r, source, "sample")
	testing.expect_value(t, problem, "")
	testing.expect_value(t, len(entries(staged)), 1)
	tool_dir := open_absolute(strings.concatenate({staged, "/bin"}))
	tool, _ := stat_at(tool_dir, "tool")
	close_fd(tool_dir)
	testing.expect_value(t, tool.mode & 0o777, u32(0o755))
	testing.expect_value(t, stage_record(&r, "{}\n"), "")
	testing.expect_value(t, install(&r), "")
	there, _ := occupied(&r, "sample")
	testing.expect(t, there)
	testing.expect(t, rollback(&r))
	testing.expect_value(t, len(entries(registry)), 0)
}

@(test)
rollback_restores_the_prior_index :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	base, source, registry := fixture(t)
	defer discard(base)
	put_file(t, registry, "registry-index.json", "prior\n", 0o644)

	r, err := open(registry)
	defer close(&r)
	testing.expect_value(t, err, "")
	_, problem := stage(&r, source, "sample")
	testing.expect_value(t, problem, "")
	testing.expect_value(t, stage_record(&r, "{}\n"), "")
	testing.expect_value(t, install(&r), "")
	testing.expect_value(t, publish_index(&r, "next\n"), "")
	testing.expect(t, rollback(&r))
	data, ok := read_file(r.root, "registry-index.json", INDEX_LIMIT)
	testing.expect(t, ok)
	testing.expect_value(t, string(data), "prior\n")
	testing.expect_value(t, len(entries(registry)), 1)
}

@(test)
linked_roots_markers_and_writers_are_refused :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	base, source, registry := fixture(t)
	defer discard(base)
	linked := strings.concatenate({base, "/linked"})
	testing.expect(t, posix.symlink(cstr(registry), cstr(linked)) == .OK)
	through, err := open(linked)
	close(&through)
	testing.expect_value(t, err, "cannot open the registry checkout")

	first, first_err := open(registry)
	defer close(&first)
	testing.expect_value(t, first_err, "")
	second, second_err := open(registry)
	close(&second)
	testing.expect_value(t, second_err, "registry is busy")

	marker := strings.concatenate({source, "-marker"})
	testing.expect(t, posix.mkdir(cstr(marker), mode_bits(0o755)) == .OK)
	put_file(t, marker, ".git", "gitdir: elsewhere\n", 0o644)
	worktree, worktree_err := open(marker)
	close(&worktree)
	testing.expect_value(t, worktree_err, "unsupported registry checkout")
}
