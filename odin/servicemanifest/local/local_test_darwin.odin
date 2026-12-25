#+test
#+build darwin
package manifestlocal

// Real directory checks. Every tree is private, lives under TMPDIR and is removed by the
// test that made it. Nothing outside that tree is read or written.

import sm ".."
import "core:fmt"
import "core:strings"
import "core:sys/posix"
import "core:testing"

foreign import test_libc "system:c"

@(default_calling_convention = "c")
foreign test_libc {
	getenv :: proc(name: cstring) -> cstring ---
	realpath :: proc(path: cstring, resolved: [^]u8) -> cstring ---
	@(link_name = "free")
	libc_free :: proc(p: rawptr) ---
}

@(private = "file")
counter := 0

@(private = "file")
Tree :: struct {
	root:  string,
	files: [dynamic]string,
	dirs:  [dynamic]string,
}

@(private = "file")
cs :: proc(s: string) -> cstring {
	return strings.clone_to_cstring(s, context.temp_allocator)
}

@(private = "file")
mode :: proc(bits: u16) -> posix.mode_t {
	return transmute(posix.mode_t)bits
}

@(private = "file")
tree_make :: proc() -> (tr: Tree, ok: bool) {
	// The root opener refuses links, so resolve the base once up front.
	start: cstring = "/tmp"
	if env := getenv("TMPDIR"); env != nil {start = env}
	resolved := realpath(start, nil)
	if resolved == nil {return {}, false}
	base := strings.clone(strings.trim_right(string(resolved), "/"), context.temp_allocator)
	libc_free(rawptr(resolved))
	counter += 1
	tr.root = fmt.aprintf("%s/svcmf.%d.%d", base, posix.getpid(), counter)
	if posix.mkdir(cs(tr.root), mode(0o700)) != .OK {
		delete(tr.root)
		return {}, false
	}
	if posix.chmod(cs(tr.root), mode(0o700)) != .OK {return {}, false}
	return tr, true
}

@(private = "file")
tree_free :: proc(tr: ^Tree) {
	for i := len(tr.files) - 1; i >= 0; i -= 1 {
		posix.unlink(cs(tr.files[i]))
		delete(tr.files[i])
	}
	for i := len(tr.dirs) - 1; i >= 0; i -= 1 {
		posix.rmdir(cs(tr.dirs[i]))
		delete(tr.dirs[i])
	}
	posix.rmdir(cs(tr.root))
	delete(tr.files)
	delete(tr.dirs)
	delete(tr.root)
}

@(private = "file")
tree_dir :: proc(tr: ^Tree, rel: string) {
	path := fmt.aprintf("%s/%s", tr.root, rel)
	posix.mkdir(cs(path), mode(0o700))
	posix.chmod(cs(path), mode(0o700))
	append(&tr.dirs, path)
}

@(private = "file")
tree_file :: proc(tr: ^Tree, rel, text: string) {
	path := fmt.aprintf("%s/%s", tr.root, rel)
	fd := posix.open(cs(path), {.WRONLY, .CREAT, .TRUNC}, mode(0o600))
	if fd >= 0 {
		posix.write(fd, raw_data(text), uint(len(text)))
		posix.close(fd)
	}
	for known in tr.files {
		if known == path {
			delete(path)
			return
		}
	}
	append(&tr.files, path)
}

@(private = "file")
tree_path :: proc(tr: ^Tree, rel: string) -> cstring {
	return cs(fmt.tprintf("%s/%s", tr.root, rel))
}

@(private = "file")
MANIFEST :: `id = "shared"
version = "1.0.0"

[[commands]]
name = "list"
entrypoint = "bin/list"
args = ["--fixed"]
scopes = ["read"]
timeout_seconds = 120

[[commands.flags]]
name = "verbose"
takes_value = false
repeatable = true
`

@(private = "file")
INDEX :: `{"version":1,"package_root":"pkg","local_root":"local","sources":[
{"key":"pkg","kind":"package","dir":"pkg","id":"acme","version":"1.2.0","children":["shared"]},
{"key":"local","kind":"local","dir":"local","id":"local","version":"0.1.0","children":["shared"]},
{"key":"shared","kind":"package","dir":"shared","id":"shared","version":"1.0.0",
 "operations":[{"kind":"command","name":"list","input":"list_request","output":"list_result"}]}]}`

