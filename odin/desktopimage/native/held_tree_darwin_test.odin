#+test

#+build darwin
package imagenative

import "core:crypto/sha2"
import "core:mem"
import "core:os"
import "core:slice"
import "core:sys/posix"
import "core:testing"
import image ".."
import dd "../../desktopdelivery"

foreign import held_tree_test_libc "system:c"
foreign held_tree_test_libc {
	@(private = "file", link_name = "fsetxattr")
	held_tree_test_setxattr :: proc "c" (fd: i32, name: cstring, value: rawptr, size: uint, position: u32, options: i32) -> i32 ---
}

@(private = "file")
Tree_Test_Fault :: enum {
	None, Extra_Top, Case_App, Extra_Resource, Missing_Seal, Changed_Plist,
	Changed_Icon, Wrong_Mode, Load_Path, Both_Tickets, No_Attribute, Wrong_Attribute_Host,
	Bad_Digest, Bad_Length, Bad_Identity, Replaced, Hard_Link, Symlink, FIFO, Callback_IO,
}

@(private = "file")
Tree_Test_Observer :: struct {
	scratch: [256]u8,
	fault: Tree_Test_Fault,
	calls: int,
	roles: [dd.Role]bool,
}

@(private = "file")
Tree_Test_Fixture :: struct {
	path: string,
	parent: ^os.File,
	parent_id, app_id: dd.Root_ID,
	stage: dd.Bundle,
	reader: Tree_Test_Observer,
}

// Inert arm64 executable bytes with the approved dyld path and a signature
// command whose four payload bytes are entirely synthetic. Never executed.
@(private = "file")
TREE_TEST_MACH :: [27]u32le{
	0xfeedfacf, 0x0100000c, 0, 2, 3, 72, 0, 0,
	0x32, 24, 1, 0x000e0000, 0x000e0000, 0,
	0x0e, 32, 12, 0x7273752f, 0x62696c2f, 0x6c79642f, 0x64, 0,
	0x1d, 16, 104, 4, 1,
}

@(private = "file")
tree_test_digest :: proc(bytes: []u8) -> (result: dd.Digest) {
	hash: sha2.Context_256
	sha2.init_256(&hash)
	for at := 0; at < len(bytes); at += 13 {
		sha2.update(&hash, bytes[at:min(at + 13, len(bytes))])
	}
	sha2.final(&hash, result[:])
	return
}

@(private = "file")
tree_test_write :: proc(parent: posix.FD, name: cstring, mode: u16, bytes: []u8) -> bool {
	fd := posix.openat(parent, name, {.WRONLY, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC}, transmute(posix.mode_t)mode)
	if fd < 0 do return false
	// Fix the mode regardless of the test process umask.
	ok := posix.fchmod(fd, transmute(posix.mode_t)mode) == .OK
	remaining := bytes
	for ok && len(remaining) > 0 {
		n := posix.write(fd, raw_data(remaining), uint(len(remaining)))
		if n < 0 && posix.errno() == .EINTR do continue
		ok = n > 0 && n <= len(remaining)
		if ok do remaining = remaining[n:]
	}
	closed := posix.close(fd)
	return ok && closed == .OK
}

