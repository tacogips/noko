#+build darwin
// `package pack`: capture the whole authored tree, admit its package, write the
// archive into staging and verify it again from the staged bytes.
package pkgcli

import "core:crypto/sha2"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:sys/posix"
import zip "../pkgarchive"
import view "../pkgview"

@(private)
PATH_STORAGE_LIMIT :: u64(64) << 20
@(private)
ARCHIVE_SUFFIX :: ".nokopkg"
@(private)
NOKO_MANIFEST :: "noko-package.json"
@(private)
MARKERS := [3]string{NOKO_MANIFEST, "riela-package.json", "noko-plugin.toml"}

@(private)
Member :: struct {
	raw, path: string, // on-disk relative path and NFC path
	meta:      Meta,
	directory: bool,
}

@(private)
Tree :: struct {
	members:      [dynamic]Member,
	seen:         map[string]bool,
	stamp:        strings.Builder,
	total, names: u64,
	visited:      int,
}

// Every entry is checked, including version control content that is omitted.
@(private)
walk_tree :: proc(t: ^Tree, fd: i32, prefix: string, depth: int, omitted: bool) -> string {
	names, ok := list_dir(fd)
	if !ok {return "cannot read package directory"}
	for name in names {
		t.visited += 1
		if t.visited > ENTRY_LIMIT {return "package has too many entries"}
		if depth >= DEPTH_LIMIT {return "package tree is too deep"}
		rel := name if prefix == "" else strings.concatenate({prefix, "/", name})
		if !view.safe_inventory_path(rel) {return "unsafe package path"}
		path, normal := nfc(rel)
		if !normal || !view.safe_inventory_path(path) {return "unsupported package path encoding"}
		t.names += u64(len(rel) + len(path))
		if t.names > PATH_STORAGE_LIMIT {return "package paths are too large"}
		if path in t.seen {return "duplicate normalized package path"}
		t.seen[path] = true
		m, found := stat_at(fd, name)
		if found != .Found {return "package changed while reading"}
		fmt.sbprintf(&t.stamp, "%q %d %d %d %d %d %d\n", rel, m.ino, m.mode, m.size, m.mtime, m.mtime_ns, m.links)
		skip := omitted || name == ".git" || name == ".hg" || name == ".svn"
		if is_dir(m) {
			if !skip {append(&t.members, Member{rel, path, m, true})}
			child := open_dir_at(fd, name)
			if child < 0 {return "package changed while reading"}
			problem := walk_tree(t, child, rel, depth + 1, skip)
			close_fd(child)
			if problem != "" {return problem}
		} else if is_reg(m) {
			if m.size > FILE_LIMIT || TOTAL_LIMIT - t.total < m.size {return "package is too large"}
			t.total += m.size
			if !skip {append(&t.members, Member{rel, path, m, false})}
		} else {
			return "unsupported package entry"
		}
	}
	return ""
}

@(private)
capture_tree :: proc(source: string) -> (t: Tree, root: Meta, err: string) {
	t.stamp = strings.builder_make()
	fd, found := open_dir(source)
	if found != .Found {return t, root, "cannot open package directory"}
	defer close_fd(fd)
	ok: bool
	root, ok = fd_meta(fd)
	if !ok {return t, root, "cannot read package directory"}
	fmt.sbprintf(&t.stamp, "root %d %d\n", root.dev, root.ino)
	err = walk_tree(&t, fd, "", 0, false)
	return
}

@(private)
find_member :: proc(t: Tree, raw: string) -> (Member, bool) {
	for m in t.members {
		if m.raw == raw {return m, true}
	}
	return {}, false
}

@(private)
marked :: proc(t: Tree, folder: string) -> (bool, string) {
	found := false
	for marker in MARKERS {
		raw := marker if folder == "" else strings.concatenate({folder, "/", marker})
		m, ok := find_member(t, raw)
		if !ok {continue}
		if m.directory {return false, "unsafe package manifest"}
		found = true
	}
	return found, ""
}

// A direct marker wins. Otherwise exactly one folder, ignoring top level Apple
// metadata, must hold one.
@(private)
package_wrapper :: proc(t: Tree) -> (string, string) {
	direct, problem := marked(t, "")
	if problem != "" {return "", problem}
	if direct {return "", ""}
	wrapper := ""
	for m in t.members {
		if !m.directory || m.raw == "__MACOSX" || strings.index_byte(m.raw, '/') >= 0 {continue}
		if wrapper != "" {return "", "ambiguous package root"}
		wrapper = m.raw
	}
	if wrapper == "" {return "", "missing manifest"}
	inner, unsafe := marked(t, wrapper)
	if unsafe != "" {return "", unsafe}
	if !inner {return "", "missing manifest"}
	return wrapper, ""
}

