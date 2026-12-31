#+test

#+build darwin
package imagenative

import "core:crypto/sha2"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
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
	Earlier_File, Ticket_Drift, Extra_Attribute, Forged_Bytes, Callback_Cleanup,
}

@(private = "file")
Tree_Test_Observer :: struct {
	scratch: [256]u8,
	fault: Tree_Test_Fault,
	calls: int,
	roles: [dd.Role]bool,
	pins: ^Held_Tree_Pins,
	root_parent: posix.FD,
}

@(private = "file")
Tree_Test_Fixture :: struct {
	path: string,
	root: ^os.File,
	parent: posix.FD,
	parent_open: bool,
	pins: Held_Tree_Pins,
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
tree_test_identity :: proc(s: posix.stat_t) -> dd.Root_ID {
	return {u64(u32(s.st_dev)), u64(s.st_ino)}
}

@(private = "file")
tree_test_observe :: proc(data: rawptr, request: Held_Tree_File_Request) -> (Held_Tree_File_Observation, Held_Tree_Failure) {
	reader := (^Tree_Test_Observer)(data)
	if reader == nil || reader.pins == nil do return {}, {primary = .Invalid}
	reader.calls += 1
	if reader.fault == .Callback_IO do return {}, {primary = .IO}
	if reader.fault == .Callback_Cleanup do return {}, {.Metadata, .IO}
	found := false
	for pin in reader.pins.members {
		if pin.identity.id != request.id do continue
		if request.policy != pin.policy || request.identity != pin.identity ||
		   request.creation != pin.creation || request.content != pin.content {
			return {}, {primary = .Pin}
		}
		found = true
	}
	scope_slot: [image.MAX_INVENTORY_PATH]u8
	if len(request.scope.slot) > len(scope_slot) do return {}, {primary = .Pin}
	copy(scope_slot[:], request.scope.slot)
	if !found ||
	   (request.policy == .Creation_Pin &&
	    (scope_slot != request.creation.binding.slot || request.scope.parent != request.creation.binding.parent)) ||
	   request.scope.root != reader.pins.root_id || request.scope.run != reader.pins.run ||
	   request.scope.request != reader.pins.request || request.scope.attempt != reader.pins.attempt ||
	   request.scope.kind != .File {
		return {}, {primary = .Pin}
	}
	if request.ticket.mode == .Required &&
	   (request.ticket.host != request.scope.slot || request.ticket.name != "org.noko.fixture-ticket" ||
	    request.ticket_check.mode != .Pinned) {
		return {}, {primary = .Pin}
	}
	if request.kind == .Executable {
		expected := [dd.Role]string{.App = "noko-app", .CLI = "noko", .Storage = "noko-storage"}
		if string(request.leaf) != expected[request.role] || request.mode != 0o755 ||
		   request.max_bytes != dd.MAX_IMAGE_BYTES {
			return {}, {primary = .Invalid}
		}
		reader.roles[request.role] = true
	}
	fd := posix.openat(request.parent, request.leaf, {.NOFOLLOW, .NONBLOCK, .CLOEXEC})
	if fd < 0 do return {}, {primary = .IO}
	for &b in reader.scratch do b = 0xaa
	total := 0
	s: posix.stat_t
	ok := posix.fstat(fd, &s) == .OK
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
	if !ok || total == len(reader.scratch) || closed != .OK {
		return {}, {.IO if !ok || total == len(reader.scratch) else .None, .IO if closed != .OK else .None}
	}
	bytes := reader.scratch[:total]
	got := Held_Tree_File_Observation{tree_test_identity(s), u64(total), tree_test_digest(bytes), bytes}
	#partial switch reader.fault {
	case .Bad_Digest: got.digest[0] ~= 1
	case .Bad_Length: got.length += 1
	case .Bad_Identity: got.id.inode ~= 1
	case .Forged_Bytes:
		if request.kind == .Plist {
			bytes[0] ~= 1
			got.digest = tree_test_digest(bytes)
		}
	case .Replaced:
		if string(request.leaf) == "noko" {
			if !tree_test_write(request.parent, ".replacement", request.mode, bytes) ||
			   posix.renameat(request.parent, ".replacement", request.parent, request.leaf) != .OK {
				return {}, {primary = .IO}
			}
		}
	case .Earlier_File:
		if string(request.leaf) == "noko-app" {
			earlier := posix.openat(request.parent, "noko", {.WRONLY, .NOFOLLOW, .CLOEXEC})
			if earlier < 0 do return {}, {primary = .IO}
			byte := u8(0xff)
			written := posix.pwrite(earlier, &byte, 1, 104)
			closed_earlier := posix.close(earlier)
			if written != 1 || closed_earlier != .OK do return {}, {primary = .IO}
		}
	case .Ticket_Drift:
		if string(request.leaf) == "noko-app" {
			app := posix.openat(reader.root_parent, "Noko.app", {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
			if app < 0 do return {}, {primary = .IO}
			changed := "changed attribute ticket"
			set := held_tree_test_setxattr(i32(app), "org.noko.fixture-ticket", raw_data(changed), uint(len(changed)), 0, 0)
			closed_app := posix.close(app)
			if set != 0 || closed_app != .OK do return {}, {primary = .IO}
		}
	}
	return got, {}
}

@(private = "file")
tree_test_fixture_destroy :: proc(t: ^testing.T, fixture: ^Tree_Test_Fixture) {
	if fixture.parent_open do testing.expect_value(t, posix.close(fixture.parent), .OK)
	if fixture.root != nil do testing.expect_value(t, os.close(fixture.root), nil)
	if fixture.path != "" {
		testing.expect_value(t, os.remove_all(fixture.path), nil)
		delete(fixture.path, context.allocator)
	}
}

// lifetime: fixture owns the newly created private namespace until destroy;
// this synchronous authorization borrows the fixture's run inputs.
@(private = "file")
tree_test_current :: proc(data: rawptr, scope: Held_Metadata_Scope) -> dd.Error {
	pins := (^Held_Tree_Pins)(data)
	if pins == nil || scope.run != pins.run || scope.attempt != pins.attempt ||
	   scope.request != pins.request || scope.root != pins.root_id {
		return .Authority
	}
	return .None
}

@(private = "file")
tree_test_create :: proc(t: ^testing.T, pins: ^Held_Tree_Pins, parent: posix.FD, id: dd.Root_ID,
                         path: string, kind: Held_Metadata_Kind) -> (posix.FD, Held_Metadata_Pin) {
	scope := Held_Metadata_Scope{pins.run, pins.attempt, pins.request, pins.root_id, id, path, kind}
	fd, pin, failure := held_metadata_capture_create(pins.root, parent, scope, {pins, tree_test_current})
	if !testing.expect_value(t, failure, Held_Metadata_Create_Failure{}) do return -1, {}
	testing.expect(t, fd >= 0 && (pin.stamp.tag == 1 || pin.stamp.tag == 2))
	return fd, pin
}

@(private = "file")
tree_test_fill :: proc(fd: posix.FD, mode: u16, bytes: []u8) -> bool {
	remaining := bytes
	for len(remaining) > 0 {
		n := posix.write(fd, raw_data(remaining), uint(len(remaining)))
		if n < 0 && posix.errno() == .EINTR do continue
		if n <= 0 || n > len(remaining) do return false
		remaining = remaining[n:]
	}
	return posix.fchmod(fd, transmute(posix.mode_t)mode) == .OK
}

@(private = "file")
tree_test_fixture :: proc(t: ^testing.T, fixture: ^Tree_Test_Fixture, layout: image.App_Ticket_Layout,
                          fault := Tree_Test_Fault.None, revision := u32(1), attribute_on_file := false) -> bool {
	base := posix.getenv("TMPDIR")
	if !testing.expect(t, base != nil, "Use the coordinator's private TMPDIR") do return false
	prefix := string(base)
	suffix :: "/noko held tree.XXXXXXXX"
	path: [1024]u8
	if !testing.expect(t, len(prefix) + len(suffix) < len(path)) do return false
	copy(path[:], prefix)
	copy(path[len(prefix):], suffix)
	made := posix.mkdtemp(raw_data(path[:]))
	if !testing.expect(t, made != nil) do return false
	owned, alloc := strings.clone(string(made), context.allocator)
	if !testing.expect_value(t, alloc, nil) {
		testing.expect_value(t, os.remove_all(string(made)), nil)
		return false
	}
	fixture.path = owned
	file, opened := os.open(owned)
	if !testing.expect_value(t, opened, nil) do return false
	fixture.root = file
	root := posix.FD(os.fd(file))
	root_stat: posix.stat_t
	if !testing.expect(t, posix.fstat(root, &root_stat) == .OK) do return false
	pins := &fixture.pins
	pins^ = {root = root, root_id = tree_test_identity(root_stat), enclosing = "enclosing"}
	pins.run[0], pins.attempt[0], pins.request[0] = 1, 2, 3
	parent, enclosing_pin := tree_test_create(t, pins, root, pins.root_id, "enclosing", .Directory)
	if parent < 0 do return false
	fixture.parent, fixture.parent_open = parent, true
	pins.enclosing_pin = enclosing_pin
	fixture.parent_id = enclosing_pin.identity.id
	fixture.reader = {pins = pins, root_parent = parent, fault = fault}

	plist := "inert reviewed plist"
	icon := "inert reviewed icon"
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
	fds: [Held_Tree_Slot]posix.FD
	for &fd in fds do fd = -1
	defer for fd in fds {
		if fd >= 0 do testing.expect_value(t, posix.close(fd), .OK)
	}
	app_name := "noko.app" if fault == .Case_App else "Noko.app"
	for spec, slot in HELD_TREE_LAYOUT {
		if slot == .Seal && fault == .Missing_Seal do continue
		if slot == .Ticket && layout != .Separate_File && fault != .Both_Tickets do continue
		containing := parent
		id := fixture.parent_id
		if slot != .App {
			containing = fds[spec.parent]
			id = pins.members[spec.parent].identity.id
		}
		if slot == .CLI && fault == .Symlink {
			if !testing.expect_value(t, posix.symlinkat("noko-app", containing, spec.leaf), .OK) do return false
			continue
		}
		if slot == .CLI && fault == .FIFO {
			if !testing.expect_value(t, posix.mkfifoat(containing, spec.leaf, transmute(posix.mode_t)spec.mode), .OK) do return false
			continue
		}

		relative, joined := strings.concatenate({"enclosing/", app_name, "/" if spec.path != "" else "", spec.path}, context.allocator)
		if !testing.expect_value(t, joined, nil) do return false
		fd, created := tree_test_create(t, pins, containing, id, relative,
			.Directory if spec.kind == .Directory else .File)
		delete(relative, context.allocator)
		if fd < 0 do return false
		fds[slot] = fd
		pin := &pins.members[slot]
		pin^ = {policy = .Creation_Pin, identity = created.identity, creation = created}
		if slot == .App do fixture.app_id = created.identity.id
		if spec.kind == .Directory do continue

		payload: []u8
		words := TREE_TEST_MACH
		switch spec.kind {
		case .Executable:
			i := int(slot) - int(Held_Tree_Slot.CLI)
			words[26] = u32le(21 + u32(i))
			fixture.stage.members[3+i].digest = tree_test_digest(mem.slice_to_bytes(words[:]))
			words[26] = u32le(revision*100 + u32(i))
			if slot == .CLI && fault == .Load_Path do words[17] = 0x72737521
			payload = mem.slice_to_bytes(words[:])
		case .Plist: payload = transmute([]u8)("inert swapped! plist" if fault == .Changed_Plist else plist)
		case .Icon: payload = transmute([]u8)("inert swapped! icon" if fault == .Changed_Icon else icon)
		case .Ticket: payload = transmute([]u8)string("ticket")
		case .Seal: payload = transmute([]u8)string("seal")
		case .Invalid, .Directory: return false
		}
		pin.content = {u64(len(payload)), tree_test_digest(payload)}
		if slot == .Plist && fault == .Forged_Bytes {
			fake: [len("inert reviewed plist")]u8
			copy(fake[:], plist)
			fake[0] ~= 1
			pin.content.digest = tree_test_digest(fake[:])
		}
		mode := u16(0o644) if slot == .CLI && fault == .Wrong_Mode else spec.mode
		if !testing.expect(t, tree_test_fill(fd, mode, payload)) do return false
	}
	if fault == .Both_Tickets do pins.members[.Ticket] = {}
	macos := fds[.MacOS]
	#partial switch fault {
	case .Hard_Link:
		if !testing.expect_value(t, posix.unlinkat(macos, "noko", {}), .OK) ||
		   !testing.expect_value(t, posix.linkat(macos, "noko-app", macos, "noko", {}), .OK) {
			return false
		}
	case .Extra_Top:
		if !testing.expect(t, tree_test_write(parent, ".hidden", 0o644, transmute([]u8)string("extra"))) do return false
	case .Extra_Resource:
		if !testing.expect(t, tree_test_write(fds[.Resources], ".hidden", 0o644, transmute([]u8)string("extra"))) do return false
	case .Extra_Attribute:
		value := "extra"
		if !testing.expect_value(t, held_tree_test_setxattr(i32(parent), "org.noko.extra", raw_data(value), uint(len(value)), 0, 0), 0) {
			return false
		}
	}
	if layout == .Attribute && fault != .No_Attribute {
		host := fds[.App]
		if fault == .Wrong_Attribute_Host do host = fds[.Contents]
		if attribute_on_file do host = fds[.Seal]
		ticket := "fixture attribute ticket"
		set := held_tree_test_setxattr(i32(host), "org.noko.fixture-ticket", raw_data(ticket), uint(len(ticket)), 0, 0)
		if !testing.expect_value(t, set, 0) do return false
	}
	for spec, slot in HELD_TREE_LAYOUT {
		if spec.kind != .Directory do continue
		if !testing.expect_value(t, posix.fchmod(fds[slot], transmute(posix.mode_t)spec.mode), .OK) do return false
	}
	return true
}

@(private = "file")
tree_test_walk :: proc(fixture: ^Tree_Test_Fixture, layout: image.Inventory_Layout,
                       phase := Held_Tree_Phase.Final, allocator := context.allocator) -> (Held_Tree, dd.Error) {
	// lifetime: the observer borrows fixture and its scratch during this call.
	fixture.pins.ticket = {}
	if phase == .Final && layout.ticket == .Attribute do fixture.pins.ticket = {mode = .Measure}
	tree, failure := observe_held_app_tree(fixture.parent, fixture.parent_id, fixture.app_id,
		&fixture.stage, layout, phase, &fixture.pins, {&fixture.reader, tree_test_observe}, allocator)
	if failure.cleanup != .None do return {}, .Recovery_Required
	return tree, failure.primary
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
	root := other.parent
	request := Held_Tree_Mount_Request{other.pins.run, other.pins.attempt, other.pins.request, nil}
	// lifetime: the observer borrows other.reader through both synchronous calls.
	observer := Held_Tree_Observer{&other.reader, tree_test_observe}
	other.reader.calls = 0
	rejected, why := observe_held_mount_tree(root, other.parent_id, other.app_id, &other.stage,
	                                        layout, frozen.final_digest, request, observer, context.allocator)
	testing.expect(t, why == (Held_Tree_Failure{primary = .Metadata}) && rejected.phase == .Invalid && other.reader.calls == 0)
	held_tree_destroy(&rejected)
	bad_pin, pin_err := observe_held_mount_tree(root, original.parent_id, other.app_id, &other.stage,
	                                           layout, frozen.final_digest, request, observer, context.allocator)
	testing.expect(t, pin_err == (Held_Tree_Failure{primary = .Identity}) && bad_pin.phase == .Invalid && other.reader.calls == 0)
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

@(test)
held_tree_requires_independent_creation_evidence_for_exact_slots :: proc(t: ^testing.T) {
	original, other: Tree_Test_Fixture
	defer tree_test_fixture_destroy(t, &original)
	defer tree_test_fixture_destroy(t, &other)
	if !tree_test_fixture(t, &original, .Separate_File) ||
	   !tree_test_fixture(t, &other, .Separate_File) {
		return
	}
	layout := image.Inventory_Layout{ticket = .Separate_File}
	saved := original.pins
	for _, slot in saved.members {
		original.pins.members[slot].creation = {}
		missing, why := tree_test_walk(&original, layout)
		testing.expectf(t, why == .Pin && missing.phase == .Invalid && original.reader.calls == 0,
		                "missing creation pin at %v: %v", slot, why)
		held_tree_destroy(&missing)
		original.pins = saved
	}
	original.pins.enclosing_pin = other.pins.enclosing_pin
	missing, why := tree_test_walk(&original, layout)
	testing.expect(t, why == .Pin && missing.phase == .Invalid && original.reader.calls == 0)
	held_tree_destroy(&missing)
	original.pins = saved

	// Keep the observed file identity and stamp while substituting the slot.
	original.pins.members[.CLI].creation.binding.slot = saved.members[.Main].creation.binding.slot
	wrong_slot, slot_error := tree_test_walk(&original, layout)
	testing.expect(t, slot_error == .Pin && wrong_slot.phase == .Invalid && original.reader.calls == 0)
	held_tree_destroy(&wrong_slot)
	original.pins = saved

	original.pins.members[.Contents].policy = .Absence_Only
	original.pins.members[.Contents].creation = {}
	downgraded, downgrade := tree_test_walk(&original, layout)
	testing.expect(t, downgrade == .Pin && downgraded.phase == .Invalid && original.reader.calls == 0)
	held_tree_destroy(&downgraded)
	original.pins = saved

	if original.pins.members[.App].creation.stamp.tag == 1 {
		original.pins.members[.App].creation.stamp = {tag = 2}
		original.pins.members[.App].creation.stamp.digest[0] = 1
	} else {
		original.pins.members[.App].creation.stamp = HELD_METADATA_ABSENT
	}
	wrong_stamp, stamp_error := tree_test_walk(&original, layout)
	testing.expect(t, stamp_error == .Metadata && wrong_stamp.phase == .Invalid && original.reader.calls == 0)
	held_tree_destroy(&wrong_stamp)
	original.pins = saved

	original.pins.members[.Ticket].content.digest[0] ~= 1
	wrong_bytes, bytes_error := tree_test_walk(&original, layout)
	testing.expect(t, bytes_error == .Pin && wrong_bytes.phase == .Invalid && original.reader.calls == 1)
	held_tree_destroy(&wrong_bytes)
	original.pins = saved
	original.reader.calls = 0

	scope := Held_Metadata_Scope{saved.run, saved.attempt, saved.request,
		saved.root_id, saved.root_id, saved.enclosing, .Directory}
	fd, pin, collision := held_metadata_capture_create(saved.root, saved.root, scope, {&original.pins, tree_test_current})
	if fd >= 0 do testing.expect_value(t, posix.close(fd), .OK)
	testing.expect(t, fd < 0 && pin == {} && collision == (Held_Metadata_Create_Failure{primary = .Identity}))

	reopened, err := tree_test_walk(&original, layout)
	defer held_tree_destroy(&reopened)
	testing.expect(t, err == .None && reopened.phase == .Final && original.reader.calls == 7)
}

@(test)
held_tree_revalidates_earlier_nodes_after_later_callbacks :: proc(t: ^testing.T) {
	for fault in ([2]Tree_Test_Fault{.Earlier_File, .Ticket_Drift}) {
		fixture: Tree_Test_Fixture
		defer tree_test_fixture_destroy(t, &fixture)
		layout := image.Inventory_Layout{.Attribute, "", "org.noko.fixture-ticket"}
		if !tree_test_fixture(t, &fixture, layout.ticket, fault) do return
		got, err := tree_test_walk(&fixture, layout)
		defer held_tree_destroy(&got)
		// The later callback runs for main, after plist and CLI, and before storage.
		testing.expectf(t, (err == .Identity || (fault == .Ticket_Drift && err == .Metadata)) &&
		                fixture.reader.calls == 3 && !fixture.reader.roles[.Storage] && got.phase == .Invalid &&
		                got.executables[.CLI] == nil && got.final_digest == {}, "%v: %v", fault, err)
	}
}

@(test)
held_tree_verifies_callback_bytes_against_its_own_file :: proc(t: ^testing.T) {
	fixture: Tree_Test_Fixture
	defer tree_test_fixture_destroy(t, &fixture)
	if !tree_test_fixture(t, &fixture, .Attribute, .Forged_Bytes) do return
	layout := image.Inventory_Layout{.Attribute, "", "org.noko.fixture-ticket"}
	got, err := tree_test_walk(&fixture, layout)
	defer held_tree_destroy(&got)
	testing.expect(t, err == .Pin && fixture.reader.calls == 1 && got.phase == .Invalid && got.count == 0)
}

@(test)
held_tree_rejects_extra_metadata_and_requires_the_selected_ticket_value :: proc(t: ^testing.T) {
	extra, fixture: Tree_Test_Fixture
	defer tree_test_fixture_destroy(t, &extra)
	defer tree_test_fixture_destroy(t, &fixture)
	layout := image.Inventory_Layout{.Attribute, image.APP_SEAL_PATH, "org.noko.fixture-ticket"}
	if !tree_test_fixture(t, &extra, .Attribute, .Extra_Attribute, attribute_on_file = true) ||
	   !tree_test_fixture(t, &fixture, .Attribute, attribute_on_file = true) {
		return
	}
	got, err := tree_test_walk(&extra, layout)
	defer held_tree_destroy(&got)
	testing.expect(t, err == .Metadata && got.phase == .Invalid && extra.reader.calls == 0)

	reserved := layout
	reserved.attribute_name = "com.apple.Provenance"
	refused, why := tree_test_walk(&fixture, reserved)
	defer held_tree_destroy(&refused)
	testing.expect(t, why == .Pin && refused.phase == .Invalid && fixture.reader.calls == 0)

	value := "fixture attribute ticket"
	fixture.pins.ticket = {mode = .Pinned, value = {u64(len(value)), tree_test_digest(transmute([]u8)value)}}
	fixture.pins.ticket.value.digest[0] ~= 1
	observer := Held_Tree_Observer{&fixture.reader, tree_test_observe}
	wrong, failure := observe_held_app_tree(fixture.parent, fixture.parent_id, fixture.app_id,
		&fixture.stage, layout, .Final, &fixture.pins, observer, context.allocator)
	defer held_tree_destroy(&wrong)
	testing.expect(t, failure == (Held_Tree_Failure{primary = .Metadata}) &&
	                  wrong.phase == .Invalid && fixture.reader.calls == 0)
	fixture.pins.ticket.value.digest[0] ~= 1
	pinned, accepted := observe_held_app_tree(fixture.parent, fixture.parent_id, fixture.app_id,
		&fixture.stage, layout, .Final, &fixture.pins, observer, context.allocator)
	defer held_tree_destroy(&pinned)
	testing.expect(t, accepted == {} && pinned.phase == .Final && fixture.reader.calls == 6)
}

@(test)
held_tree_preserves_primary_and_callback_cleanup_failures :: proc(t: ^testing.T) {
	fixture: Tree_Test_Fixture
	defer tree_test_fixture_destroy(t, &fixture)
	if !tree_test_fixture(t, &fixture, .Separate_File, .Callback_Cleanup) do return
	layout := image.Inventory_Layout{ticket = .Separate_File}
	tree, failure := observe_held_app_tree(fixture.parent, fixture.parent_id, fixture.app_id,
		&fixture.stage, layout, .Final, &fixture.pins, {&fixture.reader, tree_test_observe}, context.allocator)
	defer held_tree_destroy(&tree)
	testing.expect(t, failure == (Held_Tree_Failure{.Metadata, .IO}) && tree.phase == .Invalid &&
	                  tree.count == 0 && fixture.reader.calls == 1)
}

@(test)
held_tree_requires_proven_absence_for_unwitnessed_tool_nodes :: proc(t: ^testing.T) {
	fixture: Tree_Test_Fixture
	defer tree_test_fixture_destroy(t, &fixture)
	if !tree_test_fixture(t, &fixture, .Separate_File) do return
	layout := image.Inventory_Layout{ticket = .Separate_File}
	seal := &fixture.pins.members[.Seal]
	provenance := seal.creation.stamp
	seal.creation = {}
	seal.policy = .Absence_Only

	tree, failure := tree_test_walk(&fixture, layout)
	defer held_tree_destroy(&tree)
	// Exercise the real filesystem outcome without changing its OS stamp.
	if provenance == HELD_METADATA_ABSENT {
		testing.expect(t, failure == .None && tree.phase == .Final && fixture.reader.calls == 7)
	} else {
		testing.expect(t, failure == .Metadata && tree.phase == .Invalid && fixture.reader.calls == 0)
	}
}