@(private = "file")
tree_test_directory :: proc(parent: posix.FD, name: cstring) -> posix.FD {
	if posix.mkdirat(parent, name, transmute(posix.mode_t)u16(0o755)) != .OK do return -1
	fd := posix.openat(parent, name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if fd >= 0 && posix.fchmod(fd, transmute(posix.mode_t)u16(0o755)) != .OK {
		_ = posix.close(fd)
		return -1
	}
	return fd
}

@(private = "file")
tree_test_identity :: proc(s: posix.stat_t) -> dd.Root_ID {
	return {u64(u32(s.st_dev)), u64(s.st_ino)}
}

@(private = "file")
tree_test_observe :: proc(data: rawptr, request: Held_Tree_File_Request) -> (Held_Tree_File_Observation, dd.Error) {
	reader := (^Tree_Test_Observer)(data)
	if reader == nil do return {}, .Invalid
	reader.calls += 1
	if reader.fault == .Callback_IO do return {}, .IO
	if request.kind == .Executable {
		expected := [dd.Role]string{.App = "noko-app", .CLI = "noko", .Storage = "noko-storage"}
		if string(request.leaf) != expected[request.role] || request.mode != 0o755 ||
		   request.max_bytes != dd.MAX_IMAGE_BYTES {
			return {}, .Invalid
		}
		reader.roles[request.role] = true
	}
	fd := posix.openat(request.parent, request.leaf, {.NOFOLLOW, .NONBLOCK, .CLOEXEC})
	if fd < 0 do return {}, .IO
	for &b in reader.scratch do b = 0xaa
	total := 0
	ok := true
	s: posix.stat_t
	ok = posix.fstat(fd, &s) == .OK
	for ok && total < len(reader.scratch) {
		n := posix.read(fd, raw_data(reader.scratch[total:]), uint(len(reader.scratch) - total))
		if n < 0 && posix.errno() == .EINTR do continue
		if n <= 0 {
			ok = n == 0
			break
		}
		total += n
	}
	closed := posix.close(fd)
	if !ok || closed != .OK || total == len(reader.scratch) do return {}, .IO
	bytes := reader.scratch[:total]
	got := Held_Tree_File_Observation{tree_test_identity(s), u64(total), tree_test_digest(bytes), bytes}
	switch reader.fault {
	case .Bad_Digest: got.digest[0] ~= 1
	case .Bad_Length: got.length += 1
	case .Bad_Identity: got.id.inode ~= 1
	case .Replaced:
		if string(request.leaf) == "noko" {
			if !tree_test_write(request.parent, ".replacement", request.mode, bytes) ||
			   posix.renameat(request.parent, ".replacement", request.parent, request.leaf) != .OK {
				return {}, .IO
			}
		}
	case .None, .Extra_Top, .Case_App, .Extra_Resource, .Missing_Seal, .Changed_Plist,
	     .Changed_Icon, .Wrong_Mode, .Load_Path, .Both_Tickets, .No_Attribute, .Wrong_Attribute_Host,
	     .Hard_Link, .Symlink, .FIFO, .Callback_IO:
	}
	return got, .None
}

@(private = "file")
tree_test_fixture_destroy :: proc(t: ^testing.T, fixture: ^Tree_Test_Fixture) {
	if fixture.parent != nil do testing.expect_value(t, os.close(fixture.parent), nil)
	if fixture.path != "" {
		testing.expect_value(t, os.remove_all(fixture.path), nil)
		delete(fixture.path, context.allocator)
	}
}

@(private = "file")
tree_test_fixture :: proc(t: ^testing.T, fixture: ^Tree_Test_Fixture, layout: image.App_Ticket_Layout,
                          fault := Tree_Test_Fault.None, revision := u32(1), attribute_on_file := false) -> bool {
	path, made := os.make_directory_temp("", "noko held tree-*", context.allocator)
	if !testing.expect_value(t, made, nil) do return false
	fixture.path = path
	file, opened := os.open(path)
	if !testing.expect_value(t, opened, nil) do return false
	fixture.parent = file
	parent := posix.FD(os.fd(file))
	parent_stat, app_stat: posix.stat_t
	if !testing.expect(t, posix.fstat(parent, &parent_stat) == .OK) do return false
	fixture.parent_id = tree_test_identity(parent_stat)

	app_name: cstring = "noko.app" if fault == .Case_App else "Noko.app"
	app := tree_test_directory(parent, app_name)
	if !testing.expect(t, app >= 0) do return false
	defer testing.expect_value(t, posix.close(app), .OK)
	if !testing.expect(t, posix.fstat(app, &app_stat) == .OK) do return false
	fixture.app_id = tree_test_identity(app_stat)
	contents := tree_test_directory(app, "Contents")
	if !testing.expect(t, contents >= 0) do return false
	defer testing.expect_value(t, posix.close(contents), .OK)
	macos := tree_test_directory(contents, "MacOS")
	if !testing.expect(t, macos >= 0) do return false
	defer testing.expect_value(t, posix.close(macos), .OK)
	resources := tree_test_directory(contents, "Resources")
	if !testing.expect(t, resources >= 0) do return false
	defer testing.expect_value(t, posix.close(resources), .OK)
	signature := tree_test_directory(contents, "_CodeSignature")
	if !testing.expect(t, signature >= 0) do return false
	defer testing.expect_value(t, posix.close(signature), .OK)

	plist := "inert reviewed plist"
	icon := "inert reviewed icon"
	plist_file := "inert swapped! plist" if fault == .Changed_Plist else plist
	icon_file := "inert swapped! icon" if fault == .Changed_Icon else icon
	fixture.stage.members = {
		{"Contents", .Directory, .App, 0o755, 0, {}},
		{"Contents/Info.plist", .Plist, .App, 0o644, u64(len(plist)), tree_test_digest(transmute([]u8)plist)},
		{"Contents/MacOS", .Directory, .App, 0o755, 0, {}},
		{"Contents/MacOS/noko", .Executable, .CLI, 0o755, 108, {}},
		{"Contents/MacOS/noko-app", .Executable, .App, 0o755, 108, {}},
		{"Contents/MacOS/noko-storage", .Executable, .Storage, 0o755, 108, {}},
		{"Contents/Resources", .Directory, .App, 0o755, 0, {}},
		{"Contents/Resources/NokoAppIcon.icns", .Icon, .App, 0o644, u64(len(icon)), tree_test_digest(transmute([]u8)icon)},
	}
	if !testing.expect(t, tree_test_write(contents, "Info.plist", 0o644, transmute([]u8)plist_file) &&
	                      tree_test_write(resources, "NokoAppIcon.icns", 0o644, transmute([]u8)icon_file)) {
		return false
	}
	if fault != .Missing_Seal &&
	   !testing.expect(t, tree_test_write(signature, "CodeResources", 0o644, transmute([]u8)string("seal"))) {
		return false
	}
	if layout == .Separate_File || fault == .Both_Tickets {
		if !testing.expect(t, tree_test_write(contents, "CodeResources", 0o644, transmute([]u8)string("ticket"))) do return false
	}
	leaves := [3]cstring{"noko", "noko-app", "noko-storage"}
	for leaf, i in leaves {
		words := TREE_TEST_MACH
		words[26] = u32le(21 + u32(i))
		fixture.stage.members[3+i].digest = tree_test_digest(mem.slice_to_bytes(words[:]))
		words[26] = u32le(revision*100 + u32(i))
		mode: u16 = 0o755
		if i == 0 {
			#partial switch fault {
			case .Wrong_Mode: mode = 0o644
			case .Load_Path: words[17] = 0x72737521
			case .Symlink:
				if !testing.expect_value(t, posix.symlinkat("noko-app", macos, leaf), .OK) do return false
				continue
			case .FIFO:
				if !testing.expect_value(t, posix.mkfifoat(macos, leaf, transmute(posix.mode_t)mode), .OK) do return false
				continue
			}
		}
		if !testing.expect(t, tree_test_write(macos, leaf, mode, mem.slice_to_bytes(words[:]))) do return false
	}

	#partial switch fault {
	case .Hard_Link:
		if !testing.expect_value(t, posix.unlinkat(macos, "noko", {}), .OK) ||
		   !testing.expect_value(t, posix.linkat(macos, "noko-app", macos, "noko", {}), .OK) {
			return false
		}
	case .Extra_Top:
		if !testing.expect(t, tree_test_write(parent, ".hidden", 0o644, transmute([]u8)string("extra"))) do return false
	case .Extra_Resource:
		if !testing.expect(t, tree_test_write(resources, ".hidden", 0o644, transmute([]u8)string("extra"))) do return false
	}
	if layout == .Attribute && fault != .No_Attribute {
		host := app
		if fault == .Wrong_Attribute_Host do host = contents
		if attribute_on_file {
			host = posix.openat(signature, "CodeResources", {.NOFOLLOW, .CLOEXEC})
			if !testing.expect(t, host >= 0) do return false
		}
		ticket := transmute([]u8)string("fixture attribute ticket")
		set := held_tree_test_setxattr(i32(host), "org.noko.fixture-ticket", raw_data(ticket), uint(len(ticket)), 0, 0)
		if attribute_on_file && !testing.expect_value(t, posix.close(host), .OK) do return false
		if !testing.expect_value(t, set, 0) do return false
	}

	fixture.reader.fault = fault
	return true
}

