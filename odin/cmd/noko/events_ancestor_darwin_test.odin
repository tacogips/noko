#+test
#+build darwin
package main

import "core:os"
import "core:strings"
import CF "core:sys/darwin/CoreFoundation"
import "core:sys/posix"
import "core:testing"

@(private = "file")
ancestor_exact_image :: proc() -> Ees_Acl_External {
	return {magic = 0x012cc16d, count = 1, entry_flags = 2, rights = 0x10,
		subject = {0xab, 0xcd, 0xef, 0xab, 0xcd, 0xef, 0xab, 0xcd, 0xef, 0xab, 0xcd, 0xef, 0, 0, 0, 0x0c}}
}

@(private = "file")
ancestor_account_fixture :: proc(uid: posix.uid_t, path: string) -> bool {
	return uid == 501 && path == "/Users/account"
}

@(test)
events_ancestor_identity_exact_local_home :: proc(t: ^testing.T) {
	testing.expect(t, ees_ancestor_owner(501, 501, true))
	testing.expect(t, !ees_ancestor_owner(0, 0, true))
	testing.expect(t, !ees_ancestor_owner(501, 502, true))
	testing.expect(t, !ees_ancestor_owner(501, 0, true))
	testing.expect(t, !ees_ancestor_owner(501, 501, false))

	home :: "/Users/account"
	testing.expect(t, ees_account_home_shape(home))
	for alternate in ([]string{"/Users", "/Users/", "/Users/account/other", "/Users/./account", "/users/account",
		"/Users/../account", "/Users//account", "/Users/account\x00", "/System/Volumes/Data/Users/account"}) {
		testing.expect(t, !ees_account_home_shape(alternate), alternate)
	}

	cases := []struct {
		uid: posix.uid_t,
		walked, descriptor: string,
		local, accept: bool,
	}{
		{501, home, home + "\x00", true, true},
		{502, home, home + "\x00", true, false}, // missing record
		{501, home, home + "\x00", false, false},
		{501, "/Users/account2", "/Users/account2\x00", true, false},
		{501, "/Users/Account", "/Users/Account\x00", true, false},
		{501, home, "/Users/another\x00", true, false},
		{501, home, home, true, false}, // descriptor bytes were not terminated
		{501, "/Users", "/Users\x00", true, false},
	}
	for c in cases {
		testing.expect_value(t, ees_ancestor_home_matches(c.uid, c.walked, transmute([]u8)c.descriptor, c.local,
			ancestor_account_fixture), c.accept)
	}
}

@(test)
events_ancestor_account_record_requires_one_exact_value :: proc(t: ^testing.T) {
	home :: "/Users/account"
	testing.expect(t, !ees_od_single_value_matches(nil, home))
	exact := ees_cf_string(home)
	if !testing.expect(t, exact != nil) do return
	defer CF.Release(exact)
	alternate := ees_cf_string(home + "\x00")
	if !testing.expect(t, alternate != nil) do return
	defer CF.Release(alternate)

	values := [2]rawptr{exact, alternate}
	for count in 0..=2 {
		array := CF.ArrayCreate(nil, &values[0], CF.Index(count), nil)
		if !testing.expect(t, array != nil) do return
		defer CF.Release(array)
		testing.expect_value(t, ees_od_single_value_matches(array, home), count == 1)
		testing.expect(t, !ees_od_single_value_matches(array, "/Users/Account"))
	}
	malformed := CF.ArrayCreate(nil, &values[1], 1, nil)
	if !testing.expect(t, malformed != nil) do return
	defer CF.Release(malformed)
	testing.expect(t, !ees_od_single_value_matches(malformed, home))
}

