#+test
package selection

import "core:bytes"
import "core:encoding/hex"
import "core:encoding/json"
import "core:fmt"
import "core:io"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"

PAIR_TEST_RUN :: "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
PAIR_TEST_PATH :: "named/scope_run.itf.json"
PAIR_TEST_PREFIX :: `{"#meta":{"format":"ITF","source":"tests/flowproof/selection.qnt","status":"ok"},"vars":["draftBeforeSend","inp","lowered","observed","preview","previousExact","saved"],"states":[`

Pair_Test_Fixture :: struct {
	file: string,
	lines: [4]string,
	trace: string,
	header: string,
	a: mem.Allocator,
}

@(private)
// The fixture values are explicit expectations. The public driver must
// compile the real plan and independently observe the selected Wrike grant.
pair_test_rows :: proc(input_op, variant: string) -> [4]State {
	selected := State{
		inp = {op = "select", saved = WRIKE, location = "native", coordinate = "saved", sequence = 1},
		saved = WRIKE,
		lowered = {"Wrike", "Wrike_View", WRIKE, "saved"},
		preview = {service = true, stepId = "native", source = "saved-revision", instance = "compiled-instance", sequence = 1},
		observed = {grant = {arm = "None"}},
	}
	probe := selected
	probe.inp = {op = input_op, saved = WRIKE, selector = WRIKE, variant = variant, sequence = 1}
	probe.observed = {
		parseKind = "Ok", structural = "Matched",
		grant = {arm = "Wrike", operation = WRIKE, account = "saved", readerAccount = "reader",
			readerRight = "tasks.list", approvalId = "approved", confirmation = "approved"},
	}
	if input_op == "host" {
		probe.observed.binding, probe.observed.preparation = "Accepted", "Refused"
		switch variant {
		case "budget_one":
			probe.observed.remainingMs, probe.observed.anchoredBeforeSample = 1, true
		case "exact":
			probe.observed.preparation, probe.observed.workerEntries = "Prepared", 1
			probe.observed.remainingMs, probe.observed.budgetMs, probe.observed.anchoredBeforeSample = 2, 1, true
		case "long_mail_budget":
			selected.saved, selected.inp.saved = DRAFT, DRAFT
			selected.lowered = {"Gmail_Draft_Create", "Gmail_View", DRAFT, "saved"}
			selected.preview.service, selected.preview.gmail = false, true
			probe.saved, probe.inp.saved, probe.inp.selector = DRAFT, DRAFT, DRAFT
			probe.lowered, probe.preview = selected.lowered, selected.preview
			probe.observed.grant = {arm = "Gmail", operation = DRAFT, account = "saved", approvalId = "approved", confirmation = "approved"}
			probe.observed.preparation, probe.observed.workerEntries = "Prepared", 1
			probe.observed.remainingMs, probe.observed.budgetMs, probe.observed.anchoredBeforeSample = 600002, 600000, true
		case "stale_sequence":
			selected.inp.sequence, selected.preview.sequence = 2, 2
			probe.inp.sequence, probe.preview.sequence = 2, 2
			probe.inp.variant = "exact"
			probe.observed.binding, probe.observed.preparation = "Refused", ""
		}
	}
	return {
		{inp = {op = "init"}, lowered = {tag = "Invalid", arm = "None"}, observed = {grant = {arm = "None"}}},
		selected, probe, probe,
	}
}

@(private)
// Encodes a fixture into ITF separately from the native row framing. The only
// plain integer in the ITF row is its explicit #meta.index.
pair_test_itf_row :: proc(t: ^testing.T, out: ^strings.Builder, row: State, index: int, a: mem.Allocator) {
	native, err := json.marshal(row, allocator = a)
	if !testing.expect(t, err == nil) do testing.fail_now(t)
	fmt.sbprintf(out, `{{"#meta":{{"index":%d}},`, index)
	text := string(native[1:])
	tokens := json.make_tokenizer(text, .JSON, true)
	begin := 0
	for {
		token, lex_err := json.get_token(&tokens)
		if lex_err == .EOF {break}
		if !testing.expect(t, lex_err == nil) do testing.fail_now(t)
		if token.kind != .Integer {continue}
		fmt.sbprintf(out, `%s{{"#bigint":"%s"}}`, text[begin:token.offset], token.text)
		begin = token.offset + len(token.text)
	}
	pair_test_append(t, out, text[begin:])
}

