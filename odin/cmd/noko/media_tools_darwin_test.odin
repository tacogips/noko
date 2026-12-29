#+build darwin
#+test
package main

import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import custody "../../mediacustody"
import tool "../../mediatool"
import rh "../../runhost"

@(private)
TOOL_IMAGE :: "sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
@(private)
TOOL_RUNNER :: "/trusted/libexec/container"

@(private)
Tool_Test_Port :: struct {
	ancestors: [3]tool.Ancestor,
	stale: bool,
	valid: bool,
	calls: int,
	gray: [tool.FRAME_BYTES]u8,
	jpeg: [155]u8,
	mp3: [144]u8,
}

@(private)
tool_test_observe :: proc(ctx: rawptr, profile: tool.Profile, policy: tool.Apple_Policy, a: mem.Allocator) -> (tool.Observation, bool) {
	f := (^Tool_Test_Port)(ctx)
	identity := tool.File_Identity{device = 3, inode = 7, size = 100, mode = 0o100755, digest = {0 = 3}}
	return {
		canonical_path = TOOL_RUNNER, ancestors = f.ancestors[:], before = identity, after = identity,
		version_stdout = "container CLI version 1.2.3 (build: fixture)\n",
		inspected_image = "stale" if f.stale else TOOL_IMAGE, capability_image = TOOL_IMAGE,
		capability_mount = "/input/media/input", capability_runtime = "apple-container",
		observed_limits = {1024, 2, 64, 600}, network = "none", rootfs = "read-only", input_access = "read-only",
		capabilities = {
			.Ffmpeg_Version = {stdout = "ffmpeg version 1\n"},
			.Ffprobe_Version = {stdout = "ffprobe version 1\n"},
			.Filters = {stdout = "... silencedetect t\n... scale t\n... fps t\n... format t\n... aresample t\n"},
			.Encoders = {stdout = "A..... libmp3lame t\nV..... mjpeg t\nV..... rawvideo t\n"},
			.Demuxers = {stdout = " D wav t\n D mp3 t\n D flac t\n D ogg t\n D mov t\n D matroska t\n D aac t\n"},
			.Protocols = {stdout = "Input:\nfile\npipe\nOutput:\npipe\n"},
		},
	}, true
}

@(private)
tool_test_run :: proc(ctx: rawptr, grant: ^tool.Admission, call: ^tool.Call, input: []u8,
                      deadline: time.Tick, allowed: proc(rawptr) -> bool, live_ctx: rawptr, a: mem.Allocator) -> tool.Capture {
	f := (^Tool_Test_Port)(ctx)
	f.calls += 1
	synthetic :: #load("../../../tests/media_speech/synthetic-av.mkv")
	f.valid = f.valid && custody.digest(input) == custody.digest(synthetic) &&
	          grant.profile.target.image == TOOL_IMAGE && allowed(live_ctx)
	want_mount := false
	for arg in call.argv[:call.count] {
		want_mount |= arg == "file:/input/media/input"
	}
	f.valid = f.valid && want_mount
	switch f.calls {
	case 1, 4:
		f.valid = f.valid && call.program == tool.FFPROBE && call.stdout_cap == 65536
		text := `{"streams":[{"codec_type":"video"},{"codec_type":"audio"}],"format":{"duration":"1.5"}}`
		return {stdout = transmute([]u8)text, outcome = .Ok}
	case 2:
		f.valid = f.valid && call.stdout_cap == 2 * tool.FRAME_BYTES
		return {stdout = f.gray[:], outcome = .Ok}
	case 3:
		f.valid = f.valid && call.stdout_cap == 10_000_000
		return {stdout = f.jpeg[:119], outcome = .Ok}
	case 5:
		f.valid = f.valid && call.stdout_cap == 0 && call.stderr_cap == 4 * 1024 * 1024
		return {outcome = .Ok}
	case 6:
		f.valid = f.valid && call.stdout_cap == 74536
		return {stdout = f.mp3[:], outcome = .Ok}
	}
	return {}
}

@(private)
media_cli_tools_require_positive_observations_fixture :: proc(t: ^testing.T) {
	if os.get_env("NOKO_MEDIA_TEST_PHASE", context.temp_allocator) != "" {return}
	home, fixture := os.lookup_env_alloc("NOKO_MEDIA_TOOL_TEST_HOME", context.allocator)
	defer delete(home)
	if !testing.expect(t, fixture && home != "" && os.get_env("HOME", context.temp_allocator) == home) {return}
	root, rerr := strings.concatenate({home, "/runs"})
	if !testing.expect(t, rerr == nil) {return}
	defer delete(root)
	source, serr := strings.concatenate({home, "/tool-plan.json"})
	if !testing.expect(t, serr == nil) {return}
	defer delete(source)
	f := Tool_Test_Port{
		ancestors = {{"/", 0, 0, 0o040755}, {"/trusted", 0, 0, 0o040755}, {"/trusted/libexec", 0, 0, 0o040755}},
		valid = true, stale = true,
	}
	f.mp3[0], f.mp3[1], f.mp3[2] = 0xff, 0xf3, 0x64
	// The fake process returns a baseline marker stream with a 2x2 frame.
	f.jpeg[0], f.jpeg[1], f.jpeg[2], f.jpeg[3], f.jpeg[4], f.jpeg[5] = 0xff, 0xd8, 0xff, 0xdb, 0, 67
	copy(f.jpeg[71:], []u8{0xff, 0xc4, 0, 20})
	copy(f.jpeg[93:], []u8{0xff, 0xc0, 0, 11, 8, 0, 2, 0, 2, 1, 1, 0x11, 0})
	copy(f.jpeg[106:], []u8{0xff, 0xda, 0, 8, 1, 1, 0, 0, 63, 0, 0, 0xff, 0xd9})
	// No trailing bytes are returned by the capture.
	cli := Media_CLI{tools = {ctx = &f, observe = tool_test_observe, run = tool_test_run}}
	platform := rh.review_native_platform()
	platform.media = media_cli_adapter(&cli)
	args := [7]string{"--store", root, "--run-id", "2", rh.MEDIA_OPTION, "tools", source}
	req, parsed := rh.parse_request("run", args[:])
	if !testing.expect_value(t, parsed, rh.Parse_Kind.Ok) {return}
	out: rh.Report
	bad := rh.media_execute(req, platform, context.allocator, &out)
	testing.expect(t, bad != 0 && f.calls == 0)
	f.stale = false
	code := rh.media_execute(req, platform, context.allocator, &out)
	testing.expectf(t, code == 0 && out.view.terminal.cause == .Succeeded,
		"tool run exit=%d code=%s terminal=%v calls=%d", code, rh.report_code(&out), out.view.terminal.cause, f.calls)
	testing.expect(t, f.valid && f.calls == 6)
}

// The dedicated media harness provisions these process fixtures.
when #config(NOKO_MEDIA_PROCESS_FIXTURES, false) {
	@(test)
	media_cli_tools_require_positive_observations :: proc(t: ^testing.T) {
		media_cli_tools_require_positive_observations_fixture(t)
	}
}
