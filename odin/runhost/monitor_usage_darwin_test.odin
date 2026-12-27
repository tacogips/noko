#+test
#+build darwin
package runhost

import st "../runstore"
import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sys/kqueue"
import "core:sys/posix"
import "core:testing"

@(private = "file")
usage_store :: proc(t: ^testing.T, root: string) -> bool {
	model, ok := fixture_model(t, root)
	if !ok {return false}
	agent_buf, home_buf: [posix.PATH_MAX + 1]u8
	agent, agent_c, agent_ok := fixture_path(agent_buf[:], root, "/agent")
	home, home_c, home_ok := fixture_path(home_buf[:], root, "/agent-home")
	if !testing.expect(t, agent_ok && home_ok && posix.mkdir(home_c, {.IRUSR, .IWUSR, .IXUSR}) == .OK) {return false}
	script, err := strings.concatenate({"#!/bin/sh\nmodel=", model, `
/bin/cat >/dev/null
previous=
for arg in "$@"; do
  if [ "$previous" = --permission-mode ]; then mode=$arg; fi
  previous=$arg
done
printf '{"type":"system","subtype":"init","session_id":"s","model":"%s","permissionMode":"%s"}\n' "$model" "$mode"
printf '%s\n' '{"type":"result","subtype":"success","session_id":"s","result":"done","total_cost_usd":0.5,"usage":{"input_tokens":1,"output_tokens":1},"stop_reason":"end_turn"}'
`})
	if !testing.expect(t, err == nil) {return false}
	defer delete(script)
	fd := posix.open(agent_c, {.CREAT, .EXCL, .WRONLY}, {.IRUSR, .IWUSR, .IXUSR})
	if !testing.expect(t, fd >= 0) {return false}
	if !testing.expect(t, fixture_write_and_close(fd, transmute([]u8)script)) {return false}
	req, kind := parse_request("run", {
		"--store", root, "--run-id", "92", "--max-steps", "4", "--deadline-ms", "60000",
		"--authorize-launch", "--claude", agent, "--workdir", root, "--home", home, "--model", model,
		"--stall-seconds", "5", "--max-replacements", "1", "wf.json",
	})
	if !testing.expect(t, kind == .Ok && req.progress.enabled) {return false}
	cap, out, ready := fixture_context_report(Cap2)
	if !testing.expect(t, ready) {return false}
	defer free(cap)
	defer free(out)
	platform := pd_platform(cap, pd_agent_snapshot)
	platform.now_ms, platform.wait_ms = native_now, native_wait
	if !testing.expect_value(t, execute(req, platform, context.allocator, out), 0) {return false}

	legacy, parsed := parse_request("run", {"--store", root, "--run-id", "5", "wf.json"})
	return testing.expect_value(t, parsed, Parse_Kind.Ok) &&
		testing.expect_value(t, execute(legacy, pd_platform(cap, bar_snapshot), context.allocator, out), 0)
}

@(private = "file")
Usage_Entry :: struct {
	name, contents: string,
	device, inode, mode, uid, gid, links: u64,
	size: i64,
	times: [4]i64,
}

@(private = "file")
usage_entry :: proc(path, name: string, a: mem.Allocator) -> (Usage_Entry, bool) {
	cpath, err := strings.clone_to_cstring(path, a)
	if err != nil {return {}, false}
	meta: posix.stat_t
	if posix.lstat(cpath, &meta) != .OK {return {}, false}
	entry := Usage_Entry{
		device = u64(meta.st_dev), inode = u64(meta.st_ino), mode = u64(transmute(u16)meta.st_mode),
		uid = u64(meta.st_uid), gid = u64(meta.st_gid), links = u64(meta.st_nlink), size = i64(meta.st_size),
		times = {i64(meta.st_mtim.tv_sec), i64(meta.st_mtim.tv_nsec), i64(meta.st_ctim.tv_sec), i64(meta.st_ctim.tv_nsec)},
	}
	entry.name, err = strings.clone(name, a)
	if err != nil {return {}, false}
	if posix.S_ISLNK(meta.st_mode) {
		target, read := os.read_link(path, a)
		if read != nil {return {}, false}
		entry.contents = target
	} else if posix.S_ISREG(meta.st_mode) {
		if entry.size < 0 || entry.size > 16 * 1024 * 1024 {return {}, false}
		data, alloc := make([]u8, int(entry.size), a)
		if alloc != nil {return {}, false}
		fd := posix.open(cpath, {.NOFOLLOW, .NONBLOCK, .CLOEXEC})
		if fd < 0 {return {}, false}
		n, ok := read_exact_fd(i32(fd), data)
		tail: [1]u8
		more, eof := read_exact_fd(i32(fd), tail[:])
		closed := posix.close(fd) == .OK
		if !ok || n != len(data) || !eof || more != 0 || !closed {return {}, false}
		entry.contents = string(data)
	} else if !posix.S_ISDIR(meta.st_mode) {
		return {}, false
	}
	return entry, true
}

// All returned values borrow the snapshot arena.
@(private = "file")
usage_snapshot :: proc(root: string, a: mem.Allocator) -> ([]Usage_Entry, bool) {
	entries: [dynamic]Usage_Entry
	entries.allocator = a
	entry, ok := usage_entry(root, ".", a)
	if !ok {return nil, false}
	if _, err := append(&entries, entry); err != nil {return nil, false}
	w := os.walker_create(root)
	defer os.walker_destroy(&w)
	for info in os.walker_walk(&w) {
		if !strings.has_prefix(info.fullpath, root) || len(info.fullpath) <= len(root)+1 {return nil, false}
		child, valid := usage_entry(info.fullpath, info.fullpath[len(root)+1:], a)
		if !valid {return nil, false}
		if _, err := append(&entries, child); err != nil {return nil, false}
	}
	if _, err := os.walker_error(&w); err != nil {return nil, false}
	slice.sort_by(entries[:], proc(x, y: Usage_Entry) -> bool {return x.name < y.name})
	return entries[:], true // safety: the arena releases complete backing blocks
}