// Validation shared with `package validate`, plus the limits of new output.
@(private)
admit_for_archive :: proc(path: string) -> (p: Package, err: string) {
	p, err = validate_package(path)
	if err != "" {return}
	fd, found := open_dir(path)
	if found != .Found {return p, "cannot open package directory"}
	defer close_fd(fd)
	data, _, result := read_at(fd, NOKO_MANIFEST, MANIFEST_LIMIT)
	if result != .Found {return p, "unsupported Riela package"}
	v, ok := parse_json(data)
	if !ok {return p, invalid("malformed JSON")}
	_, checksum := get(v, "checksum")
	_, algorithm := get(v, "checksumAlgorithm")
	if checksum || algorithm {return p, "unsupported legacy checksum"}
	return p, ""
}

@(private)
File_Stream :: struct {
	fd:   i32,
	hash: sha2.Context_256,
}

@(private)
fd_read :: proc(data: rawptr, offset: u64, into: []u8) -> bool {
	f := (^File_Stream)(data)
	done := 0
	for done < len(into) {
		rest := len(into) - done
		n := posix.pread(posix.FD(f.fd), raw_data(into[done:]), uint(rest), posix.off_t(offset + u64(done)))
		if n <= 0 {return false}
		done += int(n)
	}
	return true
}

// Sequential reads of the writer also feed the capture hash.
@(private)
hashing_read :: proc(data: rawptr, offset: u64, into: []u8) -> bool {
	if !fd_read(data, offset, into) {return false}
	sha2.update(&(^File_Stream)(data).hash, into)
	return true
}

@(private)
fd_write :: proc(data: rawptr, bytes: []u8) -> bool {
	return write_all((^File_Stream)(data).fd, string(bytes))
}

@(private)
fd_patch :: proc(data: rawptr, offset: u64, bytes: []u8) -> bool {
	n := posix.pwrite(posix.FD((^File_Stream)(data).fd), raw_data(bytes), uint(len(bytes)), posix.off_t(offset))
	return int(n) == len(bytes)
}

@(private)
hash_chunk :: proc(data: rawptr, chunk: []u8) -> bool {
	sha2.update((^sha2.Context_256)(data), chunk)
	return true
}

@(private)
frame_chunk :: proc(data: rawptr, chunk: []u8) -> bool {
	view.frame_content((^view.Framer)(data), chunk)
	return true
}

@(private)
keep_chunk :: proc(data: rawptr, chunk: []u8) -> bool {
	buffer := (^[dynamic]u8)(data)
	if u64(len(buffer^) + len(chunk)) > MANIFEST_LIMIT {return false}
	_, err := append(buffer, ..chunk)
	return err == nil
}

@(private)
Packing :: struct {
	source, wrapper: string,
	tree:            Tree,
	digests:         [][32]u8, // captured content hash per member
	admitted:        Package,
}

