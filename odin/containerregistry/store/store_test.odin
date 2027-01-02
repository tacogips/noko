#+test
#+build darwin
package containerregistry_store

// Real private files below TMPDIR. Build with
// -define:CONTAINERREGISTRY_FAULTS=true for the interrupted write cases.

import libc "core:c"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import reg ".."

@(private = "file")
Fixture :: struct {
	base, root, file: string,
}

// Strings are temporary. base is a fresh real directory and root does not exist.
@(private = "file")
fixture :: proc(t: ^testing.T) -> (f: Fixture) {
	tmp := posix.getenv("TMPDIR")
	if tmp == nil {testing.fail_now(t, "TMPDIR must name a private run directory")}
	real: [posix.PATH_MAX + 1]u8
	if posix.realpath(tmp, raw_data(real[:])) == nil {testing.fail_now(t, "TMPDIR does not resolve")}
	template: [posix.PATH_MAX + 64]u8
	n := copy(template[:], string(cstring(raw_data(real[:]))))
	n += copy(template[n:], "/crs-XXXXXX")
	if posix.mkdtemp(raw_data(template[:])) == nil {testing.fail_now(t, "cannot create fixture")}
	f.base = strings.clone(string(template[:n]), context.temp_allocator)
	f.root = strings.concatenate({f.base, "/.noko"}, context.temp_allocator)
	f.file = strings.concatenate({f.root, "/containers.toml"}, context.temp_allocator)
	return
}

@(private = "file")
c :: proc(s: string) -> cstring {
	return strings.clone_to_cstring(s, context.temp_allocator)
}

@(private = "file")
mode_t :: proc(mode: u16) -> posix.mode_t {
	return transmute(posix.mode_t)mode
}

@(private = "file")
write_file :: proc(t: ^testing.T, path, data: string) {
	_ = posix.unlink(c(path))
	fd := posix.open(c(path), {.CREAT, .EXCL, .WRONLY}, mode_t(0o600))
	testing.expect(t, fd >= 0)
	testing.expect(t, posix.fchmod(fd, mode_t(0o600)) == .OK)
	if len(data) > 0 {
		testing.expect_value(t, int(posix.write(fd, raw_data(data), libc.size_t(len(data)))), len(data))
	}
	posix.close(fd)
}

@(private = "file")
contents :: proc(path: string) -> string {
	fd := posix.open(c(path), {})
	if fd < 0 {return "<missing>"}
	defer posix.close(fd)
	buf := make([]u8, reg.MAX_DOCUMENT_BYTES + 16, context.temp_allocator)
	done := 0
	for done < len(buf) {
		left := len(buf) - done
		n := posix.read(fd, raw_data(buf[done:]), libc.size_t(left))
		if n <= 0 {break}
		done += int(n)
	}
	return string(buf[:done])
}

@(private = "file")
entries :: proc(path: string) -> (count: int) {
	dir := posix.opendir(c(path))
	if dir == nil {return -1}
	defer posix.closedir(dir)
	for {
		entry := posix.readdir(dir)
		if entry == nil {return}
		name := string(cstring(&entry.d_name[0]))
		if name != "." && name != ".." {count += 1}
	}
}

@(private = "file")
add :: proc(name: string, image := "img:1") -> reg.Change {
	return reg.Register{name, reg.Target{runtime = .Podman, image = image}, false}
}

@(private = "file")
load_error :: proc(root: string) -> Error {
	s: reg.Snapshot
	reg.snapshot_init(&s)
	defer reg.snapshot_destroy(&s)
	return load(root, &s)
}

@(test)
reads_create_nothing_and_writes_are_private :: proc(t: ^testing.T) {
	f := fixture(t)
	testing.expect_value(t, load_error(f.root), Error.None)
	testing.expect_value(t, entries(f.base), 0)
	status, err := commit(f.root, add("one"))
	testing.expect_value(t, status, reg.Status.Ok)
	testing.expect_value(t, err, Error.None)
	s: posix.stat_t
	testing.expect(t, posix.stat(c(f.root), &s) == .OK)
	testing.expect_value(t, u32(transmute(posix._mode_t)s.st_mode) & 0o7777, u32(0o700))
	testing.expect(t, posix.stat(c(f.file), &s) == .OK)
	testing.expect_value(t, u32(transmute(posix._mode_t)s.st_mode) & 0o7777, u32(0o600))
	testing.expect_value(t, entries(f.root), 2)
	before := contents(f.file)
	status, err = commit(f.root, add("one", "img:2"))
	testing.expect_value(t, status, reg.Status.Exists)
	status, err = commit(f.root, reg.Remove{"none", true})
	testing.expect_value(t, status, reg.Status.Unavailable)
	testing.expect_value(t, contents(f.file), before)
}