@(private = "file")
usage_watch :: proc(t: ^testing.T, fd: posix.FD, queue: kqueue.KQ, expect_write: bool) {
	events: [1]kqueue.KEvent
	nowait: posix.timespec
	n, err := kqueue.kevent(queue, nil, events[:], &nowait)
	testing.expect_value(t, err, posix.Errno.NONE)
	if expect_write {
		testing.expect(t, n == 1 && events[0].ident == uintptr(fd) && events[0].filter == .VNode &&
			.Write in events[0].fflags.vnode && .Error not_in events[0].flags)
	} else {
		testing.expect(t, n == 0, "the read made no directory write")
	}
}

@(private)
monitor_usage_checks_existing_only :: proc(t: ^testing.T) {
	buf: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &buf, "/rh-usage-ro-XXXXXX")
	defer testing.expect(t, os.remove_all(root) == nil)
	if !usage_store(t, root) {return}
	fd, dev, ino, walk := walk_root(root)
	if !testing.expect_value(t, walk, st.Reason.None) {return}
	defer testing.expect_value(t, posix.close(posix.FD(fd)), posix.result.OK)
	defer testing.expect_value(t, cr_open_under(root), 1)

	want := Monitor_Usage{launched = 1, reported = 1, units_nano = 500_000_000, complete = true}
	for _ in 0 ..< 2 {
		totals, status := monitor_usage(root, 92, context.allocator)
		testing.expect(t, status == .Ok && totals == want)
	}
	count := st.Release_Count{fail_at = 4}
	totals, status := monitor_usage_released(root, 92, context.allocator, {count = &count})
	testing.expect(t, count.calls == 4 && status == .Unavailable && totals == (Monitor_Usage{}))
	for id in ([2]u64{5, 999}) {
		totals, status = monitor_usage(root, id, context.allocator)
		testing.expect(t, totals == (Monitor_Usage{}) && status == (.Unsupported if id == 5 else .Unavailable))
	}
	owner: st.Owner
	token, held := st.acquire_existing(&owner, fd, dev, ino)
	if !testing.expect_value(t, held.reason, st.Reason.None) {return}
	totals, status = monitor_usage(root, 92, context.allocator)
	testing.expect(t, status == .Unavailable && totals == (Monitor_Usage{}))
	if !testing.expect_value(t, st.close(&owner, token).reason, st.Reason.None) {return}

	journal := posix.openat(posix.FD(fd), "0000000000000005/journal", {.RDWR, .NOFOLLOW, .CLOEXEC})
	if !testing.expect(t, journal >= 0) {return}
	corrupt := [1]u8{0}
	wrote := posix.pwrite(journal, &corrupt[0], 1, 0)
	closed := posix.close(journal)
	if !testing.expect(t, wrote == 1 && closed == .OK) {return}
	totals, status = monitor_usage(root, 5, context.allocator)
	testing.expect(t, status == .Corrupt && totals == (Monitor_Usage{}))

	if !testing.expect_value(t, posix.unlinkat(posix.FD(fd), "owner.lock", {}), posix.result.OK) {return}
	queue, queue_err := kqueue.kqueue()
	if !testing.expect(t, queue >= 0 && queue_err == .NONE) {return}
	defer testing.expect_value(t, posix.close(queue), posix.result.OK)
	event := [1]kqueue.KEvent{{ident = uintptr(fd), filter = .VNode, flags = {.Add, .Clear}}}
	event[0].fflags.vnode = {.Write}
	nowait: posix.timespec
	n, armed := kqueue.kevent(queue, event[:], nil, &nowait)
	if !testing.expect(t, n == 0 && armed == .NONE) {return}

	// Positive control: a directory entry can change and disappear between reads.
	control := posix.openat(posix.FD(fd), "watch-control", {.CREAT, .EXCL, .WRONLY}, {.IRUSR, .IWUSR})
	if !testing.expect(t, control >= 0) {return}
	testing.expect_value(t, posix.close(control), posix.result.OK)
	testing.expect_value(t, posix.unlinkat(posix.FD(fd), "watch-control", {}), posix.result.OK)
	usage_watch(t, posix.FD(fd), queue, true)

	store: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&store) == nil) {return}
	defer virtual.arena_destroy(&store)
	a := virtual.arena_allocator(&store)
	before, valid := usage_snapshot(root, a)
	if !testing.expect(t, valid) {return}
	for probed in ([2]bool{false, true}) {
		if probed {
			count = {}
			totals, status = monitor_usage_released(root, 92, context.allocator, {count = &count})
		} else {
			totals, status = monitor_usage(root, 92, context.allocator)
		}
		testing.expect(t, status == .Unavailable && totals == (Monitor_Usage{}), "missing lock denies usage")
		usage_watch(t, posix.FD(fd), queue, false)
		after, captured := usage_snapshot(root, a)
		if !testing.expect(t, captured && len(after) == len(before), "unchanged tree inventory") {return}
		for entry, i in before {testing.expect_value(t, after[i], entry)}
	}
}
