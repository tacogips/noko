#+build darwin
package connector_apple

import "core:fmt"
import px "core:sys/posix"
import "core:time"

@(private)
Fixture_Launch_Fault :: enum {None, Peer_Close, Setup, Resume, Interrupted_Wait, Lost_Wait}

// Keep the imports type-checked in builds that omit the fixture branch.
@(private = "file")
fixture_launch_imports :: proc() {
	_ = fmt.bprintf
	_ = size_of(px.FD)
	_ = size_of(time.Tick)
}

when TEST_TRUST {
	// Opt in via a private fixture file. The observer stays in the host and
	// its descriptor is never inherited by the signed helper.
	@(private)
	fixture_launch_trace :: proc(home: px.FD) -> px.FD {
		fixture := open_private_dir(home, "fixture")
		if fixture < 0 {return -1}
		trace := px.openat(fixture, "child.calls", {.WRONLY, .APPEND, .CLOEXEC, .NOFOLLOW, .NONBLOCK})
		if !effect_close(&fixture) {effect_close(&trace)}
		return trace
	}

	@(private)
	fixture_launch_fault :: proc(home: px.FD) -> Fixture_Launch_Fault {
		fixture := open_private_dir(home, "fixture")
		if fixture < 0 {return .None}
		defer effect_close(&fixture)
		controls := [Fixture_Launch_Fault]cstring{
			.None = nil, .Peer_Close = "fault-peer-close", .Setup = "fault-setup", .Resume = "fault-resume",
			.Interrupted_Wait = "fault-interrupted-wait", .Lost_Wait = "fault-lost-wait",
		}
		for name, fault in controls {
			if name == nil {continue}
			info: px.stat_t
			if px.fstatat(fixture, name, &info, {.SYMLINK_NOFOLLOW}) == .OK {return fault}
		}
		return .None
	}

	@(private)
	helper_trace :: proc(child: ^Effect_Child, event: string, a: i64, b: i64 = 0, c: i64 = 0, d: i64 = 0) {
		if child.trace < 0 {return}
		buf: [160]u8
		line := fmt.bprintf(buf[:], "%s %d %d %d %d\n", event, a, b, c, d)
		bytes := transmute([]u8)line
		at := 0
		for at < len(bytes) {
			rest := bytes[at:]
			n := px.write(child.trace, raw_data(rest), uint(len(rest)))
			if n < 0 && px.errno() == .EINTR {continue}
			if n <= 0 {break}
			at += int(n)
		}
	}

	@(private)
	fixture_launch_barrier :: proc(home: px.FD, started: time.Tick, hold, ready, release: cstring) -> bool {
		fixture := open_private_dir(home, "fixture")
		if fixture < 0 {return true}
		info: px.stat_t
		if px.fstatat(fixture, hold, &info, {.SYMLINK_NOFOLLOW}) != .OK {return effect_close(&fixture)}
		marker := px.openat(fixture, ready, {.WRONLY, .CREAT, .EXCL, .CLOEXEC, .NOFOLLOW}, {.IRUSR, .IWUSR})
		released := false
		if marker >= 0 && effect_close(&marker) {
			for effect_alive(started) {
				if px.fstatat(fixture, release, &info, {.SYMLINK_NOFOLLOW}) == .OK {
					released = true
					break
				}
				time.sleep(time.Millisecond)
			}
		}
		closed := effect_close(&fixture)
		return released && closed
	}
}
