#+test
package quotaquery_consumer

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:time"
import q "../../agentquota"
import query ".."

Clock :: struct {
	origin: time.Tick,
	mono, utc: u64,
}

sample :: proc(ctx: rawptr) -> (u64, u64, bool) {
	c := (^Clock)(ctx)
	now := sync.atomic_load(&c.mono)
	if c.origin != {} {
		ticks := time.tick_since(c.origin) / time.Millisecond
		if ticks < 0 || u64(ticks) > max(u64) - now { return 0, 0, false }
		now += u64(ticks)
	}
	return now, sync.atomic_load(&c.utc), true
}

live :: proc(_: rawptr, _: query.Poll) -> q.Code { return .Ok }

fixture_root :: proc(t: ^testing.T) -> string {
	binary, err := os.get_executable_path(context.temp_allocator)
	assert(err == nil)
	slash := strings.last_index_byte(binary, '/')
	assert(slash > 0)
	root, root_err := os.make_directory_temp(binary[:slash], "quotaquery.", context.temp_allocator)
	testing.expect_value(t, root_err, nil)
	assert(root_err == nil)
	return root
}

fixture :: proc(t: ^testing.T, root, file, route, source, body: string) -> string {
	path := fmt.tprintf("%s/%s", root, file)
	script := fmt.tprintf(`#!/bin/sh
[ "$#" -eq 3 ] && [ "$1" = quota-read ] && [ "$2" = %s ] && [ "$3" = %s ] || exit 90
[ "$HOME" = "$PWD" ] && [ "$PATH" = /usr/bin:/bin ] || exit 91
if IFS= read -r unexpected; then exit 92; fi
printf '%%s\n' "$$" > "%s.pid"
printf 'x' >> "%s.launched"
%s
`, route, source, file, file, body)
	err := os.write_entire_file(path, script, {.Read_User, .Write_User, .Execute_User})
	testing.expect_value(t, err, nil)
	assert(err == nil)
	return path
}

binding :: proc(profile: string, route: q.Route, source: q.Source, root, exe: string, account, epoch: u64) -> query.Binding {
	s, code := query.selector(profile, route, source)
	assert(code == .Ok)
	return {selector = s, account = account, epoch = epoch,
		expiry_ms = 40_000, executable = exe, cwd = root, home = root}
}

select :: proc(t: ^testing.T, o: ^query.Owner, b: ^query.Binding) -> query.Poll {
	poll, code := query.select_poll(o, b.selector, b, 3000)
	testing.expect_value(t, code, q.Code.Ok)
	assert(code == .Ok)
	return poll
}

fence :: proc(p: query.Poll) -> query.Fence {
	return {authority_epoch = p.binding_epoch, catalog_match = true, live_attempt = true, deadline_ms = p.deadline_ms}
}

marker :: proc(root, name: string) -> string {
	return fmt.tprintf("%s/%s.launched", root, name)
}

// Signal zero only tests existence. The PID comes from this test's own bridge.
expect_reaped :: proc(t: ^testing.T, root, name: string) {
	file := fmt.tprintf("%s/%s.pid", root, name)
	data, err := os.read_entire_file(file, context.temp_allocator)
	if !testing.expect(t, err == nil) { return }
	id, ok := strconv.parse_int(strings.trim_space(string(data)), 10)
	if !testing.expect(t, ok && id > 1 && id <= int(max(i32))) { return }
	pid := posix.pid_t(id)
	leader := posix.kill(pid, posix.Signal(0))
	leader_error := posix.errno()
	testing.expect(t, leader == .FAIL && leader_error == .ESRCH)
	group := posix.killpg(pid, posix.Signal(0))
	group_error := posix.errno()
	testing.expect(t, group == .FAIL && group_error == .ESRCH)
}
