#+build darwin
package prompt_receipt_consumer

// Damaged and foreign selected images, unselected debris, changed grants,
// allocation failure and privacy of the new bytes.

import "base:runtime"
import host "../../odin/runhost"
import rs "../../odin/runstate"
import st "../../odin/runstore"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"

JOURNAL_BYTES_MAX :: 144 + 511 * 3136 + 80

read_file :: proc(path: cstring) -> (data: []u8, ok: bool) {
	fd := posix.open(path, {})
	if fd < 0 {return nil, false}
	defer posix.close(fd)
	size := posix.lseek(fd, 0, .END)
	if size < 0 || size > JOURNAL_BYTES_MAX {return nil, false}
	data = make([]u8, int(size))
	if size > 0 && posix.pread(fd, raw_data(data), uint(size), 0) != int(size) {
		delete(data)
		return nil, false
	}
	return data, true
}

// Rewrite the same inode so the private metadata stays valid.
write_file :: proc(path: cstring, data: []u8) -> bool {
	fd := posix.open(path, {.WRONLY})
	if fd < 0 {return false}
	defer posix.close(fd)
	if posix.ftruncate(fd, posix.off_t(len(data))) != .OK {return false}
	return len(data) == 0 || posix.pwrite(fd, raw_data(data), uint(len(data)), 0) == len(data)
}

Damage :: enum {Flip_Header, Flip_First_Frame, Flip_Last_Receipt, Flip_Seal, Truncate, Extend, Drop_Middle, Drop_Last}

damaged :: proc(data: []u8, kind: Damage) -> []u8 {
	out := make([dynamic]u8, 0, len(data) + 1)
	append(&out, ..data)
	frames := (len(data) - 144 - 64) / 3136
	last := 144 + (frames - 1) * 3136
	switch kind {
	case .Flip_Header: out[90] ~= 1
	case .Flip_First_Frame: out[144 + 40] ~= 1
	case .Flip_Last_Receipt: out[last + 14 + 1042 + 100] ~= 1
	case .Flip_Seal: out[len(out) - 40] ~= 1
	case .Truncate: pop(&out)
	case .Extend: append(&out, 0)
	case .Drop_Middle: remove_range(&out, 144 + 3136, 144 + 2 * 3136)
	case .Drop_Last: remove_range(&out, last, last + 3136)
	}
	return out[:]
}

@(test)
test_damaged_selected_history_is_refused_without_writes :: proc(t: ^testing.T) {
	r: Run
	defer close_run(&r)
	if !start_run(t, &r) || !parked_refusal(t, &r) {return}
	close_run(&r)
	buf: [1200]u8
	journal := path_of(buf[:], root_of(&r), RUN_DIR, "journal")
	good, ok := read_file(journal)
	if !testing.expect(t, ok) {return}
	defer delete(good)
	for kind in Damage {
		bad := damaged(good, kind)
		defer delete(bad)
		if !testing.expect(t, write_file(journal, bad)) {return}
		testing.expectf(t, open_reason(&r) != .None, "accepted %v", kind)
		now, read := read_file(journal)
		testing.expectf(t, read && string(now) == string(bad), "rewritten %v", kind)
		delete(now)
	}
	testing.expect(t, write_file(journal, good))
	testing.expect_value(t, open_reason(&r), st.Reason.None)
}

