#+test
package mediatool

import "core:mem"
import "core:testing"
import "core:time"
import registry "../containerregistry"

@(private)
IMAGE :: "sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
@(private)
RUNNER :: "/trusted/libexec/container"

@(private)
observation :: proc(ancestors: []Ancestor) -> Observation {
	id := File_Identity{device = 3, inode = 7, size = 100, mode = 0o100755, digest = {0 = 3}}
	return {
		canonical_path = RUNNER, ancestors = ancestors, before = id, after = id,
		version_stdout = "container CLI version 1.2.3 (build: local)\n",
		inspected_image = IMAGE, capability_image = IMAGE, capability_mount = GUEST_MOUNT,
		capability_runtime = "apple-container", observed_limits = {1024, 2, 64, 600},
		network = "none", rootfs = "read-only", input_access = "read-only",
		capabilities = {
			.Ffmpeg_Version = {stdout = "ffmpeg version 1\n"},
			.Ffprobe_Version = {stdout = "ffprobe version 1\n"},
			.Filters = {stdout = "... silencedetect t\n... scale t\n... fps t\n... format t\n... aresample t\n"},
			.Encoders = {stdout = "A..... libmp3lame t\nV..... mjpeg t\nV..... rawvideo t\n"},
			.Demuxers = {stdout = " D wav t\n D mp3 t\n D flac t\n D ogg t\n D mov,mp4 t\n D matroska,webm t\n D aac t\n"},
			.Protocols = {stdout = "Input:\nfile\npipe\nOutput:\npipe\n"},
		},
	}
}

@(test)
apple_observations_are_checked_independently :: proc(t: ^testing.T) {
	snapshot: registry.Snapshot
	registry.snapshot_init(&snapshot, context.allocator)
	defer registry.snapshot_destroy(&snapshot)
	target := registry.Target{runtime = .Apple_Container, image = IMAGE, runner_path = RUNNER}
	testing.expect_value(t, registry.register(&snapshot, "media", target, false), registry.Status.Ok)
	if _, generic := registry.resolve(&snapshot, "media", true, {}); generic != .Apple_Not_Admitted {
		testing.fail(t)
	}
	profile, named := select_profile(&snapshot, "media", {1024, 2, 64, 600})
	if !testing.expect(t, named) {return}
	ancestors := [3]Ancestor{{"/", 0, 0, 0o040755}, {"/trusted", 0, 0, 0o040755}, {"/trusted/libexec", 0, 0, 0o040755}}
	observed := observation(ancestors[:])
	policy := Apple_Policy{path = RUNNER, versions = {"1.2.3"}}
	approved, ok := admit(profile, policy, observed)
	testing.expect(t, ok && approved.install_root == "/trusted" && approved.version == "1.2.3")
	for mutation in 0 ..< 10 {
		changed := observed
		switch mutation {
		case 0: changed.after.inode += 1
		case 1: changed.inspected_image = "latest"
		case 2: changed.capability_mount = "/output"
		case 3: changed.network = "bridge"
		case 4: changed.version_stdout = "container CLI version 1.2.4 (build: local)\n"
		case 5: changed.observed_limits.pids -= 1
		case 6: changed.capabilities[.Protocols].stdout = "Input:\nfile\nOutput:\npipe\n"
		case 7: changed.capabilities[.Encoders].truncated = true
		case 8: changed.rootfs = "read-write"
		case 9: changed.capabilities[.Protocols].stdout = "Input:\nfile\npipe\nOutput:\nfile\n"
		}
		_, kept := admit(profile, policy, changed)
		testing.expectf(t, !kept, "allowed mutation %d", mutation)
	}
	_, permitted := admit(profile, {}, observed)
	testing.expect(t, !permitted)
}

@(test)
guest_argv_uses_only_confined_inputs_and_bounded_pipes :: proc(t: ^testing.T) {
	buffer: [256]u8
	c, ok := build_call(.Frame, {at = 1.25, width = 240}, &buffer)
	if !testing.expect(t, ok) {return}
	expected := [?]string{
		"-nostdin", "-hide_banner", "-nostats", "-protocol_whitelist", "file,pipe",
		"-format_whitelist", "wav,mp3,flac,ogg,mov,matroska,aac", "-ss", "1.250000", "-i", INPUT,
		"-vf", "scale=240:-2", "-frames:v", "1", "-f", "image2pipe", "-vcodec", "mjpeg", "pipe:1",
	}
	testing.expect(t, c.program == FFMPEG && c.count == len(expected) && c.stdout_cap == 10_000_000 && c.stderr_cap == 65536)
	for arg, i in expected {testing.expect_value(t, c.argv[i], arg)}
	c, ok = build_call(.Probe, {}, &buffer)
	testing.expect(t, ok && c.program == FFPROBE && c.stdout_cap == 65536)
	c, ok = build_call(.Cut, {at = 2, duration = 30}, &buffer)
	testing.expect(t, ok && c.stdout_cap == 245536 && c.stderr_cap == 65536)
	c, ok = build_call(.Silence, {noise_db = -35, silence_min = 0.4}, &buffer)
	testing.expect(t, ok && c.stdout_cap == 0 && c.stderr_cap == 4194304)
	_, ok = build_call(.Cut, {duration = 0}, &buffer)
	testing.expect(t, !ok)
}

@(private)
Guest_Fixture :: struct {calls, products: int, mp3: [144]u8}

