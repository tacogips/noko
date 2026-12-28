#+test
#+build darwin
package researchcli

import kn "../knowledge"
import kstore "../knowledge/store"
import kc "../knowledgecli"
import sink "../knowledgesink"
import "core:mem"
import "core:os"
import "core:sys/posix"
import "core:testing"

@(private = "file")
HANDOVER_REF :: "0190a1b2-c3d4-4e5f-8a9b-0c1d2e3f4a5b"

@(test)
handover_parser_requires_the_exact_pair :: proc(t: ^testing.T) {
	bare, why := parse({"close", HANDOVER_REF}, context.temp_allocator)
	testing.expect(t, why == "" && bare.op == .Close && bare.sink == nil)
	for args in ([][]string{
		{"close", HANDOVER_REF, "--sink", "east", "--generation", "1"},
		{"close", HANDOVER_REF, "--generation", "1", "--sink", "east"},
	}) {
		selected, reason := parse(args, context.temp_allocator)
		testing.expect(t, reason == "" && selected.sink == Maybe(sink.Selection)(sink.Selection{"east", 1}))
	}
	largest, reason := parse({"close", HANDOVER_REF, "--sink", "e_ast-1", "--generation", "18446744073709551615"}, context.temp_allocator)
	picked, present := largest.sink.?
	testing.expect(t, reason == "" && present && picked.generation == max(u64))
	for bad in ([]string{"0", "01", "+1", "-1", "18446744073709551616", "1 ", "一"}) {
		_, diag := parse({"close", HANDOVER_REF, "--sink", "east", "--generation", bad}, context.temp_allocator)
		testing.expect(t, diag != "")
	}
	for args in ([][]string{
		{"close", HANDOVER_REF, "--sink", "east"},
		{"close", HANDOVER_REF, "--generation", "1"},
		{"close", HANDOVER_REF, "--sink", "east", "--sink", "west"},
		{"close", HANDOVER_REF, "--generation", "1", "--generation", "2"},
		{"close", HANDOVER_REF, "--sink", "East", "--generation", "1"},
		{"close", HANDOVER_REF, "--sink", "../east", "--generation", "1"},
		{"close", HANDOVER_REF, "--sink", "east", "--generation", "1", "--topic", "ops"},
		{"close", "bad-ref", "--sink", "east", "--generation", "1"},
		{"show", HANDOVER_REF, "--sink", "east", "--generation", "1"},
		{"promote", HANDOVER_REF, "--title", "title", "--sink", "east", "--generation", "1"},
		{"ask", "question", "--sink", "east", "--generation", "1"},
	}) {
		_, diag := parse(args, context.temp_allocator)
		testing.expect(t, diag != "")
	}
}

@(test)
handover_refuses_truncated_and_extended_frames :: proc(t: ^testing.T) {
	plan := sink.Plan{
		subject = {research = {3, 4}, knowledge = {3, 5}, uid = 501, owner = 7,
			ref = HANDOVER_REF, topic = "topic:ops", selection = {"east", 9}},
		dest = {"library", "notebook"}, consent = {file = {3, 6}},
		revision = 2, note = 4, version = 9,
	}
	frame: sink.Frame
	if !testing.expect(t, sink.plan_frame(plan, &frame)) {return}
	input := sink.view(&frame)
	got, valid := sink.plan_parse(input)
	testing.expect(t, valid && got == plan)
	for end in 0 ..< len(input) {
		_, parsed := sink.plan_parse(input[:end])
		testing.expect(t, !parsed)
	}
	frame.n += 1
	_, extended := sink.plan_parse(sink.view(&frame))
	testing.expect(t, !extended)
	plan.note = u64(max(i64)) + 1
	testing.expect(t, !sink.plan_frame(plan, &frame))
	plan.note, plan.revision = 4, u64(max(i64))-1
	testing.expect(t, !sink.plan_frame(plan, &frame))
}

