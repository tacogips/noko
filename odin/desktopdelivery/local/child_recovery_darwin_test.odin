#+test
#+build darwin
package deliverylocal

import "core:compress/deflate"
import "core:fmt"
import "core:hash"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import dd ".."

@(private = "file")
Custody_Grant :: struct {
	root: dd.Root_ID,
	request: dd.Request,
	used: bool,
}

@(private = "file")
consume_custody_grant :: proc(data: rawptr, root: dd.Root_ID, request: dd.Request) -> dd.Error {
	grant := (^Custody_Grant)(data)
	if grant == nil || grant.used || grant.root != root || grant.request != request do return .Authority
	grant.used = true
	return .None
}

@(private = "file", thread_local)
recovery_probes: int

@(private = "file")
deny_finality :: proc(pid: posix.pid_t, sig: posix.Signal) -> posix.Errno {
	if sig == .NONE {
		recovery_probes += 1
		return .EINVAL
	}
	if posix.kill(pid, sig) == .OK do return .NONE
	return posix.errno()
}

@(private = "file")
CUSTODY_COMPILER :: `#!/bin/sh
if [ "$#" -eq 1 ] && [ "$1" = version ]; then
    printf 'odin version dev-2026-12\n'
    exit 0
fi
for arg
do
    case "$arg" in
        -out:*) exec /bin/cp "$ODIN_ROOT/image" "${arg#-out:}" ;;
    esac
done
exit 99
`

// Accepted by the record and image validators. Execution in the stage test
// uses a controlled shell child while these bytes exercise the real tree checks.
@(private = "file")
CUSTODY_MACHO :: [27]u32le{
	0xfeedfacf, 0x0100000c, 0, 2, 3, 72, 0, 0,
	0x32, 24, 1, 0x000e0000, 0x000e0000, 0,
	0x0e, 32, 12, 0x7273752f, 0x62696c2f, 0x6c79642f, 0x64, 0,
	0x1d, 16, 104, 4,
	1,
}

@(private = "file")
icon_word :: proc(out: []u8, n: u32) {
	out[0], out[1], out[2], out[3] = u8(n >> 24), u8((n >> 16) & 255), u8((n >> 8) & 255), u8(n & 255)
}

@(private = "file")
icon_chunk :: proc(out: []u8, kind: string, bytes: []u8) -> int {
	icon_word(out, u32(len(bytes)))
	copy(out[4:8], kind)
	copy(out[8:], bytes)
	icon_word(out[8+len(bytes):], hash.crc32(out[4:8+len(bytes)]))
	return 12 + len(bytes)
}

@(private = "file")
custody_icon :: proc(out: []u8) -> []u8 {
	at := 8
	sizes := ICON_SIZES
	for tag, i in ICON_TAGS {
		side := sizes[i]
		// One zero filter byte and one grayscale byte per pixel.
		rows, allocated := make([]u8, int(side * (side + 1)))
		if allocated != nil do return nil
		defer delete(rows)
		compressed: [dynamic]u8
		defer delete(compressed)
		if deflate.compress_zlib(&compressed, rows) != nil do return nil
		if len(out) - at < 65 + len(compressed) do return nil
		start := at
		copy(out[at:at+4], tag)
		at += 8
		copy(out[at:at+8], "\x89PNG\r\n\x1a\n")
		at += 8
		header: [13]u8
		icon_word(header[:], side)
		icon_word(header[4:], side)
		header[8] = 8
		at += icon_chunk(out[at:], "IHDR", header[:])
		at += icon_chunk(out[at:], "IDAT", compressed[:])
		at += icon_chunk(out[at:], "IEND", nil)
		icon_word(out[start+4:], u32(at - start))
	}
	copy(out[:4], "icns")
	icon_word(out[4:], u32(at))
	return out[:at]
}

@(private = "file", thread_local)
stage_shell_args: [4]cstring

@(private = "file", thread_local)
stage_version_invocation: bool

@(private = "file")
stage_fixture_invocation :: proc(program: ^cstring, argv: ^[^]cstring) {
	stage_version_invocation = strings.has_suffix(string(program^), "/Contents/MacOS/noko") && string(argv^[1]) == "--version"
	stage_shell_args = {"/bin/sh", "-c", "printf 'noko 1.2.3 (odin)\n'", nil}
	program^ = stage_shell_args[0]
	argv^ = raw_data(stage_shell_args[:])
}

@(private = "file")
expect_delivery_recovery :: proc(t: ^testing.T, outcome: dd.Outcome) -> bool {
	testing.expect_value(t, recovery_probes, 1)
	testing.expect_value(t, outcome.primary, dd.Error.None)
	testing.expect_value(t, outcome.cleanup, dd.Error.Recovery_Required)
	testing.expect(t, outcome.decision == .Recovery_Required)
	testing.expect(t, outcome.publication == .Recovery_Required)
	testing.expect(t, outcome.remaining == {.Candidate})
	return testing.expect(t, outcome.transaction != {})
}

