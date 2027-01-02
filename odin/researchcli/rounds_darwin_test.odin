#+test
#+build darwin
package researchcli

import delegatehost "../delegate/host"
import "core:strings"
import "core:testing"
import "core:mem"
import "core:os"
import "core:sys/posix"
import kn "../knowledge"
import kstore "../knowledge/store"
import rs "../research"
import store "../research/store"
import tp "../topics"
import tpstore "../topics/store"
import wb "../workboard"

@(test)
a_drone_request_is_not_an_answer :: proc(t: ^testing.T) {
	asked := `{"answer_markdown":"","cited_doc_keys":["item:00000000000000000001"],"needs_research_drone":true,"research_plan":"Read the log"}`
	out, plan, problem := decode_answer(asked, nil)
	testing.expect_value(t, problem, "")
	testing.expect_value(t, plan, "Read the log")
	testing.expect_value(t, out.markdown, "")
	testing.expect_value(t, len(out.cited), 0)
	delete(plan)
	answer_release(&out)

	blank := `{"answer_markdown":"text","cited_doc_keys":[],"needs_research_drone":true,"research_plan":"  "}`
	refused, none, why := decode_answer(blank, nil)
	testing.expect_value(t, why, "research agent returned an invalid answer")
	testing.expect_value(t, none, "")
	testing.expect_value(t, refused.markdown, "")

	answered := `{"answer_markdown":"done","cited_doc_keys":[],"needs_research_drone":false,"research_plan":"ignored"}`
	final, unused, failed := decode_answer(answered, nil)
	testing.expect_value(t, failed, "")
	testing.expect_value(t, unused, "")
	testing.expect_value(t, final.markdown, "done")
	answer_release(&final)
}

@(test)
drone_output_is_redacted_before_it_is_cut :: proc(t: ^testing.T) {
	// The secret starts at byte 32761: a cut before redaction would keep "sk-".
	filler := strings.repeat("x", 32760)
	defer delete(filler)
	long := strings.concatenate({filler, " sk-abcdefgh12345678"})
	defer delete(long)
	kept, ok := drone_output(long)
	testing.expect(t, ok)
	defer delete(kept)
	testing.expect(t, len(kept) <= 32768)
	testing.expect(t, !strings.contains(kept, "sk-"))
	testing.expect(t, strings.has_prefix(kept, filler))

	// A three byte character over the edge is dropped whole.
	near := strings.repeat("x", 32767)
	defer delete(near)
	wide := strings.concatenate({near, "\u3042"})
	defer delete(wide)
	cut_text, cut_ok := drone_output(wide)
	testing.expect(t, cut_ok)
	defer delete(cut_text)
	testing.expect_value(t, cut_text, near)

	_, nul := drone_output("a\x00b")
	testing.expect(t, !nul)
	free_all(context.temp_allocator)
}

@(test)
an_unrecorded_drone_answer_is_not_used :: proc(t: ^testing.T) {
	outcome := delegatehost.Outcome{state = .Completed, answer = "the finding", stored = false}
	trail: Drone_Trail
	defer trail_release(&trail)
	problem := accept_drone(outcome, "0190a1b2-c3d4-4e5f-8a9b-0c1d2e3f4a5b", &trail)
	testing.expect_value(t, problem, "research drone failed: its outcome could not be stored")
	testing.expect_value(t, trail.count, 0)
	testing.expect_value(t, trail.ids[0], "")

	outcome.stored = true
	testing.expect_value(t, accept_drone(outcome, "0190a1b2-c3d4-4e5f-8a9b-0c1d2e3f4a5b", &trail), "")
	testing.expect_value(t, trail.count, 1)
	testing.expect_value(t, trail.ids[0], "0190a1b2-c3d4-4e5f-8a9b-0c1d2e3f4a5b")
	testing.expect_value(t, trail.outputs[0], "the finding")
	free_all(context.temp_allocator)
}

@(private = "file")
Policy_Blocks :: struct {
	backing: mem.Allocator,
	blocks: [2 * rs.MAX_HITS + 1]struct {pointer: rawptr, size: int},
	live, incorrect: int,
}

