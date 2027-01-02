#+test
#+build darwin
#+vet explicit-allocators

package main

import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"

@(private = "file")
MAIN_TEST_DIGEST :: "d15df60585594f973604fa185b84fb39ec13776a300c7eb1119df4fc2818dc63"

@(private = "file")
inventory_main_test_args :: proc(digest := MAIN_TEST_DIGEST) -> [5]string {
	return {"inventory", "continuation", digest, "manifest.tsv", "traces"}
}

@(private = "file")
inventory_main_expect_closed :: proc(t: ^testing.T, fd: posix.FD) {
	status := posix.fcntl(fd, .GETFD)
	testing.expect(t, status < 0 && posix.errno() == .EBADF)
}

@(test)
approval_inventory_main_refuses_argv_and_caller_pin_without_custody :: proc(t: ^testing.T) {
	manifest := posix.open(".", {.DIRECTORY, .CLOEXEC})
	if !testing.expect(t, manifest > 2) do return
	defer testing.expect_value(t, posix.close(manifest), posix.result.OK)
	corpus := posix.open("..", {.DIRECTORY, .CLOEXEC})
	if !testing.expect(t, corpus > 2) do return
	defer testing.expect_value(t, posix.close(corpus), posix.result.OK)

	args := inventory_main_test_args("4b49206449b074e959f790b90d9d97e0cc178448350934383d457053b4b4f921")
	result := inventory(args[:], manifest, corpus, context.allocator)
	testing.expect_value(t, result, Result{first = manifest_issue(.Pin, "Caller_Pin", "sha256", 2)})
	testing.expect_value(t, inventory_exit(result), 2)

	args[3] = "../manifest.tsv"
	result = inventory(args[:], manifest, corpus, context.allocator)
	testing.expect_value(t, result, Result{first = manifest_issue(.Invalid, "Arguments", "manifest", 3)})
	for command in ([?]string{"candidate", "replay"}) {
		args[0] = command
		result = inventory(args[:1], manifest, corpus, context.allocator)
		testing.expect_value(t, result,
			Result{first = manifest_issue(.Unsupported, "Field_Fixture_Inventory", "command", 0)})
	}
	testing.expect(t, posix.fcntl(manifest, .GETFD) >= 0)
	testing.expect(t, posix.fcntl(corpus, .GETFD) >= 0)
}

@(test)
approval_inventory_main_consumes_int_and_vnode_aliases :: proc(t: ^testing.T) {
	args := inventory_main_test_args()
	for physical in ([?]bool{false, true}) {
		manifest := posix.open(".", {.DIRECTORY, .CLOEXEC})
		if !testing.expect(t, manifest > 2) do return
		corpus := manifest
		if physical {
			corpus = posix.open(".", {.DIRECTORY, .CLOEXEC})
			if !testing.expect(t, corpus > 2 && corpus != manifest) {
				testing.expect_value(t, posix.close(manifest), posix.result.OK)
				return
			}
		}
		result := inventory(args[:], manifest, corpus, context.allocator)
		testing.expect_value(t, result, Result{first = manifest_issue(.Identity, "Corpus_Parent", "identity")})
		inventory_main_expect_closed(t, manifest)
		inventory_main_expect_closed(t, corpus)
	}
}

@(test)
approval_inventory_main_closes_after_reader_refusal_and_keeps_close_errors :: proc(t: ^testing.T) {
	args := inventory_main_test_args()

	// Distinct open descriptions and a real reader failure before allocation.
	manifest := posix.open(".", {.DIRECTORY, .CLOEXEC})
	if !testing.expect(t, manifest > 2) do return
	corpus := posix.open("..", {.DIRECTORY, .CLOEXEC})
	if !testing.expect(t, corpus > 2) {
		testing.expect_value(t, posix.close(manifest), posix.result.OK)
		return
	}
	result := inventory(args[:], manifest, corpus, {})
	testing.expect_value(t, result, Result{first = manifest_issue(.Allocation, "Read_Manifest", "bytes")})
	inventory_main_expect_closed(t, manifest)
	inventory_main_expect_closed(t, corpus)

	// Impossible descriptor numbers avoid races with the test runner's opens.
	missing_manifest :: posix.FD(max(i32))
	missing_corpus :: posix.FD(max(i32) - 1)
	for missing_first in ([?]bool{true, false}) {
		live := posix.open(".", {.DIRECTORY, .CLOEXEC})
		if !testing.expect(t, live > 2) do return
		if missing_first {
			result = inventory(args[:], missing_manifest, live, context.allocator)
			testing.expect_value(t, result, Result{
				first = manifest_issue(.IO, "Manifest_Parent", "fd"),
				cleanup = manifest_issue(.IO, "Close_Manifest_Parent", "fd"),
			})
		} else {
			result = inventory(args[:], live, missing_corpus, context.allocator)
			testing.expect_value(t, result, Result{
				first = manifest_issue(.IO, "Corpus_Parent", "fd"),
				cleanup = manifest_issue(.IO, "Close_Corpus_Parent", "fd"),
			})
		}
		testing.expect_value(t, inventory_exit(result), 3)
		inventory_main_expect_closed(t, live)
	}

	result = inventory(args[:], missing_manifest, missing_corpus, context.allocator)
	testing.expect_value(t, result, Result{
		first = manifest_issue(.IO, "Manifest_Parent", "fd"),
		cleanup = manifest_issue(.IO, "Close_Corpus_Parent", "fd"),
	})
}