@(test)
test_binding_manifest_and_grant_are_all_required :: proc(t: ^testing.T) {
	r: Run
	defer close_run(&r)
	if !start_run(t, &r) || !parked_refusal(t, &r) {return}
	close_run(&r)
	for name in ([3]string{"binding", "prompt", "source"}) {
		buf: [1200]u8
		path := path_of(buf[:], root_of(&r), HOST_DIR, name)
		good, ok := read_file(path)
		if !testing.expect(t, ok) {return}
		defer delete(good)
		bad := make([]u8, len(good))
		defer delete(bad)
		copy(bad, good)
		bad[len(bad) / 2] ~= 1
		testing.expect(t, write_file(path, bad))
		testing.expectf(t, open_reason(&r) != .None, "accepted changed %s", name)
		testing.expect(t, write_file(path, good))
	}

	// A missing manifest and a monitored manifest beside the binding are refused.
	// The manifest is moved aside so its private metadata is kept.
	dir_buf: [1200]u8
	host_dir := posix.open(path_of(dir_buf[:], root_of(&r), HOST_DIR), {.DIRECTORY})
	if !testing.expect(t, host_dir >= 0) {return}
	defer posix.close(host_dir)
	if !testing.expect(t, posix.renameat(host_dir, "prompt", host_dir, "prompt-held") == .OK) {return}
	testing.expect(t, open_reason(&r) != .None, "accepted a missing manifest")
	if !testing.expect(t, posix.renameat(host_dir, "prompt-held", host_dir, "prompt") == .OK) {return}
	mixed_buf: [1200]u8
	mixed := path_of(mixed_buf[:], root_of(&r), HOST_DIR, "monitor")
	planted := posix.open(mixed, {.WRONLY, .CREAT, .EXCL}, transmute(posix.mode_t)u16(0o600))
	if !testing.expect(t, planted >= 0) {return}
	posix.close(planted)
	testing.expect_value(t, open_reason(&r), st.Reason.Corrupt)
	if !testing.expect(t, posix.unlink(mixed) == .OK) {return}
	testing.expect_value(t, open_reason(&r), st.Reason.None)

	changed := [3]st.Reason{}
	for i in 0 ..< 3 {
		grant := grant_of()
		switch i {
		case 0: grant.model = "n"
		case 1: grant.effort_medium = true
		case 2: grant.child_per_dispatch = true
		}
		h, reason := host.prompt_host_open(root_of(&r), RUN_ID, context.allocator, &grant)
		if reason == .None {host.prompt_host_close(h)}
		changed[i] = reason
	}
	for reason in changed {testing.expect_value(t, reason, st.Reason.Policy)}

	// Without a grant the history is readable but no launch can be recorded.
	h, reason := host.prompt_host_open(root_of(&r), RUN_ID, context.allocator)
	if !testing.expect_value(t, reason, st.Reason.None) {return}
	defer host.prompt_host_close(h)
	testing.expect_value(t, host.prompt_host_view(h).charged, u64(0))
}

@(test)
test_unselected_debris_is_ignored_and_named_images_are_required :: proc(t: ^testing.T) {
	r: Run
	defer close_run(&r)
	if !start_run(t, &r) || !parked_refusal(t, &r) {return}
	view := host.prompt_host_view(r.h)
	close_run(&r)
	buf: [1200]u8
	for name in ([2][2]string{{RUN_DIR, "pending"}, {HOST_DIR, "loose-receipt"}}) {
		path := path_of(buf[:], root_of(&r), name[0], name[1])
		fd := posix.open(path, {.WRONLY, .CREAT, .EXCL}, transmute(posix.mode_t)u16(0o600))
		if !testing.expect(t, fd >= 0) {return}
		posix.close(fd)
	}
	if !reopen(t, &r) {return}
	testing.expect(t, same_history(view, host.prompt_host_view(r.h)))
	close_run(&r)

	names := host_files(&r)
	defer drop_names(names)
	removed := 0
	for name in names {
		// Engine images are named i-HEX.
		if !strings.has_prefix(name, "i-") {continue}
		path := path_of(buf[:], root_of(&r), HOST_DIR, name)
		if !testing.expect(t, posix.unlink(path) == .OK) {return}
		removed += 1
	}
	testing.expect(t, removed > 0, "no engine image was written")
	testing.expect(t, open_reason(&r) != .None)
}

host_files :: proc(r: ^Run) -> [dynamic]string {
	names := make([dynamic]string)
	buf: [1200]u8
	dir := posix.opendir(path_of(buf[:], root_of(r), HOST_DIR))
	if dir == nil {return names}
	defer posix.closedir(dir)
	for {
		entry := posix.readdir(dir)
		if entry == nil {break}
		name := string(cstring(raw_data(entry.d_name[:])))
		if name == "." || name == ".." {continue}
		append(&names, strings.clone(name))
	}
	return names
}

drop_names :: proc(names: [dynamic]string) {
	for name in names {delete(name)}
	delete(names)
}

Failing :: struct {
	backing: mem.Allocator,
	left: int,
	failed: bool,
}

failing_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc: runtime.Source_Code_Location = #caller_location) -> ([]u8, mem.Allocator_Error) {
	f := cast(^Failing)data
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if f.left == 0 {
			f.failed = true
			return nil, .Out_Of_Memory
		}
		f.left -= 1
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old, old_size, loc)
}