@(private = "file")
PINS :: `{"version":1,"sources":[
{"key":"pkg","kind":"package","dir":"pkg","id":"acme","version":"1.2.0","digest":"%s"},
{"key":"local","kind":"local","dir":"local"},
{"key":"shared","kind":"package","dir":"shared","id":"shared","version":"1.0.0","digest":"%s"}]}`

@(private = "file")
pins_fill :: proc(a, b: string) -> string {
	first, _ := strings.replace(PINS, "%s", a, 1, context.temp_allocator)
	second, _ := strings.replace(first, "%s", b, 1, context.temp_allocator)
	return second
}

@(private = "file")
hex :: proc(d: sm.Digest) -> string {
	digits := "0123456789abcdef"
	b := make([]u8, 64, context.temp_allocator)
	for v, i in d {
		b[2 * i] = digits[v >> 4]
		b[2 * i + 1] = digits[v & 15]
	}
	return string(b)
}

@(private = "file")
ZERO :: "0000000000000000000000000000000000000000000000000000000000000000"

// Lay out the fixture and pin it for the bytes it currently holds.
@(private = "file")
fixture :: proc(tr: ^Tree) -> bool {
	tree_dir(tr, "pkg")
	tree_dir(tr, "local")
	tree_dir(tr, "shared")
	tree_dir(tr, "shared/bin")
	tree_file(tr, sm.INDEX_NAME, INDEX)
	tree_file(tr, "pkg/noko-plugin.toml", "id = \"acme\"\nversion = \"1.2.0\"\n")
	tree_file(tr, "local/noko-plugin.toml", "id = \"local\"\nversion = \"0.1.0\"\n")
	tree_file(tr, "shared/noko-plugin.toml", MANIFEST)
	tree_file(tr, "shared/bin/list", "#!/bin/sh\nA")
	return pin(tr)
}

@(private = "file")
pin :: proc(tr: ^Tree) -> bool {
	tree_file(tr, sm.PINS_NAME, pins_fill(ZERO, ZERO))
	root, err := open_root(tr.root)
	if err != .None {return false}
	defer close_root(&root)
	l, lerr := sm.load(fs(&root))
	if lerr != .None {return false}
	defer sm.close_loaded(&l)
	pkg, _ := sm.source_digest_of(l.sources, "pkg")
	shared, _ := sm.source_digest_of(l.sources, "shared")
	tree_file(tr, sm.PINS_NAME, pins_fill(hex(pkg), hex(shared)))
	return true
}

@(private = "file")
READER :: sm.Scopes{.Discover, .Read}

@(test)
real_directory_compiles_selects_and_goes_stale :: proc(t: ^testing.T) {
	tr, ok := tree_make()
	if !testing.expect(t, ok) {return}
	defer tree_free(&tr)
	testing.expect(t, fixture(&tr))
	root, err := open_root(tr.root)
	testing.expect_value(t, err, sm.Source_Error.None)
	defer close_root(&root)

	svc, serr, detail := sm.open_service(fs(&root), .Darwin)
	defer sm.close_service(&svc)
	testing.expect_value(t, serr, sm.Source_Error.None)
	testing.expect_value(t, detail, sm.Error.None)
	testing.expect_value(t, len(svc.catalog.rows), 3)
	det, _ := sm.select(&svc.catalog, "noko.document.detect", READER)
	defer sm.release(&det)
	ext, _ := sm.select(&svc.catalog, "shared/command/list", READER)
	defer sm.release(&ext)
	testing.expect_value(t, sm.preflight(fs(&root), .Darwin, nil, det, READER), sm.Preflight.Eligible)
	testing.expect_value(t, sm.preflight(fs(&root), .Darwin, nil, ext, READER), sm.Preflight.External)

	// Same size, different bytes in the shared child.
	tree_file(&tr, "shared/bin/list", "#!/bin/sh\nB")
	testing.expect_value(t, sm.preflight(fs(&root), .Darwin, nil, det, READER), sm.Preflight.Stale)
	testing.expect_value(t, sm.preflight(fs(&root), .Darwin, nil, ext, READER), sm.Preflight.Stale)
}

