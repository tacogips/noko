package main

import "core:bytes"
import "core:crypto/sha2"
import "core:encoding/hex"
import "core:fmt"
import "core:io"
import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"

DRIVER_PAIR_ID :: "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

@(test)
flowproof_driver_requires_exact_command_and_absolute_operands :: proc(t: ^testing.T) {
	backing: [128]byte
	output := strings.builder_from_bytes(backing[:])
	for args in ([?][]string{
		{}, {"selection"}, {"/trace.itf.json"}, {"unknown", "/trace.itf.json"},
		{"selection", ""}, {"selection", "trace.itf.json"}, {"selection", "/trace\x00.itf.json"},
		{"selection", "/trace.itf.json", "/second.itf.json"},
		{"selection-paired", "/named/scope_run.itf.json"},
		{"selection-paired", "/named/scope_run.itf.json", DRIVER_PAIR_ID},
		{"selection-paired", "/named/scope_run.itf.json", DRIVER_PAIR_ID, DRIVER_PAIR_ID, "--extra"},
		{"selection-paired", "named/scope_run.itf.json", DRIVER_PAIR_ID, DRIVER_PAIR_ID},
		{"selection-paired", "/named/scope_run.itf.json", "", DRIVER_PAIR_ID},
		{"selection-paired", "/named/scope_run.itf.json", DRIVER_PAIR_ID, "bad"},
		{"selection-paired", "/named/scope_run.itf.json", DRIVER_PAIR_ID, "A123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"},

		{"publication", "/trace.itf.json"}, {"publication", "trace.itf.json", "/observation.json"},
		{"publication", "/trace.itf.json", "observation.json"},
		{"publication", "/trace.itf.json", "/observation.json", "--extra"},
	}) {
		testing.expect_value(t, replay(args, strings.to_writer(&output)), 2)
		testing.expect_value(t, strings.to_string(output), "")
	}
}

SELECTION_HEADER :: `{"#meta":{"format":"ITF","source":"tests/flowproof/selection.qnt","status":"ok"},
"vars":["draftBeforeSend","inp","lowered","observed","preview","previousExact","saved"],"states":[`
SELECTION_OBSERVED :: `"observed":{"anchoredBeforeSample":false,"binding":"","budgetMs":{"#bigint":"0"},
"dispatch":{"activePresent":false,"cancelPresent":false,"deadlinePresent":false,"inode":{"#bigint":"0"},"item":{"#bigint":"0"},"livePresent":false,"policyPresent":false,"previewValid":false,"productivityBound":false,"runId":{"#bigint":"0"},"serial":{"#bigint":"0"},"serviceOnly":false,"startedPresent":false,"wave":{"#bigint":"0"}},
"grant":{"account":"","approvalId":"","arm":"None","bucketRight":"","confirmation":"","listRight":"","objectRight":"","operation":"","payment":"","readPath":"","readerAccount":"","readerRight":"","storageAccount":""},"guardResult":"","parseKind":"","preparation":"","remainingMs":{"#bigint":"0"},"structural":"","workerEntries":{"#bigint":"0"}}`
SELECTION_INIT :: `{"#meta":{"index":0},"draftBeforeSend":false,
"inp":{"coordinate":"","location":"","op":"init","saved":"","selector":"","sequence":{"#bigint":"0"},"variant":""},
"lowered":{"account":"","arm":"None","operation":"","tag":"Invalid"},` + SELECTION_OBSERVED + `,
"preview":{"gmail":false,"google":false,"instance":"","sequence":{"#bigint":"0"},"service":false,"source":"","stepId":""},
"previousExact":false,"saved":""}`
SELECTION_DRAFT :: `,{"#meta":{"index":1},"draftBeforeSend":false,
"inp":{"coordinate":"saved","location":"native","op":"select","saved":"gmail.draft_create","selector":"","sequence":{"#bigint":"1"},"variant":""},
"lowered":{"account":"saved","arm":"Gmail_View","operation":"gmail.draft_create","tag":"Gmail_Draft_Create"},` + SELECTION_OBSERVED + `,
"preview":{"google":false,"instance":"compiled-instance","sequence":{"#bigint":"1"},"service":false,"source":"saved-revision","stepId":"native","gmail":`
SELECTION_END :: `},"previousExact":false,"saved":"gmail.draft_create"}]}`