@(test)
handover_cuts_all_capture_allocations_and_releases_the_fence :: proc(t: ^testing.T) {
	made, err := os.make_directory_temp("", "handover-test-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer delete(made)
	defer os.remove_all(made)
	path, resolved := os.get_absolute_path(made, context.allocator)
	if !testing.expect(t, resolved == nil) {return}
	defer delete(path)
	dir := walk(path, false)
	if !testing.expect(t, dir >= 0) {return}
	defer posix.close(posix.FD(dir))
	if !testing.expect(t, posix.fchmod(posix.FD(dir), {.IRUSR, .IWUSR, .IXUSR}) == .OK) {return}
	null := posix.open("/dev/null", {.RDWR, .CLOEXEC}, {})
	if !testing.expect(t, null >= 0) {return}
	defer posix.close(null)
	code := kc.run({"source", "create", "east", "--store", path, "--library", "lib", "--notebook", "book",
		"--topic", "topic:ops", "--actor", "user", "--generation", "0", "--confirm",
		"create", "user", "east", "0", "lib", "book", "topic", "topic:ops"},
		{i32(null), i32(null), i32(null)}, context.allocator)
	if !testing.expect_value(t, code, 0) {return}
	stat: posix.stat_t
	if !testing.expect(t, posix.fstat(posix.FD(dir), &stat) == .OK) {return}
	subject := sink.Subject{
		research = {1, 1}, knowledge = {u64(u32(stat.st_dev)), u64(stat.st_ino)},
		uid = u64(posix.geteuid()), owner = 7, ref = HANDOVER_REF,
		topic = "topic:ops", selection = {"east", 1},
	}
	grant: sink.Frame
	if !testing.expect(t, sink.grant_frame(subject, {"lib", "book"}, &grant)) {return}
	fd := posix.openat(posix.FD(dir), "knowledge.handover-write", {.CREAT, .EXCL, .WRONLY, .CLOEXEC}, {.IRUSR, .IWUSR})
	if !testing.expect(t, fd >= 0) {return}
	written := write_fd(i32(fd), sink.view(&grant))
	closed := posix.close(fd) == .OK
	if !testing.expect(t, written && closed) {return}

	counter := Nth{backing = context.allocator}
	allocator := mem.Allocator{nth_proc, &counter}
	positive, capture := kc.handover_capture(dir, path, subject, allocator)
	if !testing.expect(t, capture == .None && kc.handover_destination(&positive) == (sink.Destination{"lib", "book"})) {return}
	for n in 1 ..= counter.n {
		failing := Nth{backing = context.allocator, fail_at = n}
		got, refused := kc.handover_capture(dir, path, subject, mem.Allocator{nth_proc, &failing})
		testing.expect(t, refused == .IO && got == kc.Handover_Capture{})
		testing.expect_value(t, kc.handover_lock(dir, true), kc.Handover_Error.None)
		testing.expect(t, kc.handover_unlock(dir))
	}

	storage, opened := kstore.open(dir)
	if !testing.expect(t, opened == .None) {return}
	defer kstore.close(storage)
	if !testing.expect_value(t, kc.handover_lock(storage.dir, true), kc.Handover_Error.None) {return}
	testing.expect_value(t, kc.handover_lock(dir, true), kc.Handover_Error.Busy)
	result := kstore.ingest(storage, 0, kn.System_Grant{trusted = true}, {
		id = 1, library = "lib", notebook = "book", category = .Chat_Log, topic = "topic:ops", markdown = "# 日本語",
	})
	testing.expect(t, result.reason == .None && result.changed, "the same description must not self-contend")
	testing.expect_value(t, kc.handover_lock(dir, true), kc.Handover_Error.None)
	testing.expect(t, kc.handover_unlock(dir))
}


@(test)
handover_recovery_decision_refuses_unknown_or_unauthorized_effects :: proc(t: ^testing.T) {
	for phase in sink.Phase {
		for image in sink.Image {
			testing.expect_value(t, sink.decide(phase, image, false), sink.Decision.Refuse)
			want := sink.Decision.Refuse
			switch {
			case phase == .Claimed && image == .Vacant_At_Version: want = .Arm
			case phase == .Sending && image == .Exact: want = .Record
			case phase == .Done && image == .Exact: want = .Disclose
			}
			testing.expect_value(t, sink.decide(phase, image, true), want)
		}
	}
}