@(test)
approval_inventory_main_preserves_standard_streams :: proc(t: ^testing.T) {
	args := inventory_main_test_args()
	for fd in posix.FD(0) ..= 2 {
		before := posix.fcntl(fd, .GETFD)
		for reserved_first in ([?]bool{true, false}) {
			live := posix.open(".", {.DIRECTORY, .CLOEXEC})
			if !testing.expect(t, live > 2) {
				if live >= 0 do testing.expect_value(t, posix.close(live), posix.result.OK)
				return
			}
			result: Result
			if reserved_first {
				result = inventory(args[:], fd, live, context.allocator)
				testing.expect_value(t, result, Result{first = manifest_issue(.Identity, "Manifest_Parent", "fd")})
			} else {
				result = inventory(args[:], live, fd, context.allocator)
				testing.expect_value(t, result, Result{first = manifest_issue(.Identity, "Corpus_Parent", "fd")})
			}
			inventory_main_expect_closed(t, live)
			testing.expect_value(t, posix.fcntl(fd, .GETFD), before)
		}
	}
}

@(private = "file")
inventory_main_expect_report :: proc(
	t: ^testing.T, args: []string, manifest, corpus: posix.FD, $revision: string, evidence: string,
) {
	pipe: [2]posix.FD
	if !testing.expect_value(t, posix.pipe(&pipe), posix.result.OK) do return
	defer testing.expect_value(t, posix.close(pipe[0]), posix.result.OK)
	testing.expect_value(t, inventory_command(args, manifest, corpus, pipe[1], context.allocator, revision), 3)
	if !testing.expect_value(t, posix.close(pipe[1]), posix.result.OK) do return
	bytes: [4096]u8
	n := posix.read(pipe[0], raw_data(bytes[:]), uint(len(bytes)))
	if !testing.expect(t, n > 0 && n < len(bytes)) do return
	wire := string(bytes[:int(n)])
	testing.expect(t, strings.has_suffix(wire, "\n"))
	testing.expect(t, strings.contains(wire, `"accepted":false,"inventoryMatched":false,"exit":3`))
	testing.expect(t, strings.contains(wire, evidence))
}

@(test)
approval_inventory_main_refuses_unavailable_revision_before_custody :: proc(t: ^testing.T) {
	manifest := posix.open(".", {.DIRECTORY, .CLOEXEC})
	if !testing.expect(t, manifest > 2) do return
	defer testing.expect_value(t, posix.close(manifest), posix.result.OK)
	corpus := posix.open("..", {.DIRECTORY, .CLOEXEC})
	if !testing.expect(t, corpus > 2) do return
	defer testing.expect_value(t, posix.close(corpus), posix.result.OK)
	args := inventory_main_test_args()
	inventory_main_expect_report(t, args[:], manifest, corpus, "", `"revision":null,"pinStatus":"missing"`)
	inventory_main_expect_report(t, args[:], manifest, corpus,
		"0000000000000000000000000000000000000000", `"stage":"Consumer_Revision"`)
	inventory_main_expect_report(t, args[:], manifest, corpus,
		"0123456789ABCDEF0123456789ABCDEF01234567", `"stage":"Consumer_Revision"`)
	testing.expect(t, posix.fcntl(manifest, .GETFD) >= 0)
	testing.expect(t, posix.fcntl(corpus, .GETFD) >= 0)
}

@(test)
approval_inventory_main_reports_bound_pin_after_reader_failure :: proc(t: ^testing.T) {
	args := inventory_main_test_args()
	used := posix.open(".", {.DIRECTORY, .CLOEXEC})
	if !testing.expect(t, used > 2) do return
	inventory_main_expect_report(t, args[:], used, posix.FD(max(i32)), REPORT_TEST_REVISION,
		`"revision":"` + REPORT_TEST_REVISION + `","pinStatus":"bound"`)
	inventory_main_expect_closed(t, used)
}