@(private = "file")
policy_block_allocator :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
                               old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	f := (^Policy_Blocks)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		for &block in f.blocks {
			if block.pointer != nil {continue}
			out, err := f.backing.procedure(f.backing.data, mode, size, alignment, old, old_size, loc)
			if err == nil && len(out) > 0 {
				block = {raw_data(out), size}
				f.live += 1
			}
			return out, err
		}
		f.incorrect += 1
		return nil, .Out_Of_Memory
	case .Free:
		if old == nil {return nil, nil}
		for &block in f.blocks {
			if block.pointer != old {continue}
			if old_size != block.size {f.incorrect += 1}
			actual_size := block.size
			block = {}
			f.live -= 1
			return f.backing.procedure(f.backing.data, mode, size, alignment, old, actual_size, loc)
		}
		f.incorrect += 1
		return nil, nil
	case .Resize, .Resize_Non_Zeroed:
		f.incorrect += 1
		return nil, .Mode_Not_Implemented
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old, old_size, loc)
}

@(private = "file")
policy_test_topics :: proc() -> (ops, general: wb.Topic_ID) {
	ops, _ = wb.topic_make("topic:ops")
	general, _ = wb.topic_make(rs.GENERAL_TOPIC)
	return
}

@(test)
source_ownership_is_exact_at_each_allocation :: proc(t: ^testing.T) {
	ops, general := policy_test_topics()
	facts := []rs.Policy_Topic{{7, ops, 1, true}, {7, general, 2, true}}
	identity := rs.Policy_Identity{1, 2}
	for count in ([2]int{1, 3}) {
		for at in 1 ..= 2 * count + 2 {
			blocks := Policy_Blocks{backing = context.allocator}
			nth := Nth{backing = {policy_block_allocator, &blocks}, fail_at = at}
			allocator := mem.Allocator{nth_proc, &nth}
			capture, captured := rs.policy_capture(facts, identity, 7, ops)
			if !testing.expect(t, captured) {return}
			list: Source_Buffer
			budget := 6 * count
			complete := true
			for i in 0 ..< count {
				id := i == 0 ? ops : general
				kept, ok := source_keep(&list, &capture, id, "key", "text猫", &budget, allocator)
				if !kept || !ok {complete = false; break}
			}
			out: []Source
			if complete {out, complete = source_finish(&list, allocator)}
			testing.expect_value(t, complete, at == 2 * count + 2)
			if complete {
				testing.expect_value(t, len(out), count)
				for entry, i in out {
					testing.expect_value(t, entry.key, "key")
					testing.expect_value(t, entry.text, i + 1 == count ? "text" : "text猫")
				}
				testing.expect_value(t, capture.kept_general, count > 1)
			} else {
				testing.expect(t, out == nil)
				testing.expect(t, !rs.policy_validate(&capture, facts, identity, 7, ops))
			}
			source_strings_release(list.items[:list.count], allocator)
			sources_release(out, allocator)
			testing.expect_value(t, blocks.live, 0)
			testing.expect_value(t, blocks.incorrect, 0)
		}
	}
}

@(test)
a_zero_byte_cut_adds_no_topic :: proc(t: ^testing.T) {
	ops, general := policy_test_topics()
	facts := []rs.Policy_Topic{{7, ops, 1, true}, {7, general, 2, true}}
	identity := rs.Policy_Identity{1, 2}
	capture, ok := rs.policy_capture(facts, identity, 7, ops)
	if !testing.expect(t, ok) {return}
	list: Source_Buffer
	defer source_strings_release(list.items[:list.count], context.allocator)
	budget := 2
	kept, retained := source_keep(&list, &capture, general, "key", "猫", &budget, context.allocator)
	testing.expect(t, retained && !kept && !capture.kept_general)
	testing.expect_value(t, list.count, 0)
	testing.expect_value(t, budget, 2)
	out, fit := source_finish(&list, context.allocator)
	defer sources_release(out)
	testing.expect(t, fit && out == nil)
	capture.sealed = true
	testing.expect(t, rs.policy_validate(&capture, facts[:1], identity, 7, ops))
}

@(private = "file")
bind_policy_test_dir :: proc(b: ^Binding, name: Dir_Name, root, leaf: string) -> bool {
	path, err := strings.concatenate({root, "/", leaf})
	if err != nil {return false}
	b.dirs[name] = {path = path, fd = -1}
	made := os.make_directory(path, {.Read_User, .Write_User, .Execute_User})
	if made != nil {return false}
	fd := walk(path, true)
	if fd < 0 {return false}
	b.dirs[name].fd = fd
	st: posix.stat_t
	if posix.fstat(posix.FD(fd), &st) != .OK {return false}
	b.dirs[name].device, b.dirs[name].ino = u64(u32(st.st_dev)), u64(st.st_ino)
	return true
}

