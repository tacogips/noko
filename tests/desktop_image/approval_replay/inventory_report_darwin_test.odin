#+test
#+vet explicit-allocators

package main

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import dd "../../../odin/desktopdelivery"

REPORT_TEST_REVISION :: "0123456789abcdef0123456789abcdef01234567"

@(test)
approval_inventory_report_exit_status :: proc(t: ^testing.T) {
	cases := [?]struct {
		result: Result,
		exit: int,
	}{
		{{matched = true}, 0},
		{{}, 3},
		{{matched = true, first = Issue{stage = "Manifest"}}, 3},
		{{first = manifest_issue(.Pin, "Caller_Pin", "sha256", 2)}, 2},
		{{first = manifest_issue(.Pin, "Manifest_Pin", "sha256")}, 3},
		{{first = manifest_issue(.Bounds, "Manifest_Pin", "rows")}, 3},
		{{first = manifest_issue(.Pin, "Evidence_Pin", "sha256")}, 3},
		{{first = manifest_issue(.Pin, "Inventory_Order", "sha256")}, 3},
		{{first = manifest_issue(.Pin, "Manifest", "sha256")}, 2},
		{{first = manifest_issue(.Pin, "Trace_Pin", "sha256")}, 2},
		{{first = manifest_issue(.Identity, "Manifest_Order", "name", 0)}, 2},
		{{first = manifest_issue(.Unsupported, "Field_Fixture_Inventory", "", 0)}, 3},
		{{first = manifest_issue(.Allocation, "Trace_Output", "rows")}, 3},
		{{first = manifest_issue(.IO, "Read_Manifest", "")}, 3},
		{{matched = true, cleanup = manifest_issue(.IO, "Close_Manifest", "")}, 3},
		{{first = manifest_issue(.Invalid, "Manifest_Decode", "line"),
		  cleanup = manifest_issue(.IO, "Close_Manifest", "")}, 3},
		{{first = manifest_issue(dd.Error(100), "Manifest", "")}, 3},
	}
	for test in cases {
		testing.expect_value(t, inventory_exit(test.result), test.exit)
	}
}

@(test)
approval_inventory_report_matched_binds_reviewed_totals :: proc(t: ^testing.T) {
	cases := [?]struct {
		corpus: Corpus,
		name: string,
		key, manifest: string,
		entries, rows, manifest_bytes, trace_bytes, max_bytes, max_rows: json.Integer,
	}{
		{.Directed, "directed",
		 "c9dd8852f9a9d46baa52077cd3c44b6be0129fe62bc1b2ce00a2fc94acb5e7ee",
		 "4b49206449b074e959f790b90d9d97e0cc178448350934383d457053b4b4f921",
		 1184, 162512, 151598, 72872851, 316587, 708},
		{.Continuation, "continuation",
		 "33300cc8d6482f7ea0527797123c77dc848bd778670c5f7de75f228278b34de1",
		 "d15df60585594f973604fa185b84fb39ec13776a300c7eb1119df4fc2818dc63",
		 60, 7966, 7741, 3571695, 136657, 305},
		{.Seeded, "seeded",
		 "bd4e39fbc6f73cb58cc2efd707fc3d42813ba3745b5e50c6d4dc7ae1a9774196",
		 "ed9bbf0543157828ed3eadb06f18ed2f9231a4f872113cd317f906820cca9139",
		 1000, 1025000, 89890, 459331356, 459550, 1025},
	}
	order: [APPROVAL_DIRECTED_COUNT]Expected
	for test in cases {
		pin, issue := inventory_pin(test.corpus, order[:])
		if !testing.expect_value(t, issue.err, dd.Error.None) {
			return
		}
		wire: [4096]u8
		report := read_inventory_report(t, &pin, {matched = true}, REPORT_TEST_REVISION, true, wire[:])
		defer json.destroy_value(report, context.allocator)
		root, ok := report.(json.Object)
		if !testing.expect(t, ok) {
			return
		}
		testing.expect_value(t, root["corpus"].(json.String), test.name)
		testing.expect_value(t, root["inventoryMatched"].(json.Boolean), true)
		testing.expect_value(t, root["accepted"].(json.Boolean), false)
		testing.expect_value(t, root["exit"].(json.Integer), 0)
		evidence := root["evidence"].(json.Object)
		testing.expect_value(t, evidence["manifestSha256"].(json.String), test.manifest)
		testing.expect_value(t, evidence["key"].(json.String), test.key)
		testing.expect_value(t, evidence["pinStatus"].(json.String), "bound")
		testing.expect_value(t, evidence["revision"].(json.String), REPORT_TEST_REVISION)
		testing.expect_value(t, evidence["modelSha256"].(json.String),
			"ee03d7c4c1a7827beb266ac384b6be58180f797d04f1ac42ccea50bb317724f3")
		testing.expect_value(t, evidence["modelRevision"].(json.String), "70305988e3c4d45fa1c2d9d22dbab5410f2100b8")
		testing.expect_value(t, evidence["ravenRevision"].(json.String), "9fb5bc05a5e8e5299daec843e15e59b1f72c0258")
		total_groups := [?]string{"approved", "validated"}
		for key in total_groups {
			totals := root[key].(json.Object)
			testing.expect_value(t, totals["entries"].(json.Integer), test.entries)
			testing.expect_value(t, totals["rows"].(json.Integer), test.rows)
			testing.expect_value(t, totals["manifestBytes"].(json.Integer), test.manifest_bytes)
			testing.expect_value(t, totals["traceBytes"].(json.Integer), test.trace_bytes)
		}
		approved := root["approved"].(json.Object)
		testing.expect_value(t, approved["maxTraceBytes"].(json.Integer), test.max_bytes)
		testing.expect_value(t, approved["maxTraceRows"].(json.Integer), test.max_rows)
		testing.expect_value(t, approved["maxDepth"].(json.Integer), 5)
		missing := root["missing"].(json.Object)
		testing.expect_value(t, missing["fieldFixtureInventory"].(json.Boolean), true)
		testing.expect_value(t, missing["nativeComparisons"].(json.Integer), 0)
		testing.expect(t, len(missing["rows"].(json.String)) > 0)
		testing.expect(t, len(missing["fields"].(json.Array)) > 0)
		testing.expect(t, len(missing["owners"].(json.Array)) > 0)
	}
}

