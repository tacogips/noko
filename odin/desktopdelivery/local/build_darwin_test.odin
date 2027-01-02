#+test
#+build darwin
package deliverylocal

import "core:fmt"
import "core:os"
import "core:sys/posix"
import "core:testing"
import dd ".."

@(test)
pinned_compiler_version_matches_exact_bytes :: proc(t: ^testing.T) {
	plain :: "odin version dev-2026-12-nightly"
	identified :: "odin version dev-2026-12-nightly:709b1cf"
	accepted := [?]string{
		"odin version dev-2026-12\n",
		"odin version dev-2026-12:\n",
		"odin version dev-2026-12:legacy\n",
		"odin version dev-2026-12 \n",
		"odin version dev-2026-12 legacy\n",
		"odin version dev-2026-12:\x00\xff\r\t\n",
		"odin version dev-2026-12 \x00\xff\r\t\n",
		plain + "\n",
		identified + "\n",
		"odin version dev-2026-12-nightly:abcdef0\n",
		"odin version dev-2026-12-nightly:abcdef01\n",
		"odin version dev-2026-12-nightly:0123456789abcdef0123456789abcdef01234567\n",
	}
	rejected := [?]string{
		"", "odin version dev-2026-12", "odin version dev-2026-12\r\n",
		"odin version dev-2026-12\tlegacy\n", "odin version dev-2026-12x\n",
		"odin version dev-2026-12\n\n", "odin version dev-2026-12:old\nextra\n",
		"odin version dev-2026-12 old\nextra\n",
		"odin version dev-2026-12-nightly:\n",
		"odin version dev-2026-12-nightly:abcdef\n",
		"odin version dev-2026-12-nightly:0123456789abcdef0123456789abcdef012345678\n",
		"odin version dev-2026-12-nightly:Abcdef0\n",
		"odin version dev-2026-12-nightly:abcdefg\n",
		"odin version dev-2026-12-nightly:abcdef\xff\n",
		"odin version dev-2026-12-nightly:abcdef:\n",
		"odin version dev-2026-12-nightly abcdef0\n",
		"odin version dev-2026-11-nightly:abcdef0\n",
		"odin version dev-2025-12-nightly:abcdef0\n",
		"odin version dev-2026-12-Nightly\n",
		"odin version dev-2026-12-nightly-extra\n",
		"odin version dev-2026-12-nigh\ntly\n",
		"odin version dev-2026-12-nightly:abc\ndef0\n",
		plain + " \n", plain + "\t\n", plain + "\x00\n", plain + "\r\n",
		plain, plain + "\n\n", plain + "\nextra\n", plain + "\nextra",
		identified + " \n", identified + "\t\n", identified + "\x00\n", identified + "\r\n",
		identified, identified + "\n\n", identified + "\nextra\n", identified + "\nextra",
	}
	for output in accepted do testing.expectf(t, has_pinned_version(output), "rejected %q", output)
	for output in rejected do testing.expectf(t, !has_pinned_version(output), "accepted %q", output)
}

@(test)
compiler_version_echo_requires_exact_absolute_executable_bytes :: proc(t: ^testing.T) {
	exe :: "/staged compiler \xff/odin"
	for tail in ([?]string{" version dev-2026-12:\x00\xff\r\t\n", " version dev-2026-12-nightly:709b1cf\n"}) {
		output := fmt.tprintf("%s%s", exe, tail)
		testing.expect(t, !has_pinned_version(output))
		testing.expect(t, has_invoked_compiler_version(output, exe))
		for invalid in ([?]string{"./odin", "/stage\x00/odin", "/stage\n/odin", "/stage/ODIN", "/stage/odin-extra"}) {
			testing.expectf(t, !has_invoked_compiler_version(fmt.tprintf("%s%s", invalid, tail), invalid),
			                "accepted executable %q", invalid)
		}
	}
}

@(private = "file")
Compiler_Test_Grant :: struct {
	root: dd.Root_ID,
	request: dd.Request,
	used: bool,
}

@(private = "file")
consume_compiler_test_grant :: proc(user: rawptr, root: dd.Root_ID, request: dd.Request) -> dd.Error {
	grant := (^Compiler_Test_Grant)(user)
	if grant == nil || grant.used || grant.root != root || grant.request != request do return .Authority
	grant.used = true
	return .None
}