@(private)
pair_test_append :: proc(t: ^testing.T, out: ^strings.Builder, value: string) {
	_, err := strings.write_string(out, value)
	if !testing.expect(t, err == nil) do testing.fail_now(t)
}

@(private)
pair_test_hash :: proc(t: ^testing.T, value: string, a: mem.Allocator) -> string {
	digest := source_hash(transmute([]byte)value)
	encoded, err := hex.encode(digest[:], a)
	if !testing.expect(t, err == nil) do testing.fail_now(t)
	return string(encoded)
}

@(private)
pair_test_line :: proc(t: ^testing.T, index: int, state: State, a: mem.Allocator) -> string {
	row, err := json.marshal(struct {index: int, actual: State}{index, state}, allocator = a)
	if !testing.expect(t, err == nil) do testing.fail_now(t)
	line, alloc_err := strings.concatenate({string(row), "\n"}, a)
	if !testing.expect(t, alloc_err == nil) do testing.fail_now(t)
	return line
}

@(private)
pair_test_fixture :: proc(t: ^testing.T, store: string, rows: [4]State, a: mem.Allocator) -> Pair_Test_Fixture {
	f := Pair_Test_Fixture{a = a}
	parent, parent_err := strings.concatenate({store, "/named"}, a)
	if !testing.expect(t, parent_err == nil && os.make_directory(parent, {.Read_User, .Write_User, .Execute_User}) == nil) do testing.fail_now(t)
	path, path_err := strings.concatenate({store, "/", PAIR_TEST_PATH}, a)
	if !testing.expect(t, path_err == nil) do testing.fail_now(t)
	f.file = path
	trace, trace_err := strings.builder_make_len_cap(0, 8192, a)
	if !testing.expect(t, trace_err == nil) do testing.fail_now(t)
	pair_test_append(t, &trace, PAIR_TEST_PREFIX)
	for row, index in rows {
		if index > 0 {pair_test_append(t, &trace, ",")}
		pair_test_itf_row(t, &trace, row, index, a)
		f.lines[index] = pair_test_line(t, index, row, a)
	}
	pair_test_append(t, &trace, "]}")
	f.trace = strings.to_string(trace)
	if !testing.expect(t, os.write_entire_file(path, f.trace) == nil) do testing.fail_now(t)
	digest := pair_test_hash(t, f.trace, a)
	f.header = fmt.aprintf(
		`{{"version":1,"runId":"%s","source":"%s","path":"%s","bytes":%d,"traceDigest":"%s","count":4}}` + "\n",
		PAIR_TEST_RUN, SOURCE, PAIR_TEST_PATH, len(f.trace), digest, allocator = a)
	return f
}

@(private)
pair_test_block :: proc(t: ^testing.T, f: Pair_Test_Fixture) -> string {
	block, err := strings.concatenate({f.header, f.lines[0], f.lines[1], f.lines[2], f.lines[3]}, f.a)
	if !testing.expect(t, err == nil) do testing.fail_now(t)
	return block
}

@(private)
pair_test_replay :: proc(t: ^testing.T, f: Pair_Test_Fixture, block: string, want: bool,
                         run_id := PAIR_TEST_RUN, block_digest := "") {
	digest := block_digest if block_digest != "" else pair_test_hash(t, block, f.a)
	stream: bytes.Reader
	input := io.to_reader(bytes.reader_init(&stream, transmute([]byte)block))
	receipt, ok := check_paired_trace(f.file, run_id, digest, input, f.a)
	if !testing.expect_value(t, ok, want) {return}
	if want {
		testing.expect_value(t, receipt.path, PAIR_TEST_PATH)
		testing.expect_value(t, receipt.count, 4)
		testing.expect_value(t, string(receipt.trace_digest[:]), pair_test_hash(t, f.trace, f.a))
	} else {
		testing.expect_value(t, receipt, Pair_Receipt{})
	}
}