@(test)
events_ancestor_rejects_noncanonical_acl_observations :: proc(t: ^testing.T) {
	exact := ancestor_exact_image()
	testing.expect(t, ees_acl_singleton_entry(2, 0x10, exact.subject, 0))
	testing.expect(t, !ees_acl_singleton_entry(2, 0x10, exact.subject, -1))
	testing.expect(t, !ees_acl_singleton_entry(1, 0x2, exact.subject, 0))
	testing.expect(t, !ees_acl_singleton_entry(2, 0x40, exact.subject, 0))
	testing.expect(t, !ees_acl_singleton_entry(2, 0, exact.subject, 0))
	testing.expect(t, !ees_acl_singleton_entry(2, 0x12, exact.subject, 0))
	testing.expect(t, !ees_acl_singleton_entry(2, 0x10000000010, exact.subject, 0))
	testing.expect(t, !ees_acl_singleton_entry(2, 0x10, {}, 0))

	testing.expect(t, ees_acl_end(-1, .EINVAL, nil))
	testing.expect(t, !ees_acl_end(-1, posix.Errno(0), nil))
	testing.expect(t, !ees_acl_end(-1, .EIO, nil))
	testing.expect(t, !ees_acl_end(0, .EINVAL, nil))
	testing.expect(t, !ees_acl_end(-1, .EINVAL, &exact))
	testing.expect_value(t, ees_acl_after_release(.Absent, 0), Ees_Acl_Kind.Absent)
	testing.expect_value(t, ees_acl_after_release(.Absent, -1), Ees_Acl_Kind.Unsafe)
	testing.expect_value(t, ees_acl_after_release(.Delete_Deny, -1), Ees_Acl_Kind.Unsafe)
	testing.expect_value(t, ees_acl_read(-1, true), Ees_Acl_Kind.Unsafe)

	written := size_of(exact)
	testing.expect(t, ees_acl_singleton_image(exact, written))
	for n in ([]int{-1, 0, written-1, written+1}) {
		testing.expect(t, !ees_acl_singleton_image(exact, n))
	}
	bad := exact
	bad.magic = 0x6dc12c01
	testing.expect(t, !ees_acl_singleton_image(bad, written))
	for count in ([]u32be{0, 2, 0xffffffff}) {
		bad = exact
		bad.count = count
		testing.expect(t, !ees_acl_singleton_image(bad, written))
	}
	for flag in ([]u32be{1, 1 << 17, 1 << 31}) {
		bad = exact
		bad.acl_flags = flag
		testing.expect(t, !ees_acl_singleton_image(bad, written))
	}
	for flag in ([]u32be{1 << 4, 1 << 5, 1 << 6, 1 << 7, 1 << 8, 1 << 31}) {
		bad = exact
		bad.entry_flags |= flag
		testing.expect(t, !ees_acl_singleton_image(bad, written))
	}
	bad = exact
	bad.rights = 0x12
	testing.expect(t, !ees_acl_singleton_image(bad, written))
	bad = exact
	bad.subject[15] ~= 1
	testing.expect(t, !ees_acl_singleton_image(bad, written))
}

foreign import ancestor_fixture_acl "system:c"
@(default_calling_convention = "c")
foreign ancestor_fixture_acl {
	@(private, link_name = "acl_init")
	ancestor_fixture_acl_init :: proc(count: i32) -> rawptr ---
	@(private, link_name = "acl_create_entry")
	ancestor_fixture_acl_create :: proc(acl, entry: ^rawptr) -> i32 ---
	@(private, link_name = "acl_set_tag_type")
	ancestor_fixture_acl_tag :: proc(entry: rawptr, tag: u32) -> i32 ---
	@(private, link_name = "acl_set_permset_mask_np")
	ancestor_fixture_acl_mask :: proc(entry: rawptr, rights: u64) -> i32 ---
	@(private, link_name = "acl_set_qualifier")
	ancestor_fixture_acl_subject :: proc(entry: rawptr, subject: ^[16]u8) -> i32 ---
	@(private, link_name = "acl_set_fd_np")
	ancestor_fixture_acl_set :: proc(fd: i32, acl: rawptr, kind: i32) -> i32 ---
	@(private, link_name = "acl_free")
	ancestor_fixture_acl_free :: proc(owned: rawptr) -> i32 ---
}

@(private)
Ancestor_Fixture_Ace :: struct { tag: u32, rights: u64 }