@(test)
flowproof_driver_selection_compares_last_row_before_reporting_success :: proc(t: ^testing.T) {
	a := context.allocator
	root := fixture_root(t, a)
	defer delete(root, a)
	defer testing.expect(t, os.remove_all(root) == nil)
	path, path_err := strings.concatenate({root, "/selection with spaces.itf.json"}, a)
	if !testing.expect(t, path_err == nil) do return
	defer delete(path, a)

	backing: [128]byte
	output := strings.builder_from_bytes(backing[:])
	args := []string{"selection", path}
	good :: SELECTION_HEADER + SELECTION_INIT + SELECTION_DRAFT + "true" + SELECTION_END
	mutant :: SELECTION_HEADER + SELECTION_INIT + SELECTION_DRAFT + "false" + SELECTION_END
	if !testing.expect(t, os.write_entire_file(path, good) == nil) do return
	testing.expect_value(t, replay(args, strings.to_writer(&output)), 0)
	testing.expect_value(t, strings.to_string(output), "flowproof selection: 1 trace passed\n")
	strings.builder_reset(&output)
	if !testing.expect(t, os.write_entire_file(path, mutant) == nil) do return
	testing.expect_value(t, replay(args, strings.to_writer(&output)), 1)
	testing.expect_value(t, strings.to_string(output), "")
	if !testing.expect(t, os.write_entire_file(path, "{") == nil) do return
	testing.expect_value(t, replay(args, strings.to_writer(&output)), 1)
	testing.expect_value(t, strings.to_string(output), "")
}

SELECTION_DRAFT_STATUS :: `"draftBeforeSend":false,
"inp":{"coordinate":"","location":"","op":"status","saved":"gmail.draft_create","selector":"","sequence":{"#bigint":"0"},"variant":""},
"lowered":{"account":"saved","arm":"Gmail_View","operation":"gmail.draft_create","tag":"Gmail_Draft_Create"},` + SELECTION_OBSERVED + `,
"preview":{"google":false,"instance":"compiled-instance","sequence":{"#bigint":"1"},"service":false,"source":"saved-revision","stepId":"native","gmail":true},
"previousExact":false,"saved":"gmail.draft_create"}`