// Every single allocation failure must fail closed. The test runner treats a
// leak or a bad free as fatal.
@(test)
test_reopen_survives_every_allocation_failure :: proc(t: ^testing.T) {
	r: Run
	defer close_run(&r)
	if !start_run(t, &r) || !parked_refusal(t, &r) {return}
	close_run(&r)
	grant := grant_of()
	succeeded := false
	for n in 0 ..< 512 {
		f := Failing{backing = context.allocator, left = n}
		h, reason := host.prompt_host_open(root_of(&r), RUN_ID, {failing_proc, &f}, &grant)
		if reason == .None {
			host.prompt_host_close(h)
			if !f.failed {
				succeeded = true
				break
			}
		}
	}
	testing.expect(t, succeeded, "open never completed")
}

// Creation under every single allocation failure returns no host or succeeds.
// Each attempt uses a fresh root because a failed one may leave inert files.
@(test)
test_creation_survives_every_allocation_failure :: proc(t: ^testing.T) {
	succeeded := false
	for n in 0 ..< 512 {
		r: Run
		if !make_root(t, &r) {return}
		f := Failing{backing = context.allocator, left = n}
		source := string(PLAN)
		h, reason := host.prompt_host_create(root_of(&r), transmute([]u8)source, RUN_ID, boot_id(), r.now, grant_of(), config(), {failing_proc, &f})
		testing.expectf(t, (h != nil) == (reason == .None), "partial host after failure %d", n)
		if h != nil {
			host.prompt_host_close(h)
			if !f.failed {
				succeeded = true
				break
			}
		}
	}
	testing.expect(t, succeeded, "creation never completed")
}

CANARY :: "canary-7f3a91"

// Keeps every log line and forwards only errors, so test failures still count
// and the seeded control never reaches the gate log.
Log_Sink :: struct {
	inner: runtime.Logger,
	text: strings.Builder,
}

tee_log :: proc(data: rawptr, level: runtime.Logger_Level, text: string, options: runtime.Logger_Options, location := #caller_location) {
	sink := cast(^Log_Sink)data
	strings.write_string(&sink.text, text)
	if level >= .Error && sink.inner.procedure != nil {
		sink.inner.procedure(sink.inner.data, level, text, options, location)
	}
}

// Each scanner is first shown to find a seeded leak, in the source copy for the
// files and in the captured logger for the logs.
@(test)
test_new_bytes_hold_no_prompt_path_or_grant_text :: proc(t: ^testing.T) {
	sink := Log_Sink{inner = context.logger, text = strings.builder_make()}
	defer strings.builder_destroy(&sink.text)
	context.logger = {procedure = tee_log, data = &sink, lowest_level = .Debug, options = sink.inner.options}
	context.logger.procedure(context.logger.data, .Debug, CANARY, {})
	testing.expect(t, strings.contains(strings.to_string(sink.text), CANARY), "log scanner control")
	strings.builder_reset(&sink.text)

	r: Run
	defer close_run(&r)
	if !make_root(t, &r) {return}
	grant := grant_of()
	grant.executable = "/" + CANARY + "/agent"
	grant.working_dir = "/" + CANARY + "/work"
	grant.home = "/" + CANARY + "/work/home"
	grant.model = CANARY
	source, allocated := strings.replace(PLAN, `"id":"repair"`, `"id":"` + CANARY + `"`, 1)
	defer if allocated {delete(source)}
	h, reason := host.prompt_host_create(root_of(&r), transmute([]u8)source, RUN_ID, boot_id(), r.now, grant, config(), context.allocator)
	if !testing.expect_value(t, reason, st.Reason.None) {return}
	r.h = h
	text: [64]u8
	input := strings.concatenate({CANARY, filled(text[:], 60, 'p')})
	defer delete(input)
	if !dispatched(t, &r, input) {return}
	if !committed(t, step(&r, {op = .Progress, key = r.parent})) {return}
	if !committed(t, step(&r, {op = .Prompt_Reject, key = r.parent}, refusal_facts())) {return}
	request := repair_request(&r, CANARY)
	request.grant = grant
	_, out := host.prompt_host_repair(r.h, request)
	if !committed(t, out) {return}
	close_run(&r)

	buf: [1200]u8
	seeded, ok := read_file(path_of(buf[:], root_of(&r), HOST_DIR, "source"))
	testing.expect(t, ok && strings.contains(string(seeded), CANARY), "scanner control")
	delete(seeded)
	journal, read := read_file(path_of(buf[:], root_of(&r), RUN_DIR, "journal"))
	testing.expect(t, read && len(journal) > 144 && !strings.contains(string(journal), CANARY))
	delete(journal)
	names := host_files(&r)
	defer drop_names(names)
	scanned := 0
	for name in names {
		if name == "source" {continue}
		data, found := read_file(path_of(buf[:], root_of(&r), HOST_DIR, name))
		testing.expectf(t, found && !strings.contains(string(data), CANARY), "leak in %s", name)
		delete(data)
		scanned += 1
	}
	testing.expect(t, scanned >= 3)
	testing.expect(t, !strings.contains(strings.to_string(sink.text), CANARY), "canary in logs")
}