@(private = "file")
tree_test_walk :: proc(fixture: ^Tree_Test_Fixture, layout: image.Inventory_Layout,
                       phase := Held_Tree_Phase.Final, allocator := context.allocator) -> (Held_Tree, dd.Error) {
	// lifetime: the observer borrows fixture and its scratch during this call.
	return observe_held_app_tree(posix.FD(os.fd(fixture.parent)), fixture.parent_id, fixture.app_id,
	                            &fixture.stage, layout, phase, {&fixture.reader, tree_test_observe}, allocator)
}

@(test)
held_tree_file_ticket_owns_exact_rows_and_executables :: proc(t: ^testing.T) {
	fixture: Tree_Test_Fixture
	defer tree_test_fixture_destroy(t, &fixture)
	if !tree_test_fixture(t, &fixture, .Separate_File) do return
	got, err := tree_test_walk(&fixture, {.Separate_File, "", ""})
	defer held_tree_destroy(&got)
	if !testing.expect_value(t, err, dd.Error.None) do return
	expected := [12]string{
		"", "Contents", "Contents/CodeResources", "Contents/Info.plist", "Contents/MacOS",
		"Contents/MacOS/noko", "Contents/MacOS/noko-app", "Contents/MacOS/noko-storage",
		"Contents/Resources", "Contents/Resources/NokoAppIcon.icns",
		"Contents/_CodeSignature", "Contents/_CodeSignature/CodeResources",
	}
	testing.expect(t, got.count == len(expected) && got.final.count == 12 && got.final_digest != {})
	testing.expect(t, got.app_id == fixture.app_id && got.parent_id == fixture.parent_id && got.final.attribute == {})
	testing.expect(t, fixture.reader.calls == 7 && fixture.reader.roles == {.App = true, .CLI = true, .Storage = true})
	for path, i in expected {
		testing.expect(t, got.final.members[i].path == path && got.members[i].row == got.final.members[i])
		testing.expect(t, got.members[i].id.device == fixture.app_id.device && got.members[i].id.inode != 0)
	}
	ticket, seal := got.final.members[2], got.final.members[11]
	testing.expect(t, ticket.kind == .Ticket && seal.kind == .Seal && ticket.mode == 0o644 && seal.mode == 0o644)
	testing.expect(t, ticket.digest == tree_test_digest(transmute([]u8)string("ticket")) &&
	                  seal.digest == tree_test_digest(transmute([]u8)string("seal")))
	fixture.reader.scratch = {}
	roles := [3]dd.Role{.CLI, .App, .Storage}
	for role, i in roles {
		expected_mach := TREE_TEST_MACH
		expected_mach[26] = u32le(100 + u32(i))
		testing.expect(t, slice.equal(got.executables[role], mem.slice_to_bytes(expected_mach[:])))
	}
	held_tree_destroy(&got)
	testing.expect(t, got.phase == .Invalid && got.count == 0 && got.executables[.App] == nil)
}