@(private = "file")
check_compiler_probe :: proc(t: ^testing.T, response: string, role_allowed: bool,
                             root_pattern := "delivery-compiler-*", crossed_root := false,
                             retired_hako := false, retired_tls := false) {
	root, made := os.make_directory_temp("", root_pattern, context.allocator)
	if !testing.expect_value(t, made, nil) do return
	defer delete(root)
	defer testing.expect_value(t, os.remove_all(root), nil)
	private_mode := os.perm(0o700)
	hako_directory := "source/vendor/hako/.raven" if retired_hako else "source/vendor/hako/lib"
	tls_directory := "source/vendor/odin-http-client/.raven/tls" if retired_tls else "source/vendor/odin-http-client/odin/tls"
	for relative in ([?]string{"workspace", "source/vendor/emaki", hako_directory,
	                            tls_directory, "source/vendor/soko"}) {
		if !testing.expect_value(t, os.make_directory_all(fmt.tprintf("%s/%s", root, relative), private_mode), nil) do return
	}
	if !testing.expect_value(t, os.write_entire_file(fmt.tprintf("%s/source/VERSION", root), "1.2.3\n"), nil) do return
	archive := fmt.tprintf("%s/%s/libhako_sqlite.a", root, hako_directory)
	if !testing.expect_value(t, os.write_entire_file(archive, "fixture"), nil) do return
	if retired_tls {
		tls_file := fmt.tprintf("%s/%s/fixture.odin", root, tls_directory)
		if !testing.expect_value(t, os.write_entire_file(tls_file, "package tls\n"), nil) do return
	}
	script := fmt.tprintf(`#!/bin/sh
[ -n "$ODIN_ROOT" ] || exit 99
if [ "$#" -eq 1 ] && [ "$1" = version ]; then
    : > "$ODIN_ROOT/../version-probed" || exit 99
    %s
    exit 0
fi
: > "$ODIN_ROOT/../role-started" || exit 99
exit 19
`, response)
	toolchains := [?]string{"toolchain", "other toolchain"}
	count := len(toolchains) if crossed_root else 1
	for name in toolchains[:count] {
		for support in ([?]string{"base", "core", "sdk", "bin"}) {
			path := fmt.tprintf("%s/%s/%s", root, name, support)
			if !testing.expect_value(t, os.make_directory_all(path, private_mode), nil) do return
		}
		compiler := fmt.tprintf("%s/%s/odin", root, name)
		if !testing.expect_value(t, os.write_entire_file(compiler, script), nil) ||
		   !testing.expect_value(t, os.chmod(compiler, os.perm(0o755)), nil) {return}
	}

	files: [3]^os.File
	defer {
		for file in files {
			if file != nil do testing.expect_value(t, os.close(file), nil)
		}
	}
	ids: [3]dd.Root_ID
	for relative, i in ([?]string{"workspace", "source", "toolchain"}) {
		file, opened := os.open(fmt.tprintf("%s/%s", root, relative))
		if !testing.expect_value(t, opened, nil) do return
		files[i] = file
		s: posix.stat_t
		if !testing.expect(t, posix.fstat(posix.FD(os.fd(file)), &s) == .OK) do return
		ids[i] = identity(s)
	}
	workspace, opened := workspace_open(posix.FD(os.fd(files[0])), ids[0])
	if !testing.expect_value(t, opened, dd.Error.None) do return
	defer testing.expect_value(t, workspace_close(&workspace), dd.Error.None)
	inputs := Build_Inputs{
		source_fd = posix.FD(os.fd(files[1])), toolchain_fd = posix.FD(os.fd(files[2])),
		source_id = ids[1], toolchain_id = ids[2], mode = .Check, minimum_build_number = 1,
	}
	copy(inputs.revision[:], "1111111111111111111111111111111111111111")
	copy(inputs.soko_revision[:], SOKO_BUILD_REVISION)
	source_pin, source_error := snapshot_digest(inputs.source_fd, inputs.source_id)
	toolchain_pin, toolchain_error := snapshot_digest(inputs.toolchain_fd, inputs.toolchain_id)
	if !testing.expect_value(t, source_error, dd.Error.None) ||
	   !testing.expect_value(t, toolchain_error, dd.Error.None) {return}
	inputs.source_digest, inputs.toolchain_digest = source_pin, toolchain_pin
	if !testing.expect_value(t, workspace_build_inputs(&workspace, inputs), dd.Error.None) do return
	stale_inputs := inputs
	copy(stale_inputs.soko_revision[:], "2596ef557673c1391ce557dfe8f5ee01d1c991be")
	if !testing.expect_value(t, workspace_build_inputs(&workspace, stale_inputs), dd.Error.Authority) do return
	request := dd.Build_Request{version = "1.2.3", build_number = 1}
	grant := Compiler_Test_Grant{root = ids[0], request = {verb = .Build, build_request = request}}
	// lifetime: build consumes the borrowed grant synchronously before it goes out of scope.
	if !testing.expect_value(t, workspace_authorize(&workspace, {data = &grant, consume = consume_compiler_test_grant}), dd.Error.None) do return
	defer workspace_clear_authority(&workspace)

	pin, outcome := build(&workspace, request)
	testing.expect_value(t, pin, dd.Build_Pin{})
	testing.expect_value(t, outcome.cleanup, dd.Error.None)
	testing.expect(t, outcome.publication == .Unchanged)
	testing.expect_value(t, exact_names(posix.FD(os.fd(files[0])), nil), dd.Error.None)
	if retired_hako || retired_tls {
		// open_node reports IO when fstatat cannot find the prepared path.
		testing.expect_value(t, outcome.primary, dd.Error.IO)
		testing.expect(t, !grant.used)
		testing.expect(t, !os.exists(fmt.tprintf("%s/version-probed", root)))
		testing.expect(t, !os.exists(fmt.tprintf("%s/role-started", root)))
		return
	}
	testing.expect(t, grant.used)
	testing.expect_value(t, outcome.primary, dd.Error.IO if role_allowed else dd.Error.Unsupported)
	testing.expect(t, os.exists(fmt.tprintf("%s/version-probed", root)))
	testing.expect_value(t, os.exists(fmt.tprintf("%s/role-started", root)), role_allowed)
}