@(private = "file")
create_policy_test_topics :: proc(t: ^testing.T, b: ^Binding, ids: []wb.Topic_ID) -> bool {
	order: tp.Order_Version
	for id in ids {
		key := id
		result := tpstore.apply(b.dirs[.Topics].fd, {bot = tp.MainBot_ID(b.owner), target = id,
			key = {tp.MainBot_ID(b.owner), id, 0}, order = order, op = tp.Create{title = wb.topic_string(&key)}})
		if !testing.expect_value(t, result.reason, tp.Reason.None) {return false}
		order = result.order
	}
	return true
}

@(test)
a_revoked_capture_cannot_launch_the_first_answer :: proc(t: ^testing.T) {
	ops, general := policy_test_topics()
	unrelated, _ := wb.topic_make("topic:foreign")
	for id in ([3]wb.Topic_ID{ops, general, unrelated}) {
		policy_first_answer(t, ops, general, unrelated, id)
	}
}

@(private = "file")
policy_first_answer :: proc(t: ^testing.T, ops, general, unrelated, edited: wb.Topic_ID) {
	root, err := os.make_directory_temp("", "research-policy-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer delete(root)
	defer os.remove_all(root)
	b := Binding{owner = 7, library = "lib", notebook = "nb"}
	defer {
		b.library, b.notebook = "", ""
		binding_release(&b)
	}
	if !testing.expect(t, bind_policy_test_dir(&b, .Topics, root, "topics")) ||
		!testing.expect(t, bind_policy_test_dir(&b, .Knowledge, root, "knowledge")) ||
		!testing.expect(t, bind_policy_test_dir(&b, .Board, root, "board")) ||
		!testing.expect(t, bind_policy_test_dir(&b, .Agent_Home, root, "agent-home")) ||
		!testing.expect(t, bind_policy_test_dir(&b, .Agent_Cwd, root, "agent-cwd")) ||
		!testing.expect(t, bind_policy_test_dir(&b, .Store, root, "store")) {return}
	if !testing.expect(t, create_policy_test_topics(t, &b, {ops, general, unrelated})) {return}

	storage, why := kstore.open(b.dirs[.Knowledge].fd)
	if !testing.expect_value(t, why, kn.Reason.None) {return}
	defer kstore.close(storage)
	note := kstore.ingest(storage, 0, kn.System_Grant{trusted = true},
		kn.Ingest{id = 1, library = "lib", notebook = "nb", topic = rs.GENERAL_TOPIC,
			category = .Knowledge, markdown = "policyprobe general snippet"})
	if !testing.expect_value(t, note.reason, kn.Reason.None) {return}

	if !testing.expect(t, topic_active(&b, ops)) || !testing.expect(t, topic_active(&b, general)) {return}
	sources, gathered := gather(&b, ops, true, "policyprobe")
	defer sources_release(sources)
	if !testing.expect(t, gathered && len(sources) == 1 && b.policy.capture.kept_general) {return}
	testing.expect_value(t, sources[0].text, "policyprobe general snippet")

	run := Run{binding = &b}
	if !testing.expect(t, request_start(&run, .Ask, {"ask", "policyprobe", "topic:ops", ""})) {return}
	before, found := tpstore.get(b.dirs[.Topics].fd, 7, edited)
	if !testing.expect_value(t, found, tp.Reason.None) {return}
	paused := tpstore.apply(b.dirs[.Topics].fd,
		{bot = 7, target = edited, key = {7, edited, before.revision}, op = tp.Pause{}})
	if !testing.expect_value(t, paused.reason, tp.Reason.None) {return}
	after, reopened := tpstore.get(b.dirs[.Topics].fd, 7, edited)
	testing.expect_value(t, reopened, tp.Reason.None)
	testing.expect_value(t, after.life, tp.Lifecycle.Paused)
	testing.expect_value(t, after.revision, before.revision + 1)

	b.agent, err = strings.concatenate({root, "/agent"})
	if !testing.expect(t, err == nil) {return}
	b.model = os.get_env("NOKO_RESEARCH_TEST_MODEL", context.temp_allocator)
	if !testing.expect(t, b.model != "") {return}
	program := `#!/bin/sh
cat >/dev/null
printf 'launched\n' > "$HOME/launch"
printf '%s\n' '{"type":"result","subtype":"success","is_error":false,"session_id":"policy","result":"{\"answer_markdown\":\"policy allowed\",\"cited_doc_keys\":[],\"needs_research_drone\":false,\"research_plan\":\"\"}","stop_reason":"end_turn"}'
`
	if !testing.expect(t, os.write_entire_file(b.agent, transmute([]u8)program) == nil) {return}
	launcher, cerr := strings.clone_to_cstring(b.agent, context.temp_allocator)
	if !testing.expect(t, cerr == nil && posix.chmod(launcher, {.IRUSR, .IWUSR, .IXUSR}) == .OK) {return}
	trail: Drone_Trail
	defer trail_release(&trail)
	answer, problem := answer_rounds(&b, run.request.id, "policyprobe", ops, sources, &trail)
	defer answer_release(&answer)
	log, lerr := strings.concatenate({b.dirs[.Agent_Home].path, "/launch"})
	if !testing.expect(t, lerr == nil) {return}
	defer delete(log)
	store_root := b.dirs[.Store].path
	thread := new_ref()
	if edited == unrelated {
		if !testing.expect_value(t, problem, "") {return}
		testing.expect(t, os.exists(log))
		testing.expect_value(t, answer.markdown, "policy allowed")
		if !testing.expect(t, topic_active(&b, ops)) {return}
		commit_problem := publish_answer(store_root, run.request, {
			ref = thread, topic = "topic:ops", create = true, question = "policyprobe",
			answer = answer.markdown, now_ms = 1,
		}, context.allocator)
		if !testing.expect_value(t, commit_problem, "") {return}
		saved, loaded := store.load(store_root, b.owner, thread)
		defer store.snapshot_release(&saved)
		if !testing.expect_value(t, loaded, store.Error.None) || !testing.expect_value(t, len(saved.turns), 2) {return}
		testing.expect_value(t, saved.turns[0].role, rs.Role.User)
		testing.expect_value(t, saved.turns[0].text, "policyprobe")
		testing.expect_value(t, saved.turns[1].role, rs.Role.Bot)
		testing.expect_value(t, saved.turns[1].text, "policy allowed")
	} else {
		testing.expect_value(t, answer.markdown, "")
		testing.expect_value(t, problem, "research topic is not available")
		testing.expect_value(t, b.policy.phase, Policy_Phase.Refused)
		testing.expect(t, !os.exists(log))
		testing.expect_value(t, store.request_fail(store_root, run.request), store.Error.None)
		receipt, read := store.receipt(store_root, run.request.id)
		defer store.receipt_release(&receipt)
		testing.expect_value(t, read, store.Error.None)
		testing.expect_value(t, receipt.status, rs.Receipt_Status.Failed)
		testing.expect(t, receipt_matches(receipt, run.request))
	}
}

@(test)
partial_policy_and_a_mismatched_descriptor_cannot_admit :: proc(t: ^testing.T) {
	ops, general := policy_test_topics()
	b := Binding{owner = 7}
	testing.expect(t, !policy_admit(&b, ops))
	b.policy.phase = .Eligible
	testing.expect(t, !policy_admit(&b, ops))
	root, err := os.make_directory_temp("", "research-policy-dir-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer delete(root)
	defer os.remove_all(root)
	defer binding_release(&b)
	if !testing.expect(t, bind_policy_test_dir(&b, .Topics, root, "topics")) ||
		!testing.expect(t, bind_policy_test_dir(&b, .Board, root, "board")) ||
		!testing.expect(t, create_policy_test_topics(t, &b, {ops, general})) {return}
	b.policy = {}
	if !testing.expect(t, topic_active(&b, ops)) || !testing.expect(t, topic_active(&b, general)) {return}
	b.policy.phase = .Gathered
	b.policy.capture.sealed = true
	if !testing.expect(t, policy_admit(&b, ops)) {return}
	b.dirs[.Topics].fd, b.dirs[.Board].fd = b.dirs[.Board].fd, b.dirs[.Topics].fd
	testing.expect(t, !policy_admit(&b, ops))
	testing.expect_value(t, b.policy.phase, Policy_Phase.Refused)
}