@(private)
guest_capture :: proc(ctx: rawptr, admitted: ^Admission, call: ^Call, snapshot: []u8,
                       deadline: time.Tick, alive: proc(rawptr) -> bool, live_ctx: rawptr, a: mem.Allocator) -> Capture {
	f := (^Guest_Fixture)(ctx)
	f.calls += 1
	if call.argv[0] == "" || string(snapshot) != "test fixture" || admitted.profile.target.image != IMAGE {return {}}
	switch f.calls {
	case 1: return {stdout = transmute([]u8)string(`{"streams":[{"codec_type":"audio"}],"format":{"duration":"1.5"}}`), outcome = .Ok}
	case 2: return {stderr = transmute([]u8)string("[silencedetect @ 0] silence_start: 0.4\n[silencedetect @ 0] silence_end: 0.6 | silence_duration: 0.2\n"), outcome = .Ok}
	case 3: return {stdout = f.mp3[:], outcome = .Ok}
	}
	return {}
}

@(test)
segment_worker_uses_captured_probe_and_publishes_only_complete_mp3 :: proc(t: ^testing.T) {
	ancestors := [3]Ancestor{{"/", 0, 0, 0o040755}, {"/trusted", 0, 0, 0o040755}, {"/trusted/libexec", 0, 0, 0o040755}}
	profile := Profile{{runtime = .Apple_Container, image = IMAGE, runner_path = RUNNER}, {1024, 2, 64, 600}}
	admitted, ok := admit(profile, {path = RUNNER, versions = {"1.2.3"}}, observation(ancestors[:]))
	if !testing.expect(t, ok) {return}
	f: Guest_Fixture
	f.mp3[0], f.mp3[1], f.mp3[2] = 0xff, 0xf3, 0x64 // MPEG-2 Layer III, 48 kb/s, 24 kHz
	w := Worker{
		ctx = &f, run = guest_capture, admitted = admitted, work_ctx = &f,
		input = transmute([]u8)string("test fixture"),
		deadline = time.tick_add(time.tick_now(), 10 * time.Second), a = context.allocator,
		alive = proc(_: rawptr) -> bool {return true},
		emit = proc(ctx: rawptr, role: Product, start, end: u32, data: []u8) -> bool {
			f := (^Guest_Fixture)(ctx)
			if role != .Segment || start != 0 || end != 1500 || len(data) != len(f.mp3) {return false}
			f.products += 1
			return true
		},
	}
	testing.expect_value(t, audio_segments(&w, {30, -35, 0.4}), Outcome.Ok)
	testing.expect(t, f.calls == 3 && f.products == 1)
	f.calls, f.products, f.mp3[2] = 0, 0, 0xf4
	testing.expect_value(t, audio_segments(&w, {30, -35, 0.4}), Outcome.Failed)
	testing.expect(t, f.calls == 3 && f.products == 0)
}

@(test)
apple_version :: proc(t: ^testing.T) {
	for line in ([]string{
		"container CLI version 1.8.0 (build: release, commit: 762220b)\n",
		"container CLI version 1.8.0 (build: release, commit: 762220b)",
	}) {
		version, valid := version_line(line)
		testing.expect(t, valid && version == "1.8.0" && apple_local_release(line))
	}
	for line in ([]string{
		"container CLI version 1.8.0 (build: debug, commit: unspecified)\n",
		"container CLI version 1.8.0 (build: release, commit: 762220c)\n",
		"container CLI version 1.8.0 (build: local)\n",
	}) {
		version, valid := version_line(line)
		testing.expect(t, valid && version == "1.8.0" && !apple_local_release(line))
	}
	for line in ([]string{
		"container CLI version 1.08.0 (build: release, commit: 762220b)",
		"container CLI version 1.8.0.1 (build: release, commit: 762220b)",
		"container CLI version 1.8.0 (build: release, commit: 762220B)",
		"container CLI version 1.8.0 (build: release, commit: 762220)",
		"container CLI version 1.8.0 (build: release, commit: 762220b, extra: no)",
		"container CLI version 1.8.0 (build: local, commit: 762220b)",
		"container CLI version 1.8.0 (build: release,commit:762220b)",
		"container CLI version 1.8.0 (build: release, commit: 762220b",
		"container CLI version 1.8.0 (build: release, commit: 762220b)\r\n",
		"container CLI version 1.8.0 (build: release, commit: 762220b)\n\n",
		"container CLI version 1.8.0 (build: release, commit: 762220b)\x00",
	}) {
		_, valid := version_line(line)
		testing.expectf(t, !valid, "accepted malformed version %q", line)
	}
}

@(test)
native_call_rechecks_num_args_and_caps :: proc(t: ^testing.T) {
	buffer: [256]u8
	c, ok := build_call(.Gray, {interval = 2, samples = 3}, &buffer)
	if !testing.expect(t, ok && closed_call(&c)) {return}
	for mutation in 0 ..< 6 {
		changed := c
		switch mutation {
		case 0: changed.operands.samples += 1
		case 1: changed.stdout_cap += 1
		case 2: changed.argv[c.count] = "-y"
		case 3: changed.count -= 1
		case 4: changed.program = "/bin/sh"
		case 5: changed.operands.width = 240
		}
		testing.expectf(t, !closed_call(&changed), "accepted call mutation %d", mutation)
	}
}