@(private)
ANCESTOR_FIXTURE_DENY :: Ancestor_Fixture_Ace{2, 0x10}
@(private)
ANCESTOR_FIXTURE_ALLOW :: Ancestor_Fixture_Ace{1, 0x02}

// Only callers that own a disposable fixture descriptor may use this helper.
@(private)
ancestor_fixture_set_acl :: proc(fd: i32, aces: []Ancestor_Fixture_Ace) -> bool {
	if len(aces) > 2 do return false
	acl := ancestor_fixture_acl_init(i32(len(aces)))
	if acl == nil do return false
	ok := true
	for ace in aces {
		entry: rawptr
		subject := ancestor_exact_image().subject
		ok = ancestor_fixture_acl_create(&acl, &entry) == 0 && entry != nil &&
			ancestor_fixture_acl_tag(entry, ace.tag) == 0 &&
			ancestor_fixture_acl_mask(entry, ace.rights) == 0 &&
			ancestor_fixture_acl_subject(entry, &subject) == 0
		if !ok do break
	}
	ok = ok && ancestor_fixture_acl_set(fd, acl, 0x100) == 0
	return ancestor_fixture_acl_free(acl) == 0 && ok
}

@(private = "file")
ancestor_fixture_account :: proc(uid: posix.uid_t, candidate: string) -> bool {
	// The coordinator's private TMPDIR can itself be inside the actual
	// account home. Supply a synthetic record only for our disposable leaf.
	slash := strings.last_index_byte(candidate, '/')
	if slash < 1 || candidate[slash:] != "/home" do return ees_local_account_home(uid, candidate)
	parent := candidate[:slash]
	end := strings.last_index_byte(parent, '/')
	return end >= 0 && strings.has_prefix(parent[end+1:], "eventancestor-") && uid == posix.geteuid()
}

@(private = "file")
ancestor_fixture_component :: proc(fd: i32, st: posix.stat_t, prefix: string, ancestor: bool) -> bool {
	return ees_base_component(fd, st, prefix, ancestor, ancestor_fixture_account)
}

@(private = "file")
ancestor_fixture_path :: proc(t: ^testing.T, path: string) -> cstring {
	c_path, err := strings.clone_to_cstring(path, context.temp_allocator)
	testing.expect(t, err == nil)
	return c_path
}