Append_Target :: enum {Dispatch, Repair}

// Fail each allocation of one append in turn, on the host allocator and both
// context allocators. The append commits whole or leaves the history as it was.
@(test)
test_append_under_allocation_failure_commits_whole_or_nothing :: proc(t: ^testing.T) {
	for target in Append_Target {
		done := false
		for n in 0 ..< 64 {
			r: Run
			defer close_run(&r)
			f := Failing{backing = context.allocator, left = max(int)}
			if !start_run(t, &r, 4, 6, {failing_proc, &f}) {return}
			input: [FITTING_PARENT]u8
			key: rs.Key
			facts: st.Prompt_Observed
			request: host.Prompt_Repair
			switch target {
			case .Dispatch:
				seed := step(&r, {op = .Reserve})
				if !committed(t, seed) {return}
				first := seed.record.issued[0]
				if !committed(t, step(&r, {op = .Dispatch, key = first})) {return}
				if !committed(t, step(&r, {op = .Complete, key = first, outcome = .Success})) {return}
				agent := step(&r, {op = .Reserve})
				if !committed(t, agent) {return}
				key = agent.record.issued[0]
				measured: bool
				facts, measured = measure(t, .None, filled(input[:], FITTING_PARENT, 'p'))
				if !measured {return}
			case .Repair:
				if !parked_refusal(t, &r) {return}
				request = repair_request(&r)
			}
			before := host.prompt_host_view(r.h)
			out: host.Prompt_Result
			f.left = n
			f.failed = false
			{
				context.allocator = {failing_proc, &f}
				context.temp_allocator = {failing_proc, &f}
				switch target {
				case .Dispatch: out = step(&r, {op = .Dispatch, key = key}, facts)
				case .Repair: _, out = host.prompt_host_repair(r.h, request)
				}
			}
			f.left = max(int)
			if !f.failed {
				done = committed(t, out)
				break
			}
			if out.reason != .None || out.status != .Prepared || out.deny != .None {
				if !reopen(t, &r) {return}
				testing.expectf(t, same_history(before, host.prompt_host_view(r.h)), "%v partial append at %d", target, n)
			}
		}
		testing.expectf(t, done, "%v never completed", target)
	}
}

// A publication that cannot stage its pending file leaves the selected history
// and the handle counters alone. After a reopen the same repair commits once.
@(test)
test_failed_append_rolls_back_and_can_be_repeated :: proc(t: ^testing.T) {
	r: Run
	defer close_run(&r)
	if !start_run(t, &r) || !parked_refusal(t, &r) {return}
	before := host.prompt_host_view(r.h)
	buf: [1200]u8
	pending := path_of(buf[:], root_of(&r), RUN_DIR, "pending")
	if !testing.expect(t, posix.mkdir(pending, transmute(posix.mode_t)u16(0o700)) == .OK) {return}
	_, out := host.prompt_host_repair(r.h, repair_request(&r))
	testing.expect(t, out.reason != .None, "append passed a blocked pending name")
	testing.expect(t, same_history(before, host.prompt_host_view(r.h)))
	if !testing.expect(t, posix.rmdir(pending) == .OK) {return}
	if !reopen(t, &r) {return}
	testing.expect(t, same_history(before, host.prompt_host_view(r.h)))
	_, again := host.prompt_host_repair(r.h, repair_request(&r))
	if !committed(t, again) {return}
	after := host.prompt_host_view(r.h)
	testing.expect_value(t, after.revision, before.revision + 1)
	testing.expect_value(t, after.charged, u64(1))
}