@(test)
reads_leave_the_tree_unchanged :: proc(t: ^testing.T) {
	tr, ok := tree_make()
	if !testing.expect(t, ok) {return}
	defer tree_free(&tr)
	testing.expect(t, fixture(&tr))
	root, _ := open_root(tr.root)
	defer close_root(&root)
	before := snapshot(&root, tr.files[:], tr.root)
	defer delete(before)
	svc, _, _ := sm.open_service(fs(&root), .Darwin)
	sm.close_service(&svc)
	after := snapshot(&root, tr.files[:], tr.root)
	defer delete(after)
	testing.expect_value(t, after, before)
}

// Contents of every fixture file, read back through the same seam.
@(private = "file")
snapshot :: proc(root: ^Root, files: []string, base: string) -> string {
	b := strings.builder_make()
	for f in files {
		rel := f[len(base) + 1:]
		data, st := read_file(root, rel, 1 << 20, context.allocator)
		fmt.sbprintf(&b, "%s:%v:%s\n", rel, st, string(data))
		delete(data)
	}
	return strings.to_string(b)
}

@(test)
links_special_files_and_loose_modes_are_refused :: proc(t: ^testing.T) {
	tr, ok := tree_make()
	if !testing.expect(t, ok) {return}
	defer tree_free(&tr)
	testing.expect(t, fixture(&tr))
	root, _ := open_root(tr.root)
	defer close_root(&root)
	f := fs(&root)

	data, st := f.read(f.data, "shared/bin/list", 64, context.allocator)
	testing.expect_value(t, st, sm.Read_Status.Ok)
	testing.expect_value(t, string(data), "#!/bin/sh\nA")
	delete(data)

	// A second name for the file.
	link := fmt.aprintf("%s/shared/bin/second", tr.root)
	append(&tr.files, link)
	testing.expect(t, posix.link(tree_path(&tr, "shared/bin/list"), cs(link)) == .OK)
	_, st = f.read(f.data, "shared/bin/list", 64, context.allocator)
	testing.expect_value(t, st, sm.Read_Status.Unsafe)
	posix.unlink(cs(link))

	// Group or world writable material.
	testing.expect(t, posix.chmod(tree_path(&tr, "shared/bin/list"), mode(0o664)) == .OK)
	_, st = f.read(f.data, "shared/bin/list", 64, context.allocator)
	testing.expect_value(t, st, sm.Read_Status.Unsafe)
	testing.expect(t, posix.chmod(tree_path(&tr, "shared/bin/list"), mode(0o600)) == .OK)
	testing.expect(t, posix.chmod(tree_path(&tr, "shared"), mode(0o770)) == .OK)
	_, st = f.read(f.data, "shared/bin/list", 64, context.allocator)
	testing.expect_value(t, st, sm.Read_Status.Unsafe)
	testing.expect(t, posix.chmod(tree_path(&tr, "shared"), mode(0o700)) == .OK)

	// A directory is not a regular file.
	dir := fmt.aprintf("%s/shared/bin/sub", tr.root)
	append(&tr.dirs, dir)
	posix.mkdir(cs(dir), mode(0o700))
	_, st = f.read(f.data, "shared/bin/sub", 64, context.allocator)
	testing.expect_value(t, st, sm.Read_Status.Unsafe)

	// A link in the leaf and in a directory component.
	leaf := fmt.aprintf("%s/shared/bin/alias", tr.root)
	append(&tr.files, leaf)
	testing.expect(t, posix.symlink(tree_path(&tr, "shared/bin/list"), cs(leaf)) == .OK)
	_, st = f.read(f.data, "shared/bin/alias", 64, context.allocator)
	testing.expect_value(t, st, sm.Read_Status.Unsafe)
	hop := fmt.aprintf("%s/hop", tr.root)
	append(&tr.files, hop)
	testing.expect(t, posix.symlink(tree_path(&tr, "shared"), cs(hop)) == .OK)
	_, st = f.read(f.data, "hop/bin/list", 64, context.allocator)
	testing.expect_value(t, st, sm.Read_Status.Unsafe)

	// Escapes and malformed names never reach the filesystem.
	for rel in ([?]string{"../x", "shared/../x", "/shared/bin/list", "shared//bin/list", "shared/./bin", ""}) {
		_, st = f.read(f.data, rel, 64, context.allocator)
		testing.expectf(t, st == .Unsafe, "%q got %v", rel, st)
	}
	_, st = f.read(f.data, "shared/bin/none", 64, context.allocator)
	testing.expect_value(t, st, sm.Read_Status.Missing)
}

