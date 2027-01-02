#+test
#+build darwin
package quota_local_consumer

import "core:fmt"
import "core:os"
import "core:sys/posix"
import "core:testing"
import lc "../../../localconfig"
import local ".."

@(private)
Fixture :: struct {
	root, profiles, executable, cwd, home, marker: string,
}

@(private)
bridge_source :: proc(blocked: bool) -> string {
	prefix := `#!/bin/sh
[ "$#:$1:$2:$3" = 3:quota-read:muse:allowance ] || exit 13
[ "$PATH" = /usr/bin:/bin ] && [ -f "$HOME/fixture-home" ] && [ -f fixture-cwd ] || exit 11
if IFS= read -r unwanted; then exit 12; fi
printf '%s\n' "$$" >> launches
`
	wait :: `IFS= read -r released < hold
`
	reply :: `printf '%s\n' '{"allowance":{"fiveHour":{"usedPercent":40},"weekly":{"usedPercent":75}}}'
`
	return fmt.tprintf("%s%s", prefix, wait if blocked else reply)
}

@(private)
need :: proc(t: ^testing.T, ok: bool, reason: string) {
	if !ok {testing.fail_now(t, reason)}
}

@(private)
cstring_into :: proc(buf: ^[1024]u8, s: string) -> cstring {
	assert(len(s) < len(buf))
	copy(buf[:], s)
	buf[len(s)] = 0
	return cstring(&buf[0])
}

@(private)
make_dir :: proc(t: ^testing.T, path: string) {
	buf: [1024]u8
	need(t, posix.mkdir(cstring_into(&buf, path), transmute(posix.mode_t)u16(0o700)) == .OK, "mkdir")
}

@(private)
put :: proc(t: ^testing.T, path, data: string, mode: u16 = 0o600) {
	buf: [1024]u8
	bits := transmute(posix.mode_t)mode
	fd := posix.open(cstring_into(&buf, path), {.CREAT, .EXCL, .WRONLY, .CLOEXEC}, bits)
	need(t, fd >= 0, "create file")
	sized := posix.fchmod(fd, bits) == .OK
	n := posix.write(fd, raw_data(data), uint(len(data)))
	closed := posix.close(fd) == .OK
	need(t, sized && n == len(data) && closed, "write fixture")
}

@(private)
make_fixture :: proc(t: ^testing.T, blocked := false) -> Fixture {
	// The coordinator runs the importing tests from a fresh private cwd.
	// realpath keeps Darwin's symlink aliases out of the grant.
	buf: [1024]u8
	parent := posix.realpath(".", &buf[0])
	need(t, parent != nil, "canonical scratch cwd")
	template := fmt.tprintf("%s/quota-local-XXXXXX", string(parent))
	_ = cstring_into(&buf, template)
	need(t, posix.mkdtemp(&buf[0]) != nil, "private fixture")
	root := fmt.tprintf("%s", string(cstring(&buf[0])))
	f := Fixture{
		root = root,
		profiles = fmt.tprintf("%s/profiles", root),
		executable = fmt.tprintf("%s/bridge", root),
		cwd = fmt.tprintf("%s/cwd", root),
		home = fmt.tprintf("%s/home", root),
		marker = fmt.tprintf("%s/cwd/launches", root),
	}
	make_dir(t, f.profiles)
	make_dir(t, f.cwd)
	make_dir(t, f.home)
	put(t, fmt.tprintf("%s/fixture-home", f.home), "")
	put(t, fmt.tprintf("%s/fixture-cwd", f.cwd), "")
	put(t, f.executable, bridge_source(blocked), 0o700)
	if blocked {
		name := cstring_into(&buf, fmt.tprintf("%s/hold", f.cwd))
		need(t, posix.mkfifo(name, transmute(posix.mode_t)u16(0o600)) == .OK, "bridge barrier")
	}
	loc, resolved := lc.resolve(f.profiles, "default")
	need(t, resolved == .None, "default locator")
	_, initialized := lc.init(&loc)
	need(t, initialized == .None, "default member")
	return f
}

@(private)
cleanup_fixture :: proc(t: ^testing.T, f: Fixture) {
	testing.expect(t, os.remove_all(f.root) == nil, "remove private fixture")
}

@(private)
fresh_expiry :: proc(t: ^testing.T) -> u64 {
	now, ok := local.monotonic_ms()
	need(t, ok && now <= max(u64) - 60_000, "monotonic clock")
	return now + 60_000
}

@(private)
record :: proc(f: Fixture, profile: string, generation, expiry: u64, vendor := "muse-acp", source := "allowance", account: u64 = 42) -> string {
	return fmt.tprintf("%s\t%d\t%s\t%s\t%d\t%d\t%s\t%s\t%s\n",
		profile, generation, vendor, source, account, expiry, f.executable, f.cwd, f.home)
}

@(private)
header :: proc(f: Fixture, mode, audience: string, revision: i64, count: int) -> string {
	return fmt.tprintf("noko-quota-1\t%s\t%s\t%s\t%d\t%d\n", mode, audience, f.profiles, revision, count)
}

@(private)
pipe_text :: proc(t: ^testing.T, text: string) -> i32 {
	fds: [2]posix.FD
	need(t, posix.pipe(&fds) == .OK, "inherited pipe")
	need(t, fds[0] >= 3 && fds[1] >= 3, "private fd numbers")
	n := posix.write(fds[1], raw_data(text), uint(len(text)))
	closed := posix.close(fds[1]) == .OK
	need(t, n == len(text) && closed, "write one frame and close")
	return i32(fds[0])
}

@(private)
file_exists :: proc(path: string) -> bool {
	buf: [1024]u8
	stat: posix.stat_t
	return posix.lstat(cstring_into(&buf, path), &stat) == .OK
}

@(private)
read_marker :: proc(t: ^testing.T, path: string, bytes: []u8) -> string {
	buf: [1024]u8
	fd := posix.open(cstring_into(&buf, path), {.NOFOLLOW, .CLOEXEC})
	need(t, fd >= 0, "launch marker")
	n := posix.read(fd, raw_data(bytes), uint(len(bytes)))
	closed := posix.close(fd) == .OK
	need(t, n > 0 && n < len(bytes) && closed, "bounded marker")
	return string(bytes[:n])
}