@(private)
write_member :: proc(p: ^Packing, w: ^zip.Writer, root: i32, index: int) -> string {
	m := p.tree.members[index]
	mode := m.meta.mode & 0o777
	if m.directory {
		return "" if zip.add_directory(w, m.raw, mode) else "cannot write package archive"
	}
	dir, name := open_parent(root, m.raw)
	if dir < 0 {return "package changed while reading"}
	defer close_fd(dir)
	fd := i32(posix.openat(posix.FD(dir), cstr(name), {.NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if fd < 0 {return "package changed while reading"}
	defer close_fd(fd)
	before, ok := fd_meta(fd)
	if !ok || before != m.meta {return "package changed while reading"}
	stream := File_Stream{fd = fd}
	sha2.init_256(&stream.hash)
	if !zip.add_file(w, m.raw, mode, {&stream, hashing_read, m.meta.size}) {return "cannot write package archive"}
	sha2.final(&stream.hash, p.digests[index][:])
	after, still := fd_meta(fd)
	return "" if still && after == m.meta else "package changed while reading"
}

@(private)
Staged_File :: struct {
	path:  string, // NFC path below the package root
	entry: zip.Entry,
}

// Recompute the package digest and definitions from the staged bytes alone.
@(private)
verify_package :: proc(p: ^Packing, source: zip.Source, entries: []zip.Entry) -> bool {
	prefix := "" if p.wrapper == "" else strings.concatenate({p.wrapper, "/"})
	files := make([dynamic]Staged_File)
	manifest_data := make([dynamic]u8)
	for e in entries {
		if e.directory || !strings.has_prefix(e.name, prefix) {continue}
		rel := e.name[len(prefix):]
		if rel == NOKO_MANIFEST {
			if !zip.extract(source, e, {&manifest_data, keep_chunk}) {return false}
			continue
		}
		if rel == "riela-package.json" {continue}
		ignored := false
		rest := rel
		for {
			slash := strings.index_byte(rest, '/')
			if view.ignored_name(rest if slash < 0 else rest[:slash]) {ignored = true}
			if slash < 0 {break}
			rest = rest[slash + 1:]
		}
		if ignored {continue}
		path, normal := nfc(rel)
		if !normal {return false}
		append(&files, Staged_File{path, e})
	}
	manifest, problem := decode_manifest(manifest_data[:])
	if problem != "" {return false}
	slice.sort_by(files[:], proc(a, b: Staged_File) -> bool {return a.path < b.path})
	f: view.Framer
	view.frame_begin(&f, manifest.meta, u64(len(files)))
	for file in files {
		view.frame_file(&f, file.path, file.entry.mode & 0o100 != 0, file.entry.size)
		if !zip.extract(source, file.entry, {&f, frame_chunk}) {return false}
	}
	digest := view.frame_finish(&f)
	if digest != manifest.digest || digest != p.admitted.digest {return false}
	if len(manifest.selections) != len(p.admitted.definitions) {return false}
	for d in p.admitted.definitions {
		want := "workflow.json" if d.path == "" else strings.concatenate({d.path, "/workflow.json"})
		data := make([dynamic]u8)
		for file in files {
			if file.entry.name[len(prefix):] == want {
				if !zip.extract(source, file.entry, {&data, keep_chunk}) {return false}
			}
		}
		v, ok := parse_json(data[:])
		if !ok || text_of(v, "id") != d.id {return false}
	}
	return true
}

@(private)
verify_archive :: proc(p: ^Packing, fd: i32) -> bool {
	m, ok := fd_meta(fd)
	if !ok {return false}
	stream := File_Stream{fd = fd}
	source := zip.Source{&stream, fd_read, m.size}
	entries, parsed := zip.read_entries(source, ENTRY_LIMIT)
	if !parsed || len(entries) != len(p.tree.members) {return false}
	for e, i in entries {
		member := p.tree.members[i]
		if e.name != member.raw || e.directory != member.directory || e.mode != member.meta.mode & 0o777 {return false}
		if e.directory {continue}
		if e.size != member.meta.size {return false}
		ctx: sha2.Context_256
		sha2.init_256(&ctx)
		if !zip.extract(source, e, {&ctx, hash_chunk}) {return false}
		digest: [32]u8
		sha2.final(&ctx, digest[:])
		if digest != p.digests[i] {return false}
	}
	return verify_package(p, source, entries[:])
}

@(private)
pack_produce :: proc(data: rawptr, fd: i32) -> string {
	p := (^Packing)(data)
	root, found := open_dir(p.source)
	if found != .Found {return "package changed while reading"}
	defer close_fd(root)
	output := File_Stream{fd = fd}
	w: zip.Writer
	zip.writer_init(&w, {&output, fd_write, fd_patch})
	for _, i in p.tree.members {
		if problem := write_member(p, &w, root, i); problem != "" {return problem}
	}
	if !zip.writer_finish(&w) {return "cannot write package archive"}
	interrupt_point("pack", root)
	return "" if verify_archive(p, fd) else "package archive verification failed"
}

@(private)
pack_current :: proc(data: rawptr) -> string {
	p := (^Packing)(data)
	again, _, problem := capture_tree(p.source)
	if problem != "" {return strings.concatenate({"!", problem})}
	return strings.to_string(again.stamp)
}

// Replace the last extension of the folder name.
@(private)
default_archive :: proc(source: string) -> string {
	slash := strings.last_index_byte(source, '/')
	dot := strings.last_index_byte(source, '.')
	stem := source[:dot] if dot > slash + 1 else source
	return strings.concatenate({stem, ARCHIVE_SUFFIX})
}

@(private)
run_pack :: proc(c: Command, cwd: string) -> (int, string, string) {
	if len(c.operands) != 1 {return failure("expected one package argument")}
	p: Packing
	problem: string
	p.source, problem = typed_path(cwd, c.operands[0])
	if problem != "" {return failure(problem)}
	destination := default_archive(p.source)
	if c.has_destination {
		destination, problem = typed_path(cwd, c.destination)
		if problem != "" {return failure(problem)}
	}
	root: Meta
	p.tree, root, problem = capture_tree(p.source)
	if problem != "" {return failure(problem)}
	p.wrapper, problem = package_wrapper(p.tree)
	if problem != "" {return failure(problem)}
	p.admitted, problem = admit_for_archive(join(p.source, p.wrapper))
	if problem != "" {return failure(problem)}
	p.digests = make([][32]u8, len(p.tree.members))

	target, unsafe := open_target(destination, false)
	defer close_fd(target.parent)
	if unsafe != "" {return failure(unsafe)}
	if target.parent >= 0 && inside(target.parent, root) {return failure("destination is inside the package source")}
	refused := commit_write(
		target,
		{
			kind = .Pack,
			overwrite = c.overwrite,
			captured = strings.to_string(p.tree.stamp),
			data = &p,
			current = pack_current,
			produce = pack_produce,
		},
	)
	if refused != "" {return failure(refused)}
	return 0, "", ""
}