@(test)
existing_forms_and_fields_survive_a_change :: proc(t: ^testing.T) {
	f := fixture(t)
	testing.expect(t, posix.mkdir(c(f.root), mode_t(0o700)) == .OK)
	write_file(t, f.file, "# note\r\n[default]\r\nruntime = 'podman'\r\nimage = \"sha256:abc\"\r\ncgroupManager = 'auto'\r\n\r\n[profiles]\r\n[profiles.Old_1]\r\nruntime = \"docker\"\r\nimage = 'old:1'\r\nrunnerPath = \"/a \\\"q\\\" \\\\ \\u00e9/docker\" # trailing\r\n")
	_, err := commit(f.root, add("new"))
	testing.expect_value(t, err, Error.None)
	s: reg.Snapshot
	reg.snapshot_init(&s)
	defer reg.snapshot_destroy(&s)
	testing.expect_value(t, load(f.root, &s), Error.None)
	testing.expect_value(t, len(s.profiles), 2)
	testing.expect_value(t, s.profiles[0].name, "Old_1")
	testing.expect_value(t, s.profiles[0].target.runner_path, "/a \"q\" \\ é/docker")
	testing.expect_value(t, s.selected.kind, reg.Default_Kind.Concrete)
	testing.expect_value(t, s.selected.target.cgroup, reg.Cgroup.Auto)
}

@(test)
damaged_documents_are_refused_whole :: proc(t: ^testing.T) {
	f := fixture(t)
	testing.expect(t, posix.mkdir(c(f.root), mode_t(0o700)) == .OK)
	ok_entry := "[profiles.a]\nruntime = 'podman'\nimage = 'i'\n"
	cases := []string {
		"[profiles.a]\nruntime = 'podman'\n",
		"[profiles.a]\nimage = 'i'\n",
		"[profiles.a]\nruntime = 'podman'\nimage = 'i'\nimage = 'j'\n",
		"[profiles.a]\nruntime = 'podman'\nimage = 'i'\nunknown = 'x'\n",
		"[profiles.a]\nruntime = 'podman'\nimage = 1\n",
		"[profiles.a]\nruntime = 'other'\nimage = 'i'\n",
		"[profiles.a]\nruntime = 'docker'\nimage = 'i'\ncgroupManager = 'auto'\n",
		"[profiles.a]\nruntime = 'podman'\nimage = 'i'\ncgroupManager = 'other'\n",
		"[profiles.a]\nruntime = 'podman'\nimage = 'i'\nrunnerPath = ''\n",
		"[profiles.a]\nruntime = 'podman'\nimage = 'i'\nrunnerPath = 'bin/x'\n",
		"[profiles.default]\nruntime = 'podman'\nimage = 'i'\n",
		"default = 'missing'\n",
		"default = 'a'\n[default]\nruntime = 'podman'\nimage = 'i'\n",
		"[default]\nruntime = 'podman'\n",
		"other = 'x'\n",
		"[other]\n",
		"profiles = { }\n",
		"profiles.a.image = 'i'\n",
		"[profiles]\na = 'x'\n",
		"[[profiles.a]]\nruntime = 'podman'\nimage = 'i'\n",
		"[profiles.a]\nruntime = 'podman'\nimage = \"\"\"i\"\"\"\n",
		"[profiles.a]\nruntime = 'podman'\nimage = 'i\n",
		"[profiles.a]\nruntime = 'podman'\nimage = 'i' x\n",
		"# \x01\n",
		"# \xff\n",
		strings.concatenate({ok_entry, ok_entry}, context.temp_allocator),
		strings.concatenate({"#", strings.repeat("x", reg.MAX_DOCUMENT_BYTES, context.temp_allocator)}, context.temp_allocator),
	}
	for text, i in cases {
		write_file(t, f.file, text)
		testing.expectf(t, load_error(f.root) == .Invalid, "case %d was admitted", i)
		_, err := commit(f.root, add("z"))
		testing.expectf(t, err == .Invalid, "case %d was overwritten", i)
		testing.expectf(t, contents(f.file) == text, "case %d changed", i)
	}
	exact := strings.concatenate({"#", strings.repeat("x", reg.MAX_DOCUMENT_BYTES - 1, context.temp_allocator)}, context.temp_allocator)
	write_file(t, f.file, exact)
	testing.expect_value(t, load_error(f.root), Error.None)
}