@(test)
events_ancestor_descriptor_walk_and_replacement :: proc(t: ^testing.T) {
	parent := ees_env("TMPDIR")
	if !testing.expect(t, posix.geteuid() != 0 && ees_absolute(parent),
		"run unprivileged with a private TMPDIR") {
		return
	}
	run, err := os.make_directory_temp(parent, "eventancestor-*", context.temp_allocator)
	if !testing.expect(t, err == nil) do return
	defer testing.expect(t, os.remove_all(run) == nil)
	resolved: [1024]u8
	run_c := ancestor_fixture_path(t, run)
	if !testing.expect(t, run_c != nil && posix.realpath(run_c, &resolved[0]) != nil) do return
	home := ees_join({string(cstring(&resolved[0])), "/home"}, context.temp_allocator)
	base := ees_join({home, "/base"}, context.temp_allocator)
	events := ees_join({base, "/events"}, context.temp_allocator)
	if !testing.expect(t, home != "" && base != "" && events != "") do return
	if !testing.expect(t, os.make_directory_all(events, {.Read_User, .Write_User, .Execute_User}) == nil) do return

	home_fd, found := ees_open_directory(home)
	if !testing.expect_value(t, found, Ees_Found.Ok) do return
	defer testing.expect(t, posix.close(posix.FD(home_fd)) == .OK)
	defer testing.expect(t, ancestor_fixture_set_acl(home_fd, {}))
	if !testing.expect_value(t, ees_acl_read(home_fd, true), Ees_Acl_Kind.Absent) do return
	if !testing.expect(t, ancestor_fixture_set_acl(home_fd, {})) do return
	testing.expect_value(t, ees_acl_read(home_fd, true), Ees_Acl_Kind.Absent)
	if !testing.expect(t, ancestor_fixture_set_acl(home_fd, {ANCESTOR_FIXTURE_DENY})) do return
	testing.expect_value(t, ees_acl_read(home_fd, true), Ees_Acl_Kind.Delete_Deny)
	testing.expect(t, !ees_remote_no_acl(home_fd))
	terminal, terminal_found := ees_walk_directory(home, ancestor_fixture_component)
	if terminal >= 0 do testing.expect(t, posix.close(posix.FD(terminal)) == .OK)
	testing.expect_value(t, terminal_found, Ees_Found.Unsafe)

	root, opened := ees_open_directory(events)
	if !testing.expect_value(t, opened, Ees_Found.Ok) do return
	defer testing.expect(t, posix.close(posix.FD(root)) == .OK)
	config := Ees_Config{root = events, root_fd = root}
	host := Ees_Sources{config = &config}
	host.remote.base_fd = -1
	defer if host.remote.base_fd >= 0 {
		testing.expect(t, posix.close(posix.FD(host.remote.base_fd)) == .OK)
	}

	if !testing.expect(t, ees_pin_base_with_check(&host, ancestor_fixture_component)) do return
	testing.expect(t, !ees_remote_base_current(&host), "production never uses the synthetic home record")
	testing.expect(t, ees_base_current_with_check(&host, ancestor_fixture_component))

	for fd in ([]i32{host.remote.base_fd, root}) {
		defer testing.expect(t, ancestor_fixture_set_acl(fd, {}))
		if !testing.expect(t, ancestor_fixture_set_acl(fd, {ANCESTOR_FIXTURE_DENY})) do return
		testing.expect(t, !ees_base_current_with_check(&host, ancestor_fixture_component),
			"BASE and events require ACL absence")
	}
	testing.expect(t, ees_base_current_with_check(&host, ancestor_fixture_component))

	for aces in ([][]Ancestor_Fixture_Ace{
		{ANCESTOR_FIXTURE_DENY, ANCESTOR_FIXTURE_DENY},
		{ANCESTOR_FIXTURE_DENY, ANCESTOR_FIXTURE_ALLOW},
		{ANCESTOR_FIXTURE_ALLOW, ANCESTOR_FIXTURE_DENY},
		{ANCESTOR_FIXTURE_ALLOW},
	}) {
		if !testing.expect(t, ancestor_fixture_set_acl(home_fd, aces)) do return
		testing.expect(t, !ees_base_current_with_check(&host, ancestor_fixture_component))
	}
	if !testing.expect(t, ancestor_fixture_set_acl(home_fd, {})) do return
	testing.expect_value(t, ees_acl_read(home_fd, true), Ees_Acl_Kind.Absent)
	testing.expect(t, ees_base_current_with_check(&host, ancestor_fixture_component))

	if !testing.expect(t, posix.fchmod(posix.FD(home_fd), {.IRUSR, .IWUSR, .IXUSR, .IWGRP}) == .OK) do return
	testing.expect(t, !ees_base_current_with_check(&host, ancestor_fixture_component))
	if !testing.expect(t, posix.fchmod(posix.FD(home_fd), {.IRUSR, .IWUSR, .IXUSR}) == .OK) do return
	testing.expect(t, ees_base_current_with_check(&host, ancestor_fixture_component))
	config.root = ees_join({base, "/../base/events"}, context.temp_allocator)
	testing.expect(t, !ees_base_current_with_check(&host, ancestor_fixture_component))
	config.root = events

	base_c := ancestor_fixture_path(t, base)
	moved := ancestor_fixture_path(t, ees_join({home, "/moved"}, context.temp_allocator))
	if !testing.expect(t, base_c != nil && moved != nil && posix.rename(base_c, moved) == 0) do return
	if !testing.expect(t, posix.symlink(moved, base_c) == .OK) do return
	testing.expect(t, !ees_base_current_with_check(&host, ancestor_fixture_component))
	if !testing.expect(t, posix.unlink(base_c) == .OK &&
		os.make_directory_all(events, {.Read_User, .Write_User, .Execute_User}) == nil) {
		return
	}
	testing.expect(t, !ees_base_current_with_check(&host, ancestor_fixture_component))
}