@(test)
flowproof_driver_paired_receipt_requires_complete_stdin_and_last_comparison :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	root := fixture_root(t, a)
	defer testing.expect(t, os.remove_all(root) == nil)
	dir, dir_err := strings.concatenate({root, "/named"}, a)
	if !testing.expect(t, dir_err == nil && os.make_directory(dir) == nil) {return}
	relative :: "named/scope_run.itf.json"
	path, path_err := strings.concatenate({root, "/", relative}, a)
	if !testing.expect(t, path_err == nil) {return}

	status2 :: `,{"#meta":{"index":2},` + SELECTION_DRAFT_STATUS
	status3 :: `,{"#meta":{"index":3},` + SELECTION_DRAFT_STATUS
	draft :: SELECTION_DRAFT + `true},"previousExact":false,"saved":"gmail.draft_create"}`
	trace :: SELECTION_HEADER + SELECTION_INIT + draft + status2 + status3 + "]}"
	if !testing.expect(t, os.write_entire_file(path, trace) == nil) {return}
	trace_digest := driver_sha256(t, trace, a)
	framed, frame_err := strings.builder_make_len_cap(0, 8192, a)
	if !testing.expect(t, frame_err == nil) {return}
	fmt.sbprintf(&framed, `{{"version":1,"runId":"%s","source":"tests/flowproof/selection.qnt","path":"%s","bytes":%d,"traceDigest":"%s","count":4}}` + "\n",
		DRIVER_PAIR_ID, relative, len(trace), trace_digest)
	for row, index in ([?]string{SELECTION_INIT, draft, status2, status3}) {
		actual, actual_err := strings.builder_make_len_cap(0, 2048, a)
		if !testing.expect(t, actual_err == nil) {return}
		begin := strings.index_byte(row, '}') + 2
		fmt.sbprintf(&actual, `{{"index":%d,"actual":{{%s}}`, index, row[begin:])
		for change in ([?]struct{old, new: string}{
			{"\n", ""}, {`{"#bigint":"0"}`, "0"}, {`{"#bigint":"1"}`, "1"},
		}) {
			_, replace_err := strings.builder_replace_all(&actual, change.old, change.new)
			if !testing.expect(t, replace_err == nil) {return}
		}
		_, append_err := strings.write_string(&framed, strings.to_string(actual))
		_, lf_err := strings.write_byte(&framed, '\n')
		if !testing.expect(t, append_err == nil && lf_err == nil) {return}
	}
	block := strings.to_string(framed)
	block_digest := driver_sha256(t, block, a)
	args := []string{"selection-paired", path, DRIVER_PAIR_ID, block_digest}
	backing: [256]byte
	output := strings.builder_from_bytes(backing[:])
	writer := strings.to_writer(&output)
	input: bytes.Reader
	testing.expect_value(t, replay(args, writer, io.to_reader(bytes.reader_init(&input, nil))), 1)
	testing.expect_value(t, strings.to_string(output), "")
	testing.expect_value(t, replay(args, writer, io.to_reader(bytes.reader_init(&input, transmute([]byte)block))), 0)
	testing.expect_value(t, strings.to_string(output), fmt.aprintf("flowproof paired %s %s %s %s 4\n",
		DRIVER_PAIR_ID, relative, trace_digest, block_digest, allocator = a))
	strings.builder_reset(&output)

	// Rebind the block digest after truncation to exercise framing at the last row.
	short := block[:len(block)-1]
	args[3] = driver_sha256(t, short, a)
	testing.expect_value(t, replay(args, writer, io.to_reader(bytes.reader_init(&input, transmute([]byte)short))), 1)
	testing.expect_value(t, strings.to_string(output), "")
	args[3] = block_digest
	testing.expect_value(t, replay(args, writer, io.to_reader(bytes.reader_init(&input, transmute([]byte)block))), 0)
}

@(private)
driver_sha256 :: proc(t: ^testing.T, value: string, a: mem.Allocator) -> string {
	hash: sha2.Context_256
	digest: [32]byte
	sha2.init_256(&hash)
	sha2.update(&hash, transmute([]byte)value)
	sha2.final(&hash, digest[:])
	encoded, err := hex.encode(digest[:], a)
	if !testing.expect(t, err == nil) do testing.fail_now(t)
	return string(encoded)
}

PUBLICATION_KEY :: `{"owner":"","ordinal":0,"serial":"","wave":0,"item":0}`
PUBLICATION_JOURNAL :: `{"started":false,"literalReceipt":false,"followingReceipt":false,
"activeKey":` + PUBLICATION_KEY + `,"staged":false,"receiptKey":` + PUBLICATION_KEY + `,
"disposition":"","nativeOutput":"","outputFirst":"","outputSecond":"","cause":"",
"uncertainKey":` + PUBLICATION_KEY + `,"sink":"","adapter":""}`
PUBLICATION_INIT :: `"inp":{"op":"init","family":"","contender":"","seconds":0,"confirmation":"","reply":"",
"barrier":"","reader":"","isolatedStatus":false},
"st":{"family":"","approved":false,"correlated":false,"observedSchedule":"",
"claim":{"owner":"","key":` + PUBLICATION_KEY + `,"exact":false,"seconds":0,"cutAt":""},
"wire":{"requests":0,"method":"","path":"","owner":"","reviewedBytes":false,"draftPosts":0,"messageSends":0,
"previewGets":0,"liveGets":0,"reconciliationGets":0},
"evidence":{"familyState":"","firstId":"","secondId":"","slots":0},
"journalA":` + PUBLICATION_JOURNAL + `,"journalB":` + PUBLICATION_JOURNAL + `,
"raceReady":false,"refusedPeer":"","exactRecovery":"","checkedFamily":false},
"answer":{"exitCode":-1,"decision":"","familyState":"","statusExit":-1,"firstId":"","secondId":"","slots":0}`