@(test)
approval_inventory_report_failure_attribution :: proc(t: ^testing.T) {
	order: [APPROVAL_CONTINUATION_COUNT]Expected
	pin, pin_issue := inventory_pin(.Continuation, order[:])
	if !testing.expect_value(t, pin_issue.err, dd.Error.None) {
		return
	}
	first := Issue{.Identity, "Trace_Link", "audit", 2, 7}
	cleanup := manifest_issue(.IO, "Retained_Close_Trace", "", 2)
	wire: [4096]u8
	report := read_inventory_report(t, &pin, {first = first, cleanup = cleanup}, REPORT_TEST_REVISION, true, wire[:])
	defer json.destroy_value(report, context.allocator)
	root, ok := report.(json.Object)
	if !testing.expect(t, ok) {
		return
	}
	expect_inventory_report_refusal(t, root, 3)
	testing.expect_value(t, root["approved"].(json.Object)["entries"].(json.Integer), 60)
	observed := root["first"].(json.Object)
	testing.expect_value(t, observed["stage"].(json.String), first.stage)
	testing.expect_value(t, observed["field"].(json.String), first.field)
	testing.expect_value(t, observed["index"].(json.Integer), 2)
	testing.expect_value(t, observed["indexScope"].(json.String), "manifest_entry")
	testing.expect_value(t, observed["row"].(json.Integer), 7)
	testing.expect_value(t, observed["error"].(json.String), "Identity")
	observed_cleanup := root["cleanup"].(json.Object)
	testing.expect_value(t, observed_cleanup["stage"].(json.String), cleanup.stage)
	testing.expect_value(t, observed_cleanup["index"].(json.Integer), 2)
	testing.expect_value(t, observed_cleanup["row"].(json.Integer), -1)
	testing.expect_value(t, observed_cleanup["error"].(json.String), "IO")
}