@(test)
held_tree_attribute_and_pre_ticket_have_distinct_results :: proc(t: ^testing.T) {
	for on_file in ([2]bool{false, true}) {
		fixture: Tree_Test_Fixture
		defer tree_test_fixture_destroy(t, &fixture)
		if !tree_test_fixture(t, &fixture, .Attribute, attribute_on_file = on_file) do return
		name := [len("org.noko.fixture-ticket")]u8{}
		copy(name[:], "org.noko.fixture-ticket")
		path := image.APP_SEAL_PATH if on_file else ""
		layout := image.Inventory_Layout{.Attribute, path, string(name[:])}
		tree, err := tree_test_walk(&fixture, layout)
		defer held_tree_destroy(&tree)
		if !testing.expect_value(t, err, dd.Error.None) do return
		name[0] = 'z'
		testing.expect(t, tree.count == 11 && tree.final.count == 11 && tree.final_digest != {})
		testing.expect(t, tree.final.attribute.name == "org.noko.fixture-ticket" && tree.final.attribute.path == path &&
		                  tree.final.attribute.length == 24 &&
		                  tree.final.attribute.digest == tree_test_digest(transmute([]u8)string("fixture attribute ticket")))
		refused, why := tree_test_walk(&fixture, {.Attribute, path, "org.noko.fixture-ticket"}, .Pre_Ticket)
		testing.expect(t, why == .Metadata && refused.phase == .Invalid)
		held_tree_destroy(&refused)
	}
	pre: Tree_Test_Fixture
	defer tree_test_fixture_destroy(t, &pre)
	if !tree_test_fixture(t, &pre, .Invalid) do return
	layouts := [2]image.Inventory_Layout{{.Separate_File, "", ""}, {.Attribute, "", "org.noko.fixture-ticket"}}
	for layout in layouts {
		snapshot, err := tree_test_walk(&pre, layout, .Pre_Ticket)
		testing.expect(t, err == .None && snapshot.phase == .Pre_Ticket && snapshot.count == 11 &&
		                  snapshot.final == {} && snapshot.final_digest == {})
		held_tree_destroy(&snapshot)
		final, missing := tree_test_walk(&pre, layout)
		testing.expect(t, missing != .None && final.phase == .Invalid)
		held_tree_destroy(&final)
	}
}

