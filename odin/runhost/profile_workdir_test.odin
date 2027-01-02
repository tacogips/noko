#+test
#+build darwin
package runhost

import fr "../flowrun"
import ms "../modelswitch"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"

// Fixture chmod on a private temp directory owned by the test user only.
@(test)
test_codex_workdir_requires_private_searchable_directory :: proc(t: ^testing.T) {
	tmp := os.get_env("TMPDIR", context.temp_allocator)
	if tmp == "" { tmp = "/tmp" }
	tmpl := strings.concatenate({strings.trim_right(tmp, "/"), "/noko-workdir.XXXXXX"}, context.temp_allocator)
	buf: [posix.PATH_MAX]u8
	copy(buf[:], tmpl)
	made := posix.mkdtemp(raw_data(buf[:]))
	testing.expect(t, made != nil, "mkdtemp")
	if made == nil { return }
	dir := string(made)
	defer posix.rmdir(made)

	testing.expect_value(t, posix.chmod(made, {.IRUSR, .IWUSR, .IXUSR}), posix.result.OK)
	testing.expect(t, codex_workdir_ok(dir), "0700 owned directory passes")

	// Owned 0755 passes the legacy non-strict check but not the Codex rule.
	testing.expect_value(t, posix.chmod(made, {.IRUSR, .IWUSR, .IXUSR, .IRGRP, .IXGRP, .IROTH, .IXOTH}), posix.result.OK)
	testing.expect(t, dir_owned_ok(dir, false), "legacy check admits 0755")
	testing.expect(t, !codex_workdir_ok(dir), "0755 refused for Codex")

	// Owner without search access is refused (enforceable without privileges).
	testing.expect_value(t, posix.chmod(made, {.IRUSR, .IWUSR}), posix.result.OK)
	testing.expect(t, !codex_workdir_ok(dir), "no search bit refused")

	testing.expect_value(t, posix.chmod(made, {.IRUSR, .IWUSR, .IXUSR}), posix.result.OK)
	testing.expect(t, codex_workdir_ok(dir), "restored directory passes again")
	testing.expect(t, !codex_workdir_ok("relative/dir"), "non-canonical path refused")
}

// Real preflight, seal, recheck-at-use and resume on disposable fixtures.
@(test)
test_codex_workdir_mode_drift_refused_at_use_and_resume :: proc(t: ^testing.T) {
	tmp := os.get_env("TMPDIR", context.temp_allocator)
	if tmp == "" { tmp = "/tmp" }
	tmpl := strings.concatenate({strings.trim_right(tmp, "/"), "/noko-workdir.XXXXXX"}, context.temp_allocator)
	buf: [posix.PATH_MAX]u8
	copy(buf[:], tmpl)
	made := posix.mkdtemp(raw_data(buf[:]))
	testing.expect(t, made != nil, "mkdtemp")
	if made == nil { return }
	out: [posix.PATH_MAX]u8
	real := posix.realpath(made, raw_data(out[:]))
	testing.expect(t, real != nil, "realpath")
	if real == nil { return }
	wd := strings.clone(string(real), context.temp_allocator)
	root := strings.concatenate({wd, "/home"}, context.temp_allocator)
	exe := strings.concatenate({wd, "/codex"}, context.temp_allocator)
	rootc := strings.clone_to_cstring(root, context.temp_allocator)
	exec := strings.clone_to_cstring(exe, context.temp_allocator)
	wdc := strings.clone_to_cstring(wd, context.temp_allocator)
	defer {
		posix.chmod(wdc, {.IRUSR, .IWUSR, .IXUSR})
		posix.unlink(exec)
		posix.rmdir(rootc)
		posix.rmdir(wdc)
	}
	testing.expect(t, os.write_entire_file(exe, transmute([]u8)string("#!/bin/sh\nexit 0\n")) == nil, "fake executable")
	testing.expect_value(t, posix.chmod(exec, {.IRUSR, .IWUSR, .IXUSR}), posix.result.OK)
	testing.expect_value(t, posix.mkdir(rootc, {.IRUSR, .IWUSR, .IXUSR}), posix.result.OK)

	catalog, cok := ms.catalog_make({.Codex}, .Codex)
	testing.expect(t, cok, "catalog")
	req := Request{profile_mode = true, workdir = wd, profile_count = 1, catalog = catalog}
	req.profiles[0] = Profile_Arg{id = .Codex, executable = exe, private_root = root, model = "fake-codex-1"}

	pg: [ms.MAX_PROFILES]Profile_Grant
	gr: [ms.MAX_PROFILES]fr.Grant
	testing.expect_value(t, posix.chmod(wdc, {.IRUSR, .IWUSR, .IXUSR}), posix.result.OK)
	testing.expect(t, profile_preflight(req, &pg, &gr), "0700 workdir preflights")
	m, sok := profile_seal(req, &pg)
	testing.expect(t, sok, "seal")
	testing.expect(t, profile_slot_ok(&m, &pg, 0), "slot ok on 0700")
	testing.expect(t, profile_resume_authorizes(&m, req, &pg, &gr), "resume authorizes on 0700")

	sealed := m
	for variant in 0 ..< 2 {
		if variant == 0 {
			testing.expect_value(t, posix.chmod(wdc, {.IRUSR, .IWUSR, .IXUSR, .IRGRP, .IXGRP, .IROTH, .IXOTH}), posix.result.OK)
		} else {
			testing.expect_value(t, posix.chmod(wdc, {.IRUSR, .IWUSR}), posix.result.OK)
		}
		pg2: [ms.MAX_PROFILES]Profile_Grant
		gr2: [ms.MAX_PROFILES]fr.Grant
		testing.expect(t, !profile_preflight(req, &pg2, &gr2), "preflight refuses drifted workdir")
		testing.expect(t, !profile_slot_ok(&m, &pg, 0), "slot recheck refuses drifted workdir")
		testing.expect(t, !profile_resume_authorizes(&m, req, &pg2, &gr2), "resume refuses drifted workdir")
		testing.expect(t, m == sealed, "manifest unchanged by refusal")
	}

	testing.expect_value(t, posix.chmod(wdc, {.IRUSR, .IWUSR, .IXUSR}), posix.result.OK)
	pg3: [ms.MAX_PROFILES]Profile_Grant
	gr3: [ms.MAX_PROFILES]fr.Grant
	testing.expect(t, profile_slot_ok(&m, &pg, 0), "slot ok after restore")
	testing.expect(t, profile_resume_authorizes(&m, req, &pg3, &gr3), "resume ok after restore")
}