@(test)
size_limit_applies_before_allocation :: proc(t: ^testing.T) {
	tr, ok := tree_make()
	if !testing.expect(t, ok) {return}
	defer tree_free(&tr)
	testing.expect(t, fixture(&tr))
	root, _ := open_root(tr.root)
	defer close_root(&root)
	f := fs(&root)
	size := len("#!/bin/sh\nA")
	data, st := f.read(f.data, "shared/bin/list", size, context.allocator)
	testing.expect_value(t, st, sm.Read_Status.Ok)
	delete(data)
	data, st = f.read(f.data, "shared/bin/list", size - 1, context.allocator)
	testing.expect_value(t, st, sm.Read_Status.Too_Large)
	testing.expect(t, data == nil)
}

@(test)
linked_source_directory_and_entrypoint_fail_the_load :: proc(t: ^testing.T) {
	tr, ok := tree_make()
	if !testing.expect(t, ok) {return}
	defer tree_free(&tr)
	testing.expect(t, fixture(&tr))
	root, _ := open_root(tr.root)
	defer close_root(&root)

	// Replace the entrypoint by a link to a file with the same bytes.
	other := "shared/bin/real"
	tree_file(&tr, other, "#!/bin/sh\nA")
	posix.unlink(tree_path(&tr, "shared/bin/list"))
	testing.expect(t, posix.symlink(tree_path(&tr, other), tree_path(&tr, "shared/bin/list")) == .OK)
	l, err := sm.load(fs(&root))
	sm.close_loaded(&l)
	testing.expect_value(t, err, sm.Source_Error.Unsafe_Path)
	posix.unlink(tree_path(&tr, "shared/bin/list"))
	_, err = sm.load(fs(&root))
	testing.expect_value(t, err, sm.Source_Error.Missing_File)
}

@(test)
root_must_be_an_absolute_private_unlinked_directory :: proc(t: ^testing.T) {
	tr, ok := tree_make()
	if !testing.expect(t, ok) {return}
	defer tree_free(&tr)

	_, err := open_root("relative/root")
	testing.expect_value(t, err, sm.Source_Error.Unsafe_Path)
	_, err = open_root(fmt.tprintf("%s/../%s", tr.root, "x"))
	testing.expect_value(t, err, sm.Source_Error.Unsafe_Path)
	_, err = open_root(fmt.tprintf("%s/missing", tr.root))
	testing.expect_value(t, err, sm.Source_Error.Missing_File)

	link := fmt.aprintf("%s.link", tr.root)
	defer delete(link)
	testing.expect(t, posix.symlink(cs(tr.root), cs(link)) == .OK)
	defer posix.unlink(cs(link))
	_, err = open_root(link)
	testing.expect_value(t, err, sm.Source_Error.Unsafe_Path)

	testing.expect(t, posix.chmod(cs(tr.root), mode(0o777)) == .OK)
	_, err = open_root(tr.root)
	testing.expect_value(t, err, sm.Source_Error.Unsafe_Path)
	testing.expect(t, posix.chmod(cs(tr.root), mode(0o700)) == .OK)
	root, good := open_root(tr.root)
	testing.expect_value(t, good, sm.Source_Error.None)
	close_root(&root)
}

@(test)
unpinned_and_substituted_sources_fail_before_reading_material :: proc(t: ^testing.T) {
	tr, ok := tree_make()
	if !testing.expect(t, ok) {return}
	defer tree_free(&tr)
	testing.expect(t, fixture(&tr))
	root, _ := open_root(tr.root)
	defer close_root(&root)

	// A host map that does not know the shared child.
	tree_file(&tr, sm.PINS_NAME, `{"version":1,"sources":[{"key":"pkg","kind":"package","dir":"pkg","id":"acme","version":"1.2.0","digest":"` + ZERO + `"},{"key":"local","kind":"local","dir":"local"}]}`)
	_, err := sm.load(fs(&root))
	testing.expect_value(t, err, sm.Source_Error.Foreign_Origin)
}