when ODIN_ARCH == .arm64 {
	@(test)
	build_refuses_retired_hako_archive_before_grant_and_compiler :: proc(t: ^testing.T) {
		check_compiler_probe(t, `printf 'odin version dev-2026-12-nightly\n'`, false, retired_hako = true)
	}

	@(test)
	build_refuses_retired_tls_before_grant_and_compiler :: proc(t: ^testing.T) {
		check_compiler_probe(t, `printf 'odin version dev-2026-12-nightly\n'`, false, retired_tls = true)
	}

	@(test)
	build_gates_roles_on_captured_compiler_version :: proc(t: ^testing.T) {
		check_compiler_probe(t, `printf 'odin version dev-2026-12-nightly\n'`, true)
		check_compiler_probe(t, `printf 'odin version dev-2026-12-nightly:709b1cf\n'`, true)
		check_compiler_probe(t, `printf 'odin version dev-2026-12-nightly:709b1cf\000\n'`, false)
		check_compiler_probe(t, `printf 'odin version dev-2026-12-nightly:709b1cf\n'; printf 'diagnostic\n' >&2`, false)
		check_compiler_probe(t, `printf 'odin version dev-2026-12-nightly:709b1cf\n'; exit 7`, false)
	}

	@(test)
	build_accepts_quoted_compiler_echo_from_a_spaced_path :: proc(t: ^testing.T) {
		check_compiler_probe(t, `printf '%s version dev-2026-12 legacy\n' "$0"`, true, "delivery compiler-*")
		check_compiler_probe(t, `printf '%s version dev-2026-12-nightly\n' "$0"`, true, "delivery compiler-*")
		check_compiler_probe(t, `printf '%s version dev-2026-12-nightly:709b1cf\n' "$0"`, true, "delivery compiler-*")
	}

	@(test)
	build_refuses_spoofed_or_malformed_compiler_echoes_before_roles :: proc(t: ^testing.T) {
		for response in ([?]string{
			`printf './odin version dev-2026-12-nightly:709b1cf\n'`,
			`printf '%s/./odin version dev-2026-12-nightly:709b1cf\n' "$ODIN_ROOT"`,
			`printf '%sx version dev-2026-12-nightly:709b1cf\n' "$0"`,
			`printf '%s version dev-2026-12-nightly:709b1cf\n' "${0%?}"`,
			`printf 'x%s version dev-2026-12-nightly:709b1cf\n' "$0"`,
			`printf '%s\tversion dev-2026-12-nightly:709b1cf\n' "$0"`,
			`printf '%s version dev-2026-12-nightly:709b1c\n' "$0"`,
			`printf '%s version dev-2026-12-nightly:709b1cf\nextra\n' "$0"`,
		}) {
			check_compiler_probe(t, response, false, "delivery compiler-*")
		}
		// The two staged roots contain the same compiler script.
		check_compiler_probe(t, `printf '%s/other toolchain/odin version dev-2026-12-nightly:709b1cf\n' "${ODIN_ROOT%/*}"`,
		                     false, "delivery compiler-*", crossed_root = true)
	}
}