@(test)
approval_inventory_main_refuses_full_report_pipe_and_restores_flags :: proc(t: ^testing.T) {
	pipe: [2]posix.FD
	if !testing.expect_value(t, posix.pipe(&pipe), posix.result.OK) do return
	defer testing.expect_value(t, posix.close(pipe[1]), posix.result.OK)
	defer testing.expect_value(t, posix.close(pipe[0]), posix.result.OK)
	flags := posix.fcntl(pipe[1], .GETFL)
	if !testing.expect(t, flags >= 0 &&
	   posix.fcntl(pipe[1], .SETFL, flags | posix.O_NONBLOCK) == 0) {
		return
	}
	byte: u8
	full := false
	for _ in 0 ..< 1024*1024 {
		n := posix.write(pipe[1], &byte, 1)
		if n < 0 && posix.errno() == .EAGAIN {
			full = true
			break
		}
		if !testing.expect_value(t, n, 1) do return
	}
	if !testing.expect(t, full) do return
	if !testing.expect_value(t, posix.fcntl(pipe[1], .SETFL, flags), 0) do return
	// Darwin can expose additional status bits after the pipe fills.
	before_command := posix.fcntl(pipe[1], .GETFL)
	access_mask :: posix.O_EXEC | posix.O_RDWR | posix.O_WRONLY
	if !testing.expect(t, before_command >= 0) ||
	   !testing.expect_value(t, before_command & access_mask, flags & access_mask) ||
	   !testing.expect_value(t, before_command & posix.O_NONBLOCK, 0) {
		return
	}
	// Invalid arguments would return 2 if the report had completed.
	testing.expect_value(t, inventory_command(nil, -1, -1, pipe[1], mem.nil_allocator(), REPORT_TEST_REVISION), 3)
	testing.expect_value(t, posix.fcntl(pipe[1], .GETFL), before_command)
}

@(private = "file")
Inventory_Main_Test_Release :: struct {
	backing: mem.Allocator,
	frees, freed_bytes: int,
}

@(private = "file")
inventory_main_test_release :: proc(
	data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
	old: rawptr, old_size: int, loc := #caller_location,
) -> ([]u8, mem.Allocator_Error) {
	state := (^Inventory_Main_Test_Release)(data)
	block, err := state.backing.procedure(state.backing.data, mode, size, alignment, old, old_size, loc)
	if mode == .Free && err == nil {
		state.frees += 1
		state.freed_bytes = old_size
		return nil, .Invalid_Pointer
	}
	return block, err
}

@(test)
approval_inventory_main_preserves_reader_release_error :: proc(t: ^testing.T) {
	tmp := posix.getenv("TMPDIR")
	if !testing.expect(t, tmp != nil, "Use the coordinator's private TMPDIR") do return
	base := string(tmp)
	suffix :: "/noko-approval-command.XXXXXXXX"
	path: [1024]u8
	if !testing.expect(t, len(base) > 0 && len(base) < len(path) - len(suffix)) do return
	copy(path[:], base)
	copy(path[len(base):], suffix)
	root_name := posix.mkdtemp(raw_data(path[:]))
	if !testing.expect(t, root_name != nil) do return
	defer testing.expect_value(t, posix.rmdir(root_name), posix.result.OK)

	root := posix.open(root_name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if !testing.expect(t, root > 2) do return
	defer testing.expect_value(t, posix.close(root), posix.result.OK)
	if !testing.expect_value(t, posix.mkdirat(root, "inputs", posix.S_IRWXU), posix.result.OK) do return
	defer testing.expect_value(t, posix.unlinkat(root, "inputs", {.REMOVEDIR}), posix.result.OK)

	leaf :: "manifest.tsv"
	file := posix.openat(root, leaf, {.WRONLY, .CREAT, .EXCL, .CLOEXEC}, posix.mode_t{.IRUSR, .IWUSR})
	if !testing.expect(t, file > 2) do return
	defer testing.expect_value(t, posix.unlinkat(root, leaf, {}), posix.result.OK)
	order: [APPROVAL_CONTINUATION_COUNT]Expected
	pin, issue := inventory_pin(.Continuation, order[:])
	size_ok := posix.ftruncate(file, posix.off_t(pin.limits.manifest_bytes)) == .OK
	closed := posix.close(file)
	if !testing.expect_value(t, issue, Issue{}) ||
	   !testing.expect(t, size_ok) || !testing.expect_value(t, closed, posix.result.OK) {
		return
	}

	manifest := posix.dup(root)
	if !testing.expect(t, manifest > 2) do return
	corpus := posix.openat(root, "inputs", {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if !testing.expect(t, corpus > 2) {
		testing.expect_value(t, posix.close(manifest), posix.result.OK)
		return
	}
	fault := Inventory_Main_Test_Release{backing = context.allocator}
	allocator := mem.Allocator{inventory_main_test_release, &fault}
	args := inventory_main_test_args()
	result := inventory(args[:], manifest, corpus, allocator)
	testing.expect_value(t, result, Result{
		first = manifest_issue(.Pin, "Manifest", "sha256"),
		cleanup = manifest_issue(.IO, "Manifest_Release", "bytes"),
	})
	testing.expect_value(t, inventory_exit(result), 3)
	testing.expect_value(t, fault.frees, 1)
	testing.expect_value(t, fault.freed_bytes, int(pin.limits.manifest_bytes))
	inventory_main_expect_closed(t, manifest)
	inventory_main_expect_closed(t, corpus)
}