@(private)
pair_test_replace :: proc(t: ^testing.T, text, old, new: string, a: mem.Allocator) -> string {
	if !testing.expect_value(t, strings.count(text, old), 1) do testing.fail_now(t)
	replaced, allocated := strings.replace_all(text, old, new, a)
	if !testing.expect(t, allocated) do testing.fail_now(t)
	return replaced
}

@(test)
selection_paired_reader_rejects_invalid_blocks :: proc(t: ^testing.T) {
	root: [posix.PATH_MAX + 1]byte
	store := private_store(&root)
	if !testing.expect(t, store != "") {return}
	defer testing.expect(t, os.remove_all(store) == nil)
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	rows := pair_test_rows("selector", "exact")
	f := pair_test_fixture(t, store, rows, a)
	good := pair_test_block(t, f)
	pair_test_replay(t, f, good, true)

	pair_test_replay(t, f, good, false, run_id = pair_test_hash(t, "other invocation", a))
	pair_test_replay(t, f, good, false, block_digest = pair_test_hash(t, "other block", a))
	pair_test_replay(t, f, good, true)
	for mutant_header in ([?]struct {old, new: string}{
		{PAIR_TEST_PATH, "named/ticket_run.itf.json"},
		{SOURCE, "repo/tests/flowproof/selection.qnt"},
		{`"count":4`, `"count":5`},
		{`"version":1`, `"version":1,"unexpected":false`},
		{`"version":1`, `"version":2`},
		{fmt.aprintf(`"bytes":%d`, len(f.trace), allocator = a), `"bytes":0`},
		{pair_test_hash(t, f.trace, a), pair_test_hash(t, "other trace", a)},
	}) {
		mutant := f
		mutant.header = pair_test_replace(t, f.header, mutant_header.old, mutant_header.new, a)
		pair_test_replay(t, mutant, pair_test_block(t, mutant), false)
		pair_test_replay(t, f, good, true)
	}

	// Same length and valid JSON, but the bytes parsed would differ.
	changed_trace := pair_test_replace(t, f.trace, `"format":"ITF"`, `"format":"itf"`, a)
	if !testing.expect(t, os.write_entire_file(f.file, changed_trace) == nil) {return}
	pair_test_replay(t, f, good, false)
	if !testing.expect(t, os.write_entire_file(f.file, f.trace) == nil) {return}
	pair_test_replay(t, f, good, true)

	mutant := f
	// Rows 2 and 3 have exactly the same input. Position still matters.
	mutant.lines[3] = f.lines[2]
	pair_test_replay(t, mutant, pair_test_block(t, mutant), false)
	pair_test_replay(t, f, good, true)
	for suffix in ([?]string{good[:len(good)-1], good[:len(good)-len(f.lines[3])]}) {
		pair_test_replay(t, f, suffix, false)
		pair_test_replay(t, f, good, true)
	}
	extra, extra_err := strings.concatenate({good, "\n"}, a)
	if !testing.expect(t, extra_err == nil) {return}
	pair_test_replay(t, f, extra, false)
	pair_test_replay(t, f, good, true)
	overlong, overlong_err := make([]byte, MAX_PAIR_LINE + 1, a)
	if !testing.expect(t, overlong_err == nil) {return}
	for &ch in overlong {ch = ' '}
	overlong[len(overlong)-1] = '\n'
	mutant.lines[3] = string(overlong)
	pair_test_replay(t, mutant, pair_test_block(t, mutant), false)
	pair_test_replay(t, f, good, true)

	for change in ([?]struct{old, new: string}{
		{`"readerAccount":"reader",`, ""},
		{`"activePresent":false,`, ""},
		{`"activePresent":false`, `"activePresent":false,"extra":false`},
		{`"activePresent":false`, `"activePresent":false,"active\u0050resent":false`},
		{`"activePresent":false`, `"activePresent":0`},
		{`"remainingMs":0`, `"remainingMs":true`},
		{`"remainingMs":0`, `"remainingMs":0.0`},
		{`"remainingMs":0`, `"remainingMs":0e0`},
		{`"remainingMs":0`, `"remainingMs":-0`},
		{`"remainingMs":0`, `"remainingMs":18446744073709551616`},
		{`"remainingMs":0`, `"remainingMs":340282366920938463463374607431768211456`},
		{`"readerAccount":"reader"`, `"readerAccount":"reader\u0000"`},
		{`"readerAccount":"reader"`, `"readerAccount":"reader\ud800"`},
		{`"readerAccount":"reader"`, "\"readerAccount\":\"\xff\""},
		{`"readerAccount":"reader"`, "\"readerAccount\":\"\x00\""},
	}) {
		mutant.lines[3] = pair_test_replace(t, f.lines[3], change.old, change.new, a)
		pair_test_replay(t, mutant, pair_test_block(t, mutant), false)
		pair_test_replay(t, f, good, true)
	}
}