@(test)
profile_count_and_candidate_size_are_bounded :: proc(t: ^testing.T) {
	f := fixture(t)
	testing.expect(t, posix.mkdir(c(f.root), mode_t(0o700)) == .OK)
	b := strings.builder_make(context.temp_allocator)
	for i in 0 ..< reg.MAX_PROFILES {
		strings.write_string(&b, "[profiles.p")
		strings.write_int(&b, i)
		strings.write_string(&b, "]\nruntime='podman'\nimage='i'\n")
	}
	write_file(t, f.file, strings.to_string(b))
	testing.expect_value(t, load_error(f.root), Error.None)
	status, err := commit(f.root, add("more"))
	testing.expect_value(t, status, reg.Status.Capacity)
	status, err = commit(f.root, reg.Register{"p0", reg.Target{runtime = .Docker, image = "j"}, true})
	testing.expect_value(t, status, reg.Status.Ok)
	testing.expect_value(t, err, Error.None)
	strings.write_string(&b, "[profiles.extra]\nruntime='podman'\nimage='i'\n")
	write_file(t, f.file, strings.to_string(b))
	testing.expect_value(t, load_error(f.root), Error.Invalid)

	_ = posix.unlink(c(f.file))
	long := strings.concatenate({"/", strings.repeat("p", 4000, context.temp_allocator)}, context.temp_allocator)
	refused := false
	for i in 0 ..< 80 {
		name := [?]u8{'n', u8('0' + i / 10), u8('0' + i % 10)}
		before := contents(f.file)
		_, err = commit(f.root, reg.Register{string(name[:]), reg.Target{runtime = .Podman, image = "i", runner_path = long}, false})
		if err == .Too_Large {
			testing.expect_value(t, contents(f.file), before)
			refused = true
			break
		}
		testing.expect_value(t, err, Error.None)
	}
	testing.expect(t, refused)
}

@(test)
unsafe_links_and_modes_are_refused :: proc(t: ^testing.T) {
	f := fixture(t)
	_, err := commit(f.root, add("one"))
	testing.expect_value(t, err, Error.None)
	text := contents(f.file)

	testing.expect(t, posix.chmod(c(f.file), mode_t(0o644)) == .OK)
	testing.expect_value(t, load_error(f.root), Error.Unsafe)
	_, err = commit(f.root, add("two"))
	testing.expect_value(t, err, Error.Unsafe)
	testing.expect(t, posix.chmod(c(f.file), mode_t(0o600)) == .OK)

	other := strings.concatenate({f.base, "/other"}, context.temp_allocator)
	testing.expect(t, posix.link(c(f.file), c(other)) == .OK)
	testing.expect_value(t, load_error(f.root), Error.Unsafe)
	testing.expect(t, posix.unlink(c(f.file)) == .OK)
	testing.expect(t, posix.symlink(c(other), c(f.file)) == .OK)
	testing.expect_value(t, load_error(f.root), Error.Unsafe)
	testing.expect(t, posix.unlink(c(f.file)) == .OK)
	testing.expect(t, posix.unlink(c(other)) == .OK)
	write_file(t, f.file, text)

	testing.expect(t, posix.chmod(c(f.root), mode_t(0o755)) == .OK)
	testing.expect_value(t, load_error(f.root), Error.Unsafe)
	testing.expect(t, posix.chmod(c(f.root), mode_t(0o700)) == .OK)

	alias := strings.concatenate({f.base, "/alias"}, context.temp_allocator)
	testing.expect(t, posix.symlink(c(f.root), c(alias)) == .OK)
	testing.expect_value(t, load_error(alias), Error.Unsafe)
	testing.expect_value(t, load_error("relative"), Error.Bad_Root)

	// An unsafe lock refuses writers only. Reads never open it.
	lock := strings.concatenate({f.root, "/", LOCK_NAME}, context.temp_allocator)
	testing.expect(t, posix.chmod(c(lock), mode_t(0o644)) == .OK)
	_, err = commit(f.root, add("two"))
	testing.expect_value(t, err, Error.Unsafe)
	testing.expect_value(t, load_error(f.root), Error.None)
	testing.expect(t, posix.unlink(c(lock)) == .OK)
	testing.expect(t, posix.symlink(c(f.file), c(lock)) == .OK)
	_, err = commit(f.root, add("two"))
	testing.expect_value(t, err, Error.Unsafe)
	testing.expect(t, posix.unlink(c(lock)) == .OK)
	testing.expect_value(t, load_error(f.root), Error.None)
	testing.expect_value(t, contents(f.file), text)
}

when FAULTS {
	@(test)
	interrupted_writes_keep_a_whole_snapshot :: proc(t: ^testing.T) {
		f := fixture(t)
		_, err := commit(f.root, add("one"))
		testing.expect_value(t, err, Error.None)
		before := contents(f.file)
		for point in ([]Fault{.Write, .File_Sync, .Rename}) {
			inject_fault(point)
			_, err = commit(f.root, add("two"))
			testing.expect_value(t, err, Error.IO)
			testing.expect_value(t, contents(f.file), before)
			testing.expect_value(t, entries(f.root), 2)
			testing.expect_value(t, load_error(f.root), Error.None)
		}
		inject_fault(.Dir_Sync)
		_, err = commit(f.root, add("two"))
		testing.expect_value(t, err, Error.Uncertain)
		status: reg.Status
		status, err = commit(f.root, add("two"))
		testing.expect_value(t, status, reg.Status.Exists)
		testing.expect_value(t, err, Error.None)
		testing.expect_value(t, entries(f.root), 2)
	}
}