@(test)
held_tree_refuses_filesystem_and_callback_substitution :: proc(t: ^testing.T) {
	cases := []struct{fault: Tree_Test_Fault, error: dd.Error}{
		{.Extra_Top, .Membership}, {.Case_App, .Membership}, {.Extra_Resource, .Membership},
		{.Missing_Seal, .Membership}, {.Changed_Plist, .Pin}, {.Changed_Icon, .Pin},
		{.Wrong_Mode, .Metadata}, {.Load_Path, .Image}, {.Both_Tickets, .Membership},
		{.No_Attribute, .Metadata}, {.Wrong_Attribute_Host, .Metadata},
		{.Bad_Digest, .Pin}, {.Bad_Length, .Bounds}, {.Bad_Identity, .Identity},
		{.Replaced, .Identity}, {.Hard_Link, .Identity}, {.Symlink, .Metadata},
		{.FIFO, .Metadata}, {.Callback_IO, .IO},
	}
	for item in cases {
		fixture: Tree_Test_Fixture
		defer tree_test_fixture_destroy(t, &fixture)
		layout := image.Inventory_Layout{ticket = .Separate_File}
		if item.fault == .Both_Tickets || item.fault == .No_Attribute || item.fault == .Wrong_Attribute_Host {
			layout = {.Attribute, "", "org.noko.fixture-ticket"}
		}
		if !tree_test_fixture(t, &fixture, layout.ticket, item.fault) do return
		got, err := tree_test_walk(&fixture, layout)
		// Both_Tickets has a real, correctly hosted attribute plus an extra file.
		testing.expectf(t, err == item.error && got.phase == .Invalid && got.count == 0 &&
		                got.executables[.CLI] == nil && got.final_digest == {}, "%v: got %v", item.fault, err)
		held_tree_destroy(&got)
	}
}