@(private = "file")
check_delivery_recovery :: proc(t: ^testing.T, at_stage: bool) {
	root, made := os.make_directory_temp("", "delivery-custody-*", context.allocator)
	if !testing.expect_value(t, made, nil) do return
	defer delete(root)
	defer testing.expect_value(t, os.remove_all(root), nil)
	for relative in ([?]string{"workspace", "metadata", "source/vendor/emaki", "source/vendor/hako/.raven",
	                           "source/vendor/odin-http-client/.raven/tls", "source/vendor/soko",
	                           "toolchain/base", "toolchain/core", "toolchain/sdk", "toolchain/bin"}) {
		if !testing.expect_value(t, os.make_directory_all(fmt.tprintf("%s/%s", root, relative), os.perm(0o700)), nil) do return
	}
	if !testing.expect_value(t, os.write_entire_file(fmt.tprintf("%s/source/VERSION", root), "1.2.3\n"), nil) ||
	   !testing.expect_value(t, os.write_entire_file(fmt.tprintf("%s/source/vendor/hako/.raven/libhako_sqlite.a", root), "fixture"), nil) {return}
	compiler := fmt.tprintf("%s/toolchain/odin", root)
	image := CUSTODY_MACHO
	image_bytes := mem.slice_to_bytes(image[:])
	if !testing.expect(t, valid_image(image_bytes)) ||
	   !testing.expect_value(t, os.write_entire_file(fmt.tprintf("%s/toolchain/image", root), image_bytes), nil) ||
	   !testing.expect_value(t, os.write_entire_file(compiler, CUSTODY_COMPILER), nil) ||
	   !testing.expect_value(t, os.chmod(compiler, os.perm(0o755)), nil) {return}

	files: [4]^os.File
	defer {
		for file in files {
			if file != nil do testing.expect_value(t, os.close(file), nil)
		}
	}
	fds: [4]posix.FD
	ids: [4]dd.Root_ID
	for relative, i in ([?]string{"workspace", "source", "toolchain", "metadata"}) {
		file, opened := os.open(fmt.tprintf("%s/%s", root, relative))
		if !testing.expect_value(t, opened, nil) do return
		files[i] = file
		fds[i] = posix.FD(os.fd(file))
		stat: posix.stat_t
		if !testing.expect(t, posix.fstat(fds[i], &stat) == .OK) do return
		ids[i] = identity(stat)
	}
	workspace, opened := workspace_open(fds[0], ids[0])
	if !testing.expect_value(t, opened, dd.Error.None) do return
	defer testing.expect_value(t, workspace_close(&workspace), dd.Error.None)
	source, source_error := snapshot_digest(fds[1], ids[1])
	toolchain, toolchain_error := snapshot_digest(fds[2], ids[2])
	if !testing.expect_value(t, source_error, dd.Error.None) ||
	   !testing.expect_value(t, toolchain_error, dd.Error.None) {return}
	inputs := Build_Inputs{
		source_fd = fds[1], toolchain_fd = fds[2], source_id = ids[1], toolchain_id = ids[2],
		source_digest = source, toolchain_digest = toolchain, mode = .Check, minimum_build_number = 1,
	}
	copy(inputs.revision[:], "1111111111111111111111111111111111111111")
	copy(inputs.soko_revision[:], SOKO_BUILD_REVISION)
	if !testing.expect_value(t, workspace_build_inputs(&workspace, inputs), dd.Error.None) do return
	request := dd.Build_Request{version = "1.2.3", build_number = 1}
	grant := Custody_Grant{root = ids[0], request = {verb = .Build, build_request = request}}
	// lifetime: both authorized operations consume this grant synchronously.
	if !testing.expect_value(t, workspace_authorize(&workspace, {data = &grant, consume = consume_custody_grant}), dd.Error.None) do return
	defer workspace_clear_authority(&workspace)

	recovery_probes = 0
	if !at_stage do child_test_hooks = {signal = deny_finality}
	defer child_test_hooks = {}
	build_pin, built := build(&workspace, request)
	testing.expect(t, grant.used)
	wpath := fmt.tprintf("%s/workspace", root)
	if !at_stage {
		testing.expect_value(t, build_pin, dd.Build_Pin{})
		if !expect_delivery_recovery(t, built) do return
		pending, final, scratch: [64]u8
		path := fmt.tprintf("%s/%s", wpath, pin_name(".build-", built.transaction, &pending))
		testing.expect(t, os.is_directory(path))
		testing.expect(t, os.is_directory(fmt.tprintf("%s/%s", wpath, pin_name(".build-home-", built.transaction, &scratch))))
		testing.expect(t, !os.exists(fmt.tprintf("%s/%s", wpath, pin_name("build-", built.transaction, &final))))
		testing.expect(t, !os.exists(fmt.tprintf("%s/%s", path, BUILD_RECORD)))
		for leaf in ROLE_LEAF do testing.expect(t, !os.exists(fmt.tprintf("%s/%s", path, leaf)))
		return
	}

	if !testing.expect_value(t, built.primary, dd.Error.None) ||
	   !testing.expect_value(t, built.cleanup, dd.Error.None) ||
	   !testing.expect(t, built.publication == .Committed && build_pin != {}) {return}
	store, store_error := workspace_open(fds[3], ids[3])
	if !testing.expect_value(t, store_error, dd.Error.None) do return
	defer testing.expect_value(t, workspace_close(&store), dd.Error.None)
	if !testing.expect_value(t, workspace_bind_stage_metadata(&workspace, &store), dd.Error.None) do return
	defer workspace.metadata_store = nil
	grant = {root = ids[0], request = {verb = .Stage, build = build_pin}}
	icon_storage: [64 * 1024]u8
	icon := custody_icon(icon_storage[:])
	if !testing.expect(t, valid_icon(icon)) do return
	stage_version_invocation = false
	child_test_hooks = {signal = deny_finality, invocation = stage_fixture_invocation}
	bundle_pin, staged := stage(&workspace, build_pin, {icon = icon, icon_digest = hash_bytes(icon)})
	testing.expect(t, grant.used && stage_version_invocation)
	testing.expect_value(t, bundle_pin, dd.Bundle_Pin{})
	if !expect_delivery_recovery(t, staged) do return
	pending, final, scratch: [64]u8
	path := fmt.tprintf("%s/%s", wpath, pin_name(".stage-", staged.transaction, &pending))
	testing.expect(t, os.is_directory(fmt.tprintf("%s/%s", path, dd.BUNDLE_NAME)))
	testing.expect(t, os.is_directory(fmt.tprintf("%s/%s", wpath, pin_name(".probe-", staged.transaction, &scratch))))
	testing.expect(t, !os.exists(fmt.tprintf("%s/%s", wpath, pin_name("stage-", staged.transaction, &final))))
	testing.expect(t, !os.exists(fmt.tprintf("%s/%s", path, BUNDLE_RECORD)))
	testing.expect_value(t, exact_names(fds[3], nil), dd.Error.None)
}