@(test)
approval_inventory_report_preserves_reader_vocabulary :: proc(t: ^testing.T) {
	// The integration readers live outside this package revision. Exercise
	// their fixed Issue vocabulary at the report boundary.
	cases := [?]struct {
		first, cleanup: Issue,
		exit: json.Integer,
		first_scope: string,
	}{
		{manifest_issue(.Invalid, "Arguments", "command", 0), {}, 2, "argument_after_program"},
		{manifest_issue(.Unsupported, "Field_Fixture_Inventory", "command", 0), {}, 3, "argument_after_program"},
		{manifest_issue(.Invalid, "Arguments", "manifest", 3), {}, 2, "argument_after_program"},
		{manifest_issue(.Invalid, "Arguments", "directory", 4), {}, 2, "argument_after_program"},
		{manifest_issue(.IO, "Manifest_Parent", "fd"), {}, 3, "none"},
		{manifest_issue(.Identity, "Corpus_Parent", "identity"), {}, 2, "none"},
		{manifest_issue(.Identity, "Manifest_Final", "held"), {}, 2, "none"},
		{manifest_issue(.Identity, "Manifest_Final", "named"), manifest_issue(.IO, "Close_Manifest", "fd"), 3, "none"},
		{manifest_issue(.Identity, "Corpus_Parent_Final", "stamp"), {}, 2, "none"},
		{manifest_issue(.Allocation, "Retained_Inventory", "stamps"), {}, 3, "none"},
		{manifest_issue(.Identity, "Retained_Inventory", "directory"), {}, 2, "none"},
		{manifest_issue(.IO, "Retained_Open_Trace", "open", 2), {}, 3, "manifest_entry"},
		{manifest_issue(.IO, "Retained_Inventory", "fdopendir"), manifest_issue(.IO, "Retained_Inventory", "fd"), 3, "none"},
		{manifest_issue(.IO, "Retained_Final_Inventory", "readdir"), manifest_issue(.IO, "Retained_Final_Inventory", "closedir"), 3, "none"},
		{manifest_issue(.IO, "Retained_Inventory", "stat", 2), {}, 3, "manifest_entry"},
		{manifest_issue(.Identity, "Retained_Final_Inventory", "inode", 2), {}, 2, "manifest_entry"},
	}
	for test in cases {
		wire: [4096]u8
		report := read_inventory_report(t, nil, {first = test.first, cleanup = test.cleanup},
			REPORT_TEST_REVISION, true, wire[:])
		defer json.destroy_value(report, context.allocator)
		root, ok := report.(json.Object)
		if !testing.expect(t, ok) {
			return
		}
		expect_inventory_report_refusal(t, root, test.exit)
		expect_inventory_report_issue(t, root["first"].(json.Object), test.first, test.first_scope)
		if test.cleanup != {} {
			expect_inventory_report_issue(t, root["cleanup"].(json.Object), test.cleanup, "none")
		}
	}
}

@(test)
approval_inventory_report_preserves_decoded_trace_metadata :: proc(t: ^testing.T) {
	// The decoder checks metadata before decoding the framed row.
	trace := `{"#meta":{"format":"ITF","status":"ok","source":"specs/desktopimageapproval.qnt",` +
		`"format-description":"https://apalache-mc.org/docs/adr/015adr-trace.html",` +
		`"description":"Created by Quint on Fri Jan 01 2027 06:48:09 GMT+0900 (Japan Standard Time)",` +
		`"timestamp":1798753689994},"vars":["audit","cursor","edge"],"states":[{}]}`
	cases := [?]struct {
		field, from, to: string,
		err: dd.Error,
	}{
		{"#meta.timestamp", "1798753689994", "1798753689993", .Bounds},
		{"#meta.format", `"ITF"`, `"Q"`, .Invalid},
		{"#meta.status", `"ok"`, `"fail"`, .Invalid},
		{"#meta.source", `"specs/desktopimageapproval.qnt"`, `"/private/trace-source\",\"accepted\":true"`, .Invalid},
		{"#meta.format-description", "adr-trace.html", "bad-trace.html", .Invalid},
		{"#meta.description", "06:48:09", "6:48:09", .Bounds},
	}
	order: [APPROVAL_DIRECTED_COUNT]Expected
	pin, pin_issue := inventory_pin(.Directed, order[:])
	if !testing.expect_value(t, pin_issue.err, dd.Error.None) {
		return
	}
	for test in cases {
		at := strings.index(trace, test.from)
		input: [1024]u8
		if !testing.expect(t, at >= 0 && len(trace) - len(test.from) + len(test.to) < len(input)) {
			continue
		}
		source := transmute([]u8)fmt.bprintf(input[:],
			"%s%s%s", trace[:at], test.to, trace[at + len(test.from):])
		entry := Entry{name = "test.itf.json", rows = 1, bytes = u64(len(source)), sha256 = dd.digest_bytes(source)}
		rows: [1]Row
		count, issue := decode_trace(source, entry, pin.limits, rows[:])
		testing.expect_value(t, count, 0)
		expected := Issue{test.err, "Trace_Envelope", test.field, -1, -1}
		if !testing.expect_value(t, issue, expected) {
			continue
		}
		// Attribute the decoder's Issue to its manifest entry as the walk does.
		issue.entry = 0
		expected.entry = 0
		wire: [4096]u8
		report := read_inventory_report(t, &pin, {first = issue}, REPORT_TEST_REVISION, true, wire[:])
		defer json.destroy_value(report, context.allocator)
		root, ok := report.(json.Object)
		if !testing.expect(t, ok) {
			return
		}
		expect_inventory_report_refusal(t, root, 2)
		expect_inventory_report_issue(t, root["first"].(json.Object), expected, "manifest_entry")
		testing.expect(t, !strings.contains(string(wire[:]), "/private"))
	}
}

