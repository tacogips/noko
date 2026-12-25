#+test
#+build darwin
// Adapter tests over synthetic private stores below ./.raven. The fixture
// bytes are literals, never the output of the production codec.
package pluginregistry_local

import "core:crypto/sha2"
import "core:fmt"
import "core:strings"
import "core:sys/posix"
import "core:testing"

@(private = "file")
MANIFEST :: "id='fixture'\nname='Fixture'\nversion='1.0.0'\n"

@(private = "file")
Fixture :: struct {
	home, store, source, index: string,
}

@(private = "file")
c :: proc(s: string) -> cstring {
	return strings.clone_to_cstring(s, context.temp_allocator)
}

@(private = "file")
tmp :: proc(format: string, args: ..any) -> string {
	return fmt.tprintf(format, ..args)
}

@(private = "file")
dir :: proc(t: ^testing.T, path: string) {
	testing.expect(t, posix.mkdir(c(path), transmute(posix.mode_t)u16(0o700)) == .OK)
	testing.expect(t, posix.chmod(c(path), transmute(posix.mode_t)u16(0o700)) == .OK)
}

@(private = "file")
put_file :: proc(t: ^testing.T, path, content: string) {
	fd := i32(posix.open(c(path), {.CREAT, .TRUNC, .WRONLY}, transmute(posix.mode_t)u16(0o600)))
	testing.expect(t, fd >= 0)
	defer close_fd(fd)
	testing.expect(t, posix.fchmod(posix.FD(fd), transmute(posix.mode_t)u16(0o600)) == .OK)
	testing.expect(t, write_all(fd, transmute([]u8)content))
}

@(private = "file")
get_file :: proc(t: ^testing.T, path: string) -> string {
	fd := i32(posix.open(c(path), {}))
	testing.expect(t, fd >= 0)
	defer close_fd(fd)
	buf := make([]u8, 8192, context.temp_allocator)
	n := posix.read(posix.FD(fd), raw_data(buf), uint(len(buf)))
	testing.expect(t, n >= 0)
	return string(buf[:max(int(n), 0)])
}

@(private = "file")
inode :: proc(path: string) -> u64 {
	s: posix.stat_t
	if posix.lstat(c(path), &s) != .OK {return 0}
	return u64(s.st_ino)
}

@(private = "file")
record :: proc(id, root: string, digest: string) -> string {
	// Build roots may contain spaces, which a file URL must escape.
	url, _ := strings.replace_all(root, " ", "%20", context.temp_allocator)
	return tmp(
		`{{"enabled":true,"binary_digests":{{}},"trust_tier":"Read","id":"%s","installed_at":"2025-01-02T03:04:05Z","manifest_digest":"%s","root_path":"%s","source_kind":"Linked","source_uri":"file://%s","updated_at":"2025-01-02T03:04:05Z"}}`,
		id,
		digest,
		root,
		url,
	)
}

@(private = "file")
setup :: proc(t: ^testing.T) -> Fixture {
	resolved: [posix.PATH_MAX + 1]u8
	parent := posix.realpath(".raven", raw_data(resolved[:]))
	testing.expect(t, parent != nil)
	template := tmp("%s/plugin-local-XXXXXX", string(parent))
	buf := make([]u8, len(template) + 1, context.temp_allocator)
	copy(buf, template)
	testing.expect(t, posix.mkdtemp(raw_data(buf)) != nil)
	f: Fixture
	f.home = string(buf[:len(template)])
	f.source = tmp("%s/source", f.home)
	f.store = tmp("%s/.noko/plugins", f.home)
	f.index = tmp("%s/registry.json", f.store)
	dir(t, f.source)
	dir(t, tmp("%s/.noko", f.home))
	dir(t, f.store)
	for name in ([?]string{"installed", "config", "state", "logs"}) {
		dir(t, tmp("%s/%s", f.store, name))
	}
	put_file(t, tmp("%s/.registry.lock", f.store), "")
	put_file(t, tmp("%s/noko-plugin.toml", f.source), MANIFEST)
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	manifest := MANIFEST
	sha2.update(&ctx, transmute([]u8)manifest)
	sum: [32]u8
	sha2.final(&ctx, sum[:])
	hex: [64]u8
	digits := "0123456789abcdef"
	for b, i in sum {
		hex[2 * i], hex[2 * i + 1] = digits[b >> 4], digits[b & 15]
	}
	put_file(t, f.index, tmp(`{{"records":[%s],"version":1}}` + "\n", record("fixture", f.source, string(hex[:]))))
	return f
}