when ODIN_ARCH == .arm64 {
	@(test)
	child_custody_refuses_build_publication_without_group_absence :: proc(t: ^testing.T) {
		check_delivery_recovery(t, false)
	}

	@(test)
	child_custody_refuses_stage_publication_without_group_absence :: proc(t: ^testing.T) {
		check_delivery_recovery(t, true)
	}
}

@(private = "file")
inspect_out_of_memory :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		(^int)(data)^ += 1
		return nil, .Out_Of_Memory
	}
	return nil, .Mode_Not_Implemented
}

@(private = "file")
check_inspection_version :: proc(t: ^testing.T, copied: bool) {
	root, made := os.make_directory_temp("", "delivery-inspect-*", context.allocator)
	if !testing.expect_value(t, made, nil) do return
	defer delete(root)
	defer testing.expect_value(t, os.remove_all(root), nil)
	if !testing.expect_value(t, os.chmod(root, os.perm(0o700)), nil) do return
	file, opened := os.open(root)
	if !testing.expect_value(t, opened, nil) do return
	defer testing.expect_value(t, os.close(file), nil)
	fd := posix.FD(os.fd(file))
	st: posix.stat_t
	if !testing.expect(t, posix.fstat(fd, &st) == .OK) do return
	workspace, bound := workspace_open(fd, identity(st))
	if !testing.expect_value(t, bound, dd.Error.None) do return
	defer testing.expect_value(t, workspace_close(&workspace), dd.Error.None)

	pin := dd.Bundle_Pin{generation = {0 = 1}}
	leaf: [64]u8
	stage_path := fmt.tprintf("%s/%s", root, pin_name("stage-", pin.generation, &leaf))
	app_path := fmt.tprintf("%s/%s", stage_path, dd.BUNDLE_NAME)
	copy_path := fmt.tprintf("%s/Copied.app", root)
	if !testing.expect_value(t, os.make_directory(stage_path, os.perm(0o700)), nil) ||
	   !testing.expect_value(t, os.make_directory(app_path, os.perm(0o700)), nil) ||
	   !testing.expect_value(t, os.chmod(app_path, os.perm(0o755)), nil) {return}
	if copied {
		if !testing.expect_value(t, os.make_directory(copy_path, os.perm(0o700)), nil) ||
		   !testing.expect_value(t, os.chmod(copy_path, os.perm(0o755)), nil) {return}
	}
	icon_storage: [64 * 1024]u8
	icon := custody_icon(icon_storage[:])
	if !testing.expect(t, valid_icon(icon)) do return
	image := CUSTODY_MACHO
	expected := dd.Bundle{version = "1.2.3-rc.7+inspection", build_number = 42, members = BUNDLE_LAYOUT, build_digest = {0 = 1}}
	plist_storage: [4096]u8
	plist := render_plist(expected.version, expected.build_number, plist_storage[:])
	for &member in expected.members {
		path := fmt.tprintf("%s/%s", app_path, member.name)
		duplicate := fmt.tprintf("%s/%s", copy_path, member.name)
		mode := os.perm(int(member.mode))
		if member.kind == .Directory {
			if !testing.expect_value(t, os.make_directory(path, os.perm(0o700)), nil) do return
			if copied && !testing.expect_value(t, os.make_directory(duplicate, os.perm(0o700)), nil) do return
		} else {
			bytes := mem.slice_to_bytes(image[:])
			if member.kind == .Icon do bytes = icon
			if member.kind == .Plist do bytes = transmute([]u8)plist
			member.length, member.digest = u64(len(bytes)), hash_bytes(bytes)
			if !testing.expect_value(t, os.write_entire_file(path, bytes), nil) do return
			if copied && !testing.expect_value(t, os.copy_file(duplicate, path), nil) do return
		}
		if !testing.expect_value(t, os.chmod(path, mode), nil) do return
		if copied && !testing.expect_value(t, os.chmod(duplicate, mode), nil) do return
	}
	expected.tree_digest = tree_digest(&expected)
	record_storage: [4096]u8
	record := write_bundle_record(record_storage[:], pin.generation, &expected)
	if !testing.expect(t, len(record) > 0) do return
	pin.digest = hash_bytes(record)
	record_path := fmt.tprintf("%s/%s", stage_path, BUNDLE_RECORD)
	if !testing.expect_value(t, os.write_entire_file(record_path, record), nil) ||
	   !testing.expect_value(t, os.chmod(record_path, os.perm(0o600)), nil) {return}
	copy_id: dd.Root_ID
	if copied {
		copy_stat, err := named_stat(fd, "Copied.app")
		if !testing.expect_value(t, err, dd.Error.None) do return
		copy_id = identity(copy_stat)
	}

	tracker: mem.Tracking_Allocator
	mem.tracking_allocator_init(&tracker, context.allocator)
	defer mem.tracking_allocator_destroy(&tracker)
	owned := mem.tracking_allocator(&tracker)
	oom_calls := 0
	// lifetime: the allocator callbacks finish before the counter and tracker expire.
	for allocator, i in ([?]mem.Allocator{mem.nil_allocator(), {inspect_out_of_memory, &oom_calls}, owned}) {
		bundle: dd.Bundle
		id: dd.Root_ID
		outcome: dd.Outcome
		if copied {
			bundle, id, outcome = inspect_at(fd, "Copied.app", record, pin, allocator)
		} else {
			bundle, outcome = inspect_staged(&workspace, pin, allocator)
		}
		if i < 2 {
			testing.expect_value(t, outcome, dd.Outcome{decision = .Malformed, primary = .Allocation, publication = .Unchanged})
			testing.expect_value(t, bundle, dd.Bundle{})
			testing.expect_value(t, id, dd.Root_ID{})
			continue
		}
		// Overwrite the caller-owned manifest before checking the copied app's result.
		for &byte in record do byte = 0
		testing.expect_value(t, outcome, dd.Outcome{decision = .Allow, publication = .Unchanged})
		testing.expect_value(t, bundle, expected)
		testing.expect_value(t, id, copy_id)
		testing.expect_value(t, len(tracker.allocation_map), 1)
		entry, owns_version := tracker.allocation_map[rawptr(raw_data(bundle.version))]
		if testing.expect(t, owns_version) {
			testing.expect_value(t, entry.size, len(expected.version))
			delete(bundle.version, allocator)
		}
	}
	testing.expect_value(t, oom_calls, 1)
	testing.expect_value(t, len(tracker.allocation_map), 0)
}

@(test)
inspect_staged_requires_an_owned_exact_version :: proc(t: ^testing.T) {
	check_inspection_version(t, false)
}

@(test)
inspect_at_requires_an_owned_exact_version_after_copy :: proc(t: ^testing.T) {
	check_inspection_version(t, true)
}