@(test)
selection_paired_adapter_preserves_public_and_private_observations :: proc(t: ^testing.T) {
	for variant in ([?]string{"selector", "foreign_run", "other_step", "budget_one", "exact", "long_mail_budget", "stale_sequence"}) {
		root: [posix.PATH_MAX + 1]byte
		store := private_store(&root)
		if !testing.expect(t, store != "") {return}
		defer testing.expect(t, os.remove_all(store) == nil)
		arena: mem.Dynamic_Arena
		mem.dynamic_arena_init(&arena)
		defer mem.dynamic_arena_destroy(&arena)
		a := mem.dynamic_arena_allocator(&arena)
		input_op := "selector" if variant == "selector" else "host"
		rows := pair_test_rows(input_op, "exact" if variant == "selector" else variant)
		f := pair_test_fixture(t, store, rows, a)
		good := pair_test_block(t, f)
		pair_test_replay(t, f, good, true)

		edited := rows[3]
		switch variant {
		case "selector":
			wrong_input := edited
			wrong_input.inp.selector = DRAFT
			mutant := f
			mutant.lines[3] = pair_test_line(t, 3, wrong_input, a)
			pair_test_replay(t, mutant, pair_test_block(t, mutant), false)
			pair_test_replay(t, f, good, true)
			edited.observed.grant.readerAccount = "forged-reader"
		case "foreign_run": edited.observed.preparation = "Prepared"
		case "other_step": edited.observed.workerEntries = 1
		case "budget_one": edited.observed.anchoredBeforeSample = false
		case "exact", "long_mail_budget": edited.observed.budgetMs += 1
		case "stale_sequence": edited.observed.anchoredBeforeSample = true
		}
		mutant := f
		mutant.lines[3] = pair_test_line(t, 3, edited, a)
		pair_test_replay(t, mutant, pair_test_block(t, mutant), false)
		pair_test_replay(t, f, good, true)

		if variant == "exact" {
			for field in ([?]string{"binding", "remainingMs", "workerEntries"}) {
				edited = rows[3]
				switch field {
				case "binding": edited.observed.binding = "Refused"
				case "remainingMs": edited.observed.remainingMs += 1
				case "workerEntries": edited.observed.workerEntries = 0
				}
				mutant.lines[3] = pair_test_line(t, 3, edited, a)
				pair_test_replay(t, mutant, pair_test_block(t, mutant), false)
				pair_test_replay(t, f, good, true)
			}
		}
		if variant == "selector" || variant == "exact" {
			// Forge the same overlapping value in both streams. Even matching
			// private and expected values must fail if public action disagrees.
			edited = rows[3]
			if variant == "selector" {edited.observed.grant.readerAccount = "forged-reader"}
			if variant == "exact" {edited.observed.binding = "Refused"}
			rows[3] = edited
			other: [posix.PATH_MAX + 1]byte
			other_store := private_store(&other)
			if !testing.expect(t, other_store != "") {return}
			defer testing.expect(t, os.remove_all(other_store) == nil)
			forged := pair_test_fixture(t, other_store, rows, a)
			pair_test_replay(t, forged, pair_test_block(t, forged), false)
			pair_test_replay(t, f, good, true)
		}
	}
}
