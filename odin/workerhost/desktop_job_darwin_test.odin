#+test
#+build darwin
package workerhost

import "core:sys/posix"
import "core:testing"

@(private = "file")
desktop_scratch :: proc(t: ^testing.T) -> i32 {
	tmp := c_getenv("TMPDIR")
	if !testing.expect(t, tmp != nil) {return -1}
	canonical: [1024]u8
	if !testing.expect(t, c_realpath(tmp, raw_data(canonical[:])) != nil) {return -1}
	parent := open_root(string(cstring(&canonical[0])))
	if !testing.expect(t, parent >= 0) {return -1}
	defer c_close(parent)
	name: [32]u8
	dir := make_dir_below(parent, "desktop-", name[:])
	testing.expect(t, dir >= 0)
	return dir
}

@(test)
desktop_slot_barriers_require_durable_predecessors :: proc(t: ^testing.T) {
	dir := desktop_scratch(t)
	if dir < 0 {return}
	defer c_close(dir)
	fd, made := desktop_slot_open(dir, 0, true)
	if !testing.expect(t, made && fd >= 0) {return}
	defer c_close(fd)
	name: [40]u8
	pin, bound := desktop_file_at(dir, desktop_slot_name(0, "lock", &name), fd)
	if !testing.expect(t, bound && desktop_lock(fd)) {return}
	idle, initialized := desktop_slot_write(dir, {}, {
		magic = DESKTOP_MAGIC, version = DESKTOP_VERSION, phase = .Idle, lifetime = pin,
	})
	if !testing.expect(t, initialized) {return}
	r := Desktop_Record{child = desktop_pid(), child_birth = desktop_birth(desktop_pid()), ticket = 1, generation = 1,
		binding = {mode = 2, lifetime = pin, store = {7, 8}, app = {5, 6}, operation = {0 = 1}, number = 4}}
	intent, written := desktop_slot_write(dir, idle, desktop_slot_record(r, .Intent))
	if !testing.expect(t, written) {return}
	_, early := desktop_slot_write(dir, intent, desktop_slot_record(r, .Confirmed))
	testing.expect(t, !early)
	prepared, recorded := desktop_slot_write(dir, intent, desktop_slot_record(r, .Prepared))
	if !testing.expect(t, recorded) {return}
	change := r
	change.binding.number += 1
	_, substituted := desktop_slot_write(dir, prepared, desktop_slot_record(change, .Confirmed))
	testing.expect(t, !substituted)
	confirmed, persisted := desktop_slot_write(dir, prepared, desktop_slot_record(r, .Confirmed))
	if !testing.expect(t, persisted) {return}
	reopened, current := desktop_slot_read(dir, 0, true)
	testing.expect(t, current == .Valid && reopened == confirmed)
	_, repeated := desktop_slot_write(dir, prepared, desktop_slot_record(r, .Confirmed))
	testing.expect(t, !repeated)
}

@(test)
desktop_channel_rejects_eof_and_keeps_exact_frame :: proc(t: ^testing.T) {
	fds, opened := desktop_socket_pair()
	if !testing.expect(t, opened) {return}
	from, to := Desktop_Channel{fd = fds[0]}, Desktop_Channel{fd = fds[1]}
	defer desktop_channel_close(&from)
	defer desktop_channel_close(&to)
	r := Desktop_Record{slot = 1, ticket = 22, generation = 999, nonce = {2 = 1}}
	frame := Desktop_Frame{r, .Reserved}
	testing.expect(t, desktop_queue(&from, frame))
	testing.expect(t, !desktop_queue(&from, {r, .Start_Ack}))
	if !testing.expect_value(t, desktop_flush(&from), Desktop_IO.Ready) {return}
	got, state := desktop_receive(&to)
	testing.expect(t, state == .Ready && got == frame)
	testing.expect(t, desktop_channel_close(&to))
	testing.expect(t, !desktop_quiet(&from))
	testing.expect(t, desktop_queue(&from, frame))
	testing.expect_value(t, desktop_flush(&from), Desktop_IO.Closed)
}

@(test)
desktop_lifetime_slot_refuses_substituted_inode :: proc(t: ^testing.T) {
	dir := desktop_scratch(t)
	if dir < 0 {return}
	defer c_close(dir)
	first, created := desktop_slot_open(dir, 0, true)
	if !testing.expect(t, created && first >= 0) {return}
	defer c_close(first)
	name: [40]u8
	leaf := desktop_slot_name(0, "lock", &name)
	original, pinned := desktop_file_at(dir, leaf, first)
	if !testing.expect(t, pinned && desktop_lock(first)) {return}
	other, _ := desktop_slot_open(dir, 0, false)
	if !testing.expect(t, other >= 0) {return}
	defer c_close(other)
	testing.expect(t, desktop_lock_held(other))
	if !testing.expect(t, posix.unlinkat(posix.FD(dir), leaf, {}) == .OK) {return}
	second, replaced := desktop_slot_open(dir, 0, true)
	if !testing.expect(t, replaced && second >= 0) {return}
	defer c_close(second)
	got, stable := desktop_file_at(dir, leaf, second)
	_, still_current := desktop_file_at(dir, leaf, first)
	testing.expect(t, stable && got != original && !still_current)
}

@(test)
desktop_operation_digest_preserves_argv_boundaries :: proc(t: ^testing.T) {
	first, a := desktop_arg_digest({"instance", "run", "x", "yz"})
	second, b := desktop_arg_digest({"instance", "run", "xy", "z"})
	third, c := desktop_arg_digest({"instance", "run", "x", "yz", ""})
	_, d := desktop_arg_digest({"instance", "run", "invalid\x00suffix"})
	testing.expect(t, a && b && c && !d && first != second && first != third)
}