@(private = "file")
Run :: struct {
	code:      int,
	out, diag: string,
}

@(private = "file")
invoke :: proc(f: Fixture, args: ..string) -> Run {
	out := make([dynamic]u8)
	defer delete(out)
	diag := make([dynamic]u8)
	defer delete(diag)
	full := make([dynamic]string)
	defer delete(full)
	append(&full, ..args)
	append(&full, "--working-dir", f.home)
	code := run(full[:], f.home, &out, &diag, context.allocator)
	return {code, strings.clone(string(out[:]), context.temp_allocator), strings.clone(string(diag[:]), context.temp_allocator)}
}

@(private = "file")
open_descriptors :: proc() -> (n: int) {
	for fd in 0 ..< 256 {
		if posix.fcntl(posix.FD(fd), .GETFD) != -1 {n += 1}
	}
	return
}

@(test)
toggle_persists_and_repeats_keep_the_file :: proc(t: ^testing.T) {
	f := setup(t)
	descriptors := open_descriptors()
	r := invoke(f, "list", "--output", "json")
	testing.expect_value(t, r.out, `[{"name":"fixture","source":"linked","state":"enabled","version":"1.0.0"}]` + "\n")
	testing.expect_value(t, invoke(f, "disable", "fixture").code, 0)
	testing.expect_value(t, invoke(f, "list").out, "fixture\tdisabled\n")
	bytes_before, inode_before := get_file(t, f.index), inode(f.index)
	testing.expect_value(t, invoke(f, "disable", "fixture").code, 0)
	testing.expect_value(t, get_file(t, f.index), bytes_before)
	testing.expect_value(t, inode(f.index), inode_before)
	testing.expect_value(t, invoke(f, "enable", "fixture").code, 0)
	testing.expect_value(t, invoke(f, "list").out, "fixture\tenabled\n")
	testing.expect_value(t, invoke(f, "enable", "absent").code, 1)
	testing.expect_value(t, open_descriptors(), descriptors)
}

@(test)
log_output_is_only_markers :: proc(t: ^testing.T) {
	f := setup(t)
	descriptors := open_descriptors()
	testing.expect_value(t, invoke(f, "log", "fixture").code, 1)
	dir(t, tmp("%s/logs/fixture", f.store))
	log := tmp("%s/logs/fixture/plugin.jsonl", f.store)
	put_file(t, log, "{\"secret\":\"canary\"}\n{\"a\":{\"b\":\"can\\u0061ry\"}}\n")
	r := invoke(f, "log", "fixture")
	testing.expect_value(t, r.code, 0)
	testing.expect_value(t, r.out, "[redacted]\n[redacted]\n")
	put_file(t, log, "{}\n{\"secret\":\"canary\"")
	bad := invoke(f, "log", "fixture")
	testing.expect_value(t, bad.code, 1)
	testing.expect_value(t, bad.out, "")
	testing.expect(t, !strings.contains(bad.diag, "canary"))
	testing.expect_value(t, open_descriptors(), descriptors)
}