@(test)
flowproof_driver_publication_binds_observation_to_exact_trace :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	root := fixture_root(t, a)
	defer testing.expect(t, os.remove_all(root) == nil)
	trace_path, trace_path_err := strings.concatenate({root, "/publication.itf.json"}, a)
	observation_path, observation_path_err := strings.concatenate({root, "/wire observation.json"}, a)
	if !testing.expect(t, trace_path_err == nil && observation_path_err == nil) do return

	fields, alloc_err := strings.builder_make_len_cap(0, len(PUBLICATION_INIT), a)
	if !testing.expect(t, alloc_err == nil) do return
	_, append_err := strings.write_string(&fields, PUBLICATION_INIT)
	if !testing.expect(t, append_err == nil) do return
	_, zero_err := strings.builder_replace_all(&fields, ":0", `:{"#bigint":"0"}`)
	if !testing.expect(t, zero_err == nil) do return
	_, negative_err := strings.builder_replace_all(&fields, ":-1", `:{"#bigint":"-1"}`)
	if !testing.expect(t, negative_err == nil) do return
	trace, trace_err := strings.concatenate({
		`{"#meta":{"source":"tests/flowproof/publication.qnt","format":"ITF","status":"ok"},
"vars":["inp","st","answer"],"states":[{"#meta":{"index":0},`, strings.to_string(fields), "}]}", "\n",
	}, a)
	if !testing.expect(t, trace_err == nil) do return
	hash: sha2.Context_256
	digest: [32]byte
	sha2.init_256(&hash)
	sha2.update(&hash, transmute([]byte)trace)
	sha2.final(&hash, digest[:])
	digest_hex, hex_err := hex.encode(digest[:], a)
	if !testing.expect(t, hex_err == nil) do return
	observation, obs_err := strings.concatenate({
		`{"source":"tests/flowproof/publication.qnt","traceDigest":"`, string(digest_hex),
		`","rows":[{"index":0,"raw":{},"clock":null,`, PUBLICATION_INIT, "}]}",
	}, a)
	if !testing.expect(t, obs_err == nil) do return
	if !testing.expect(t, os.write_entire_file(trace_path, trace) == nil) ||
	   !testing.expect(t, os.write_entire_file(observation_path, observation) == nil) {
		return
	}

	backing: [128]byte
	output := strings.builder_from_bytes(backing[:])
	args := []string{"publication", trace_path, observation_path}
	testing.expect_value(t, replay(args, strings.to_writer(&output)), 0)
	testing.expect_value(t, strings.to_string(output), "flowproof publication: 1 trace passed\n")
	strings.builder_reset(&output)
	if !testing.expect(t, os.write_entire_file(trace_path, trace[:len(trace)-1]) == nil) do return
	testing.expect_value(t, replay(args, strings.to_writer(&output)), 1)
	testing.expect_value(t, strings.to_string(output), "")
	if !testing.expect(t, os.write_entire_file(observation_path, "{") == nil) do return
	testing.expect_value(t, replay(args, strings.to_writer(&output)), 1)
	testing.expect_value(t, strings.to_string(output), "")
}

@(private)
fixture_root :: proc(t: ^testing.T, a: mem.Allocator) -> string {
	buffer: [4096]byte
	parent, env_err := os.lookup_env(buffer[:], "TMPDIR")
	if !testing.expect(t, env_err == nil && strings.has_prefix(parent, "/"), "set private absolute TMPDIR") {
		testing.fail_now(t)
	}
	root, err := os.make_directory_temp(parent, "flowproof-driver-*", a)
	if !testing.expect(t, err == nil) do testing.fail_now(t)
	return root
}