@(test)
approval_inventory_report_refuses_unbound_matches :: proc(t: ^testing.T) {
	order: [APPROVAL_CONTINUATION_COUNT]Expected
	pin, issue := inventory_pin(.Continuation, order[:])
	if !testing.expect_value(t, issue.err, dd.Error.None) {
		return
	}
	forged_limits := pin
	forged_limits.limits.rows += 1
	forged_key := pin
	forged_key.key[0] ~= 1
	forged_order := pin
	other: [APPROVAL_CONTINUATION_COUNT]Expected
	copy(other[:], order[:])
	other[0].name = "/private/trace-name"
	forged_order.order = other[:]
	invalid_corpus := Pin{corpus = Corpus(100)}
	cases := [?]struct {
		pin: ^Pin,
		revision, pin_status, failure_stage: string,
	}{
		{nil, REPORT_TEST_REVISION, "missing", "Evidence_Pin"},
		{&invalid_corpus, REPORT_TEST_REVISION, "invalid", "Evidence_Pin"},
		{&forged_limits, REPORT_TEST_REVISION, "invalid", "Evidence_Pin"},
		{&forged_key, REPORT_TEST_REVISION, "invalid", "Evidence_Pin"},
		{&forged_order, REPORT_TEST_REVISION, "invalid", "Evidence_Pin"},
		{&pin, "", "bound", "Consumer_Revision"},
		{&pin, `0123456789abcdef0123456"/private/leaf1234`, "bound", "Consumer_Revision"},
		{&pin, "0123456789ABCDEF0123456789abcdef01234567", "bound", "Consumer_Revision"},
		{&pin, "0000000000000000000000000000000000000000", "bound", "Consumer_Revision"},
	}
	for test in cases {
		wire: [4096]u8
		report := read_inventory_report(t, test.pin, {matched = true}, test.revision, false, wire[:])
		defer json.destroy_value(report, context.allocator)
		root, ok := report.(json.Object)
		if !testing.expect(t, ok) {
			return
		}
		expect_inventory_report_refusal(t, root, 3)
		evidence := root["evidence"].(json.Object)
		testing.expect_value(t, evidence["pinStatus"].(json.String), test.pin_status)
		testing.expect_value(t, root["first"].(json.Object)["stage"].(json.String), test.failure_stage)
		if test.pin_status != "bound" {
			testing.expect(t, "corpus" in root && inventory_report_is_null(root["corpus"]))
			testing.expect(t, "key" in evidence && inventory_report_is_null(evidence["key"]))
			testing.expect(t, "manifestSha256" in evidence && inventory_report_is_null(evidence["manifestSha256"]))
			testing.expect_value(t, root["approved"].(json.Object)["rows"].(json.Integer), 0)
		} else {
			testing.expect(t, "revision" in evidence && inventory_report_is_null(evidence["revision"]))
		}
		testing.expect(t, !strings.contains(string(wire[:]), "/private"))
	}
}