when FAULTS {
	@(private = "file")
	swap_path: cstring
	@(private = "file")
	swap_from: cstring

	@(private = "file")
	swap :: proc() {
		_ = posix.rename(swap_from, swap_path)
	}

	@(test)
	faults_keep_whole_documents :: proc(t: ^testing.T) {
		descriptors := open_descriptors()
		for fault in ([?]Fault{.Short_Write, .File_Sync, .Rename, .Dir_Sync, .Reopen, .Foreign_Owner}) {
			f := setup(t)
			old := get_file(t, f.index)
			fault_next = fault
			r := invoke(f, "disable", "fixture")
			fault_next = .None
			testing.expect_value(t, r.code, 1)
			testing.expect_value(t, r.out, "")
			now := get_file(t, f.index)
			if fault == .Dir_Sync || fault == .Reopen {
				testing.expect(t, strings.contains(r.diag, "could not be confirmed"))
				testing.expect(t, now != old && strings.has_suffix(now, "\"version\":1}\n"))
				testing.expect(t, strings.contains(now, `"enabled":false`))
			} else {
				testing.expect(t, !strings.contains(r.diag, "could not be confirmed"))
				testing.expect_value(t, now, old)
			}
			testing.expect_value(t, invoke(f, "list").code, 0)
		}
		testing.expect_value(t, open_descriptors(), descriptors)
	}

	@(test)
	replaced_lock_is_refused :: proc(t: ^testing.T) {
		f := setup(t)
		other := tmp("%s/replacement", f.store)
		put_file(t, other, "")
		old := get_file(t, f.index)
		swap_from, swap_path = c(other), c(tmp("%s/.registry.lock", f.store))
		commit_hook = swap
		r := invoke(f, "disable", "fixture")
		commit_hook = nil
		testing.expect_value(t, r.code, 1)
		testing.expect(t, strings.contains(r.diag, "changed during the operation"))
		testing.expect_value(t, get_file(t, f.index), old)
	}

	@(test)
	swapped_index_is_refused :: proc(t: ^testing.T) {
		f := setup(t)
		other := tmp("%s/replacement", f.store)
		put_file(t, other, "{\"records\":[],\"version\":1}\n")
		swap_from, swap_path = c(other), c(f.index)
		commit_hook = swap
		r := invoke(f, "disable", "fixture")
		commit_hook = nil
		testing.expect_value(t, r.code, 1)
		testing.expect(t, strings.contains(r.diag, "changed during the operation"))
		testing.expect_value(t, get_file(t, f.index), "{\"records\":[],\"version\":1}\n")
	}

	// Equal bytes in a new file are still a changed pinned input.
	@(test)
	swapped_manifest_is_refused :: proc(t: ^testing.T) {
		f := setup(t)
		testing.expect_value(t, invoke(f, "disable", "fixture").code, 0)
		old := get_file(t, f.index)
		descriptors := open_descriptors()
		other := tmp("%s/replacement", f.source)
		put_file(t, other, MANIFEST)
		swap_from, swap_path = c(other), c(tmp("%s/noko-plugin.toml", f.source))
		commit_hook = swap
		r := invoke(f, "enable", "fixture")
		commit_hook = nil
		testing.expect_value(t, r.code, 1)
		testing.expect_value(t, r.out, "")
		testing.expect(t, strings.contains(r.diag, "changed during the operation"))
		testing.expect_value(t, get_file(t, f.index), old)
		testing.expect_value(t, open_descriptors(), descriptors)
	}

	@(test)
	late_journal_is_refused :: proc(t: ^testing.T) {
		f := setup(t)
		old := get_file(t, f.index)
		descriptors := open_descriptors()
		other := tmp("%s/replacement", f.store)
		put_file(t, other, "{}")
		swap_from, swap_path = c(other), c(tmp("%s/.installed-transaction.json", f.store))
		commit_hook = swap
		r := invoke(f, "disable", "fixture")
		commit_hook = nil
		testing.expect_value(t, r.code, 1)
		testing.expect_value(t, r.out, "")
		testing.expect(t, strings.contains(r.diag, "recovery is required"))
		testing.expect_value(t, get_file(t, f.index), old)
		testing.expect_value(t, open_descriptors(), descriptors)
	}
}