@(test)
held_tree_mount_requires_read_only_and_independent_subject :: proc(t: ^testing.T) {
	original, copy_fixture, other: Tree_Test_Fixture
	defer tree_test_fixture_destroy(t, &original)
	defer tree_test_fixture_destroy(t, &copy_fixture)
	defer tree_test_fixture_destroy(t, &other)
	if !tree_test_fixture(t, &original, .Separate_File) ||
	   !tree_test_fixture(t, &copy_fixture, .Separate_File) ||
	   !tree_test_fixture(t, &other, .Separate_File, revision = 2) {
		return
	}
	layout := image.Inventory_Layout{ticket = .Separate_File}
	frozen, err := tree_test_walk(&original, layout)
	defer held_tree_destroy(&frozen)
	if !testing.expect_value(t, err, dd.Error.None) do return
	duplicate, copy_err := tree_test_walk(&copy_fixture, layout)
	defer held_tree_destroy(&duplicate)
	testing.expect(t, copy_err == .None && duplicate.final_digest == frozen.final_digest &&
	                  duplicate.app_id != frozen.app_id)
	swapped, other_err := tree_test_walk(&other, layout)
	defer held_tree_destroy(&swapped)
	testing.expect(t, other_err == .None && swapped.final_digest != frozen.final_digest &&
	                  swapped.app_id != frozen.app_id)
	root := posix.FD(os.fd(other.parent))
	// lifetime: the observer borrows other.reader through both synchronous calls.
	observer := Held_Tree_Observer{&other.reader, tree_test_observe}
	other.reader.calls = 0
	rejected, why := observe_held_mount_tree(root, other.parent_id, other.app_id, &other.stage,
	                                        layout, frozen.final_digest, observer, context.allocator)
	testing.expect(t, why == .Metadata && rejected.phase == .Invalid && other.reader.calls == 0)
	held_tree_destroy(&rejected)
	bad_pin, pin_err := observe_held_mount_tree(root, original.parent_id, other.app_id, &other.stage,
	                                           layout, frozen.final_digest, observer, context.allocator)
	testing.expect(t, pin_err == .Identity && bad_pin.phase == .Invalid && other.reader.calls == 0)
	held_tree_destroy(&bad_pin)
}

@(private = "file")
Tree_Test_Allocator :: struct {
	backing: mem.Allocator,
	calls, fail_at: int,
}

@(private = "file")
tree_test_fail_alloc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
                            old: rawptr, old_size: int, loc := #caller_location) -> ([]u8, mem.Allocator_Error) {
	state := (^Tree_Test_Allocator)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		state.calls += 1
		if state.calls == state.fail_at do return nil, .Out_Of_Memory
	}
	return state.backing.procedure(state.backing.data, mode, size, alignment, old, old_size, loc)
}

@(test)
held_tree_allocation_failures_return_empty_owner :: proc(t: ^testing.T) {
	fixture: Tree_Test_Fixture
	defer tree_test_fixture_destroy(t, &fixture)
	if !tree_test_fixture(t, &fixture, .Attribute) do return
	state := Tree_Test_Allocator{backing = context.allocator}
	// lifetime: destroy each result before the allocator state goes out of scope.
	allocator := mem.Allocator{procedure = tree_test_fail_alloc, data = &state}
	layout := image.Inventory_Layout{.Attribute, "", "org.noko.fixture-ticket"}
	baseline, err := tree_test_walk(&fixture, layout, allocator = allocator)
	held_tree_destroy(&baseline)
	if !testing.expect(t, err == .None && state.calls >= 6) do return
	count := state.calls
	for fail_at in 1..=count {
		state.calls, state.fail_at = 0, fail_at
		owner, failure := tree_test_walk(&fixture, layout, allocator = allocator)
		testing.expectf(t, failure == .Allocation && owner.phase == .Invalid && owner.executables[.App] == nil,
		                "allocation %d of %d returned %v", fail_at, count, failure)
		held_tree_destroy(&owner)
	}
}