@(test)
approval_inventory_report_redacts_rejected_input :: proc(t: ^testing.T) {
	caller := manifest_issue(.Pin, "Caller_Pin", `"/private/candidate"`, 2)
	cleanup := manifest_issue(.IO, "line\n/private/source", `", "accepted":true, "`)
	cases := [?]struct {
		result: Result,
		exit: json.Integer,
		stage, scope, field: string,
	}{
		{{first = caller}, 2, "Caller_Pin", "argument_after_program", "Unknown"},
		{{first = manifest_issue(.Invalid, "Trace_Envelope", "#meta.timestamp/private", 2)},
		 2, "Trace_Envelope", "manifest_entry", "Unknown"},
		{{first = manifest_issue(.IO, "Manifest_Final/private", "fd/private")},
		 3, "Unknown", "none", "Unknown"},
		{{first = cleanup}, 3, "Unknown", "none", "Unknown"},
		{{}, 3, "Result", "none", "matched"},
	}
	for test in cases {
		wire: [4096]u8
		report := read_inventory_report(t, nil, test.result, "", true, wire[:])
		defer json.destroy_value(report, context.allocator)
		root, ok := report.(json.Object)
		if !testing.expect(t, ok) {
			return
		}
		expect_inventory_report_refusal(t, root, test.exit)
		first := root["first"].(json.Object)
		testing.expect_value(t, first["stage"].(json.String), test.stage)
		testing.expect_value(t, first["indexScope"].(json.String), test.scope)
		testing.expect_value(t, first["field"].(json.String), test.field)
		if test.exit == 2 {
			testing.expect_value(t, first["index"].(json.Integer), 2)
		}
		testing.expect(t, !strings.contains(string(wire[:]), "/private"))
	}
	testing.expect(t, !inventory_write_report(-1, nil, {first = caller}, REPORT_TEST_REVISION))
}

@(private = "file")
expect_inventory_report_issue :: proc(t: ^testing.T, observed: json.Object, issue: Issue, scope: string) {
	testing.expect_value(t, observed["stage"].(json.String), issue.stage)
	testing.expect_value(t, observed["field"].(json.String), issue.field)
	testing.expect_value(t, observed["index"].(json.Integer), json.Integer(issue.entry))
	testing.expect_value(t, observed["indexScope"].(json.String), scope)
	testing.expect_value(t, observed["row"].(json.Integer), json.Integer(issue.row))
	error_name: [32]u8
	testing.expect_value(t, observed["error"].(json.String), fmt.bprintf(error_name[:], "%v", issue.err))
}

@(private = "file")
expect_inventory_report_refusal :: proc(t: ^testing.T, root: json.Object, exit: json.Integer) {
	testing.expect_value(t, root["accepted"].(json.Boolean), false)
	testing.expect_value(t, root["inventoryMatched"].(json.Boolean), false)
	testing.expect_value(t, root["exit"].(json.Integer), exit)
	validated := root["validated"].(json.Object)
	total_fields := [?]string{"entries", "rows", "manifestBytes", "traceBytes"}
	for key in total_fields {
		testing.expect_value(t, validated[key].(json.Integer), 0)
	}
}

@(private = "file")
read_inventory_report :: proc(t: ^testing.T, pin: ^Pin, result: Result, revision: string,
	expect_write: bool, wire: []u8,
) -> json.Value {
	fds: [2]posix.FD
	if !testing.expect_value(t, posix.pipe(&fds), posix.result.OK) {
		return nil
	}
	defer testing.expect_value(t, posix.close(fds[0]), posix.result.OK)
	// The entire bounded report fits in the private Darwin pipe before reading.
	written: bool
	{
		context.allocator = mem.nil_allocator()
		context.temp_allocator = mem.nil_allocator()
		written = inventory_write_report(fds[1], pin, result, revision)
	}
	testing.expect_value(t, written, expect_write)
	if !testing.expect_value(t, posix.close(fds[1]), posix.result.OK) {
		return nil
	}
	used := 0
	for used < len(wire) {
		remaining := wire[used:]
		read := posix.read(fds[0], raw_data(remaining), uint(len(remaining)))
		if read < 0 && posix.errno() == .EINTR {
			continue
		}
		if !testing.expect(t, read >= 0 && read <= len(remaining)) {
			return nil
		}
		if read == 0 {
			break
		}
		used += int(read)
	}
	if !testing.expect(t, used > 0 && used < len(wire) && wire[used-1] == '\n') {
		return nil
	}
	testing.expect(t, !strings.contains(string(wire[:used-1]), "\n"))
	report, err := json.parse(wire[:used], .JSON, true, context.allocator)
	testing.expect(t, err == nil)
	return report
}

@(private = "file")
inventory_report_is_null :: proc(value: json.Value) -> bool {
	_, is_null := value.(json.Null)
	return is_null
}
