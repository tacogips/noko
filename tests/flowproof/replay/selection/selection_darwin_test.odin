#+test
package selection

import "core:encoding/json"
import "core:testing"
import fp "../../../../odin/flowplan"

@(test)
selection_saved_rows_and_selector_matrix :: proc(t: ^testing.T) {
	c := Trace_Context{"saved selection matrix", 1, context.allocator}
	d: Driver
	defer fp.release(&d.plan)
	for row in native_rows {
		for input in ([4]Input{
			{op = "select", saved = row, location = "literal", coordinate = "saved", sequence = 1},
			{op = "select", saved = row, location = "native", coordinate = "foreign", sequence = 1},
			{op = "select", saved = row, location = "native", coordinate = "saved", sequence = 2},
			{op = "select", saved = row, location = "native", coordinate = "saved", sequence = 1},
		}) {
			if !testing.expect(t, apply(c, &d, input)) {return}
			selected := input.location == "native" && input.coordinate == "saved"
			p := d.state.preview
			legacy := row == DRAFT || row == COLLECT || row == RESUME
			testing.expectf(t, p.gmail == (selected && legacy) && p.service == (selected && is_service(row)) &&
				p.google == (selected && row == PROJECTS), "%v yielded %v", input, p)
			testing.expectf(t, d.state.lowered.operation == (row if input.location == "native" else ""),
				"%v yielded %v", input, d.state.lowered)
			testing.expect_value(t, p.sequence, input.sequence if selected else 0)
		}
		for selector in native_rows {
			expect_selector(t, c, &d, selector, "exact", "Ok", "Matched" if selector == row else "Mismatch")
		}
		expect_selector(t, c, &d, WRIKE_UPDATE, "exact", "Ok", "Mismatch")
		for variant in common_variants {
			if variant == "other_account" {
				expect_selector(t, c, &d, row, variant, "Ok", "Mismatch")
			} else {
				expect_selector(t, c, &d, row, variant, "Usage", "")
			}
		}
		if is_mutation(row) {
			for variant in approval_variants {
				if variant == "changed_confirmation" {
					expect_selector(t, c, &d, row, variant, "Ok", "Matched")
					testing.expect_value(t, d.state.observed.grant.confirmation, "changed")
				} else {
					expect_selector(t, c, &d, row, variant, "Usage", "")
				}
			}
		}
		for variant in selector_variants(row) {
			parse, matched := "Usage", ""
			switch variant {
			case "omit_wrike_reader", "other_read_path": parse, matched = "Ok", "Mismatch"
			case "other_reader_account": parse, matched = "Ok", "Matched" if row == UPDATE else "Mismatch"
			}
			expect_selector(t, c, &d, row, variant, parse, matched)
		}
	}
}

@(private)
expect_selector :: proc(t: ^testing.T, c: Trace_Context, d: ^Driver, selector, variant, parse, structural: string) {
	input := Input{op = "selector", saved = d.state.saved, selector = selector, variant = variant, sequence = 1}
	if !testing.expect(t, apply(c, d, input)) {return}
	out := d.state.observed
	testing.expectf(t, out.parseKind == parse && out.structural == structural && out.workerEntries == 0,
		"%v expected %s/%s, got %s/%s with %d workers", input, parse, structural, out.parseKind, out.structural, out.workerEntries)
}

@(test)
selection_worker_guard_rejects_each_missing_requirement :: proc(t: ^testing.T) {
	c := Trace_Context{"worker guard matrix", 1, context.allocator}
	d: Driver
	defer fp.release(&d.plan)
	for row in native_rows {
		if !is_service(row) {continue}
		if !testing.expect(t, apply(c, &d, {op = "select", saved = row, location = "native", coordinate = "saved", sequence = 1})) {return}
		for variant in guard_variants {
			input := Input{op = "guard", saved = row, selector = row, variant = variant, sequence = 1}
			if !testing.expect(t, apply(c, &d, input)) {return}
			out := d.state.observed
			testing.expectf(t, out.guardResult == ("Accepted" if variant == "exact" else "Refused") && out.workerEntries == 0,
				"%v yielded %v", input, out)
		}
		if row == SEND {
			if !testing.expect(t, apply(c, &d, {op = "guard", saved = row, selector = row, variant = "absent_productivity_binding", sequence = 1})) {return}
			testing.expect_value(t, d.state.observed.guardResult, "Refused")
		}
	}
}

@(test)
selection_scope_comparator_rejects_changed_observation :: proc(t: ^testing.T) {
	c := Trace_Context{"scope comparator control", 2, context.allocator}
	d: Driver
	defer fp.release(&d.plan)
	input := Input{op = "select", saved = SEND, location = "native", coordinate = "saved", sequence = 1}
	if !testing.expect(t, apply(c, &d, input)) {return}
	good :: `{"service":true,"gmail":false,"google":false,"stepId":"native","source":"saved-revision","instance":"compiled-instance","sequence":{"#bigint":"1"}}`
	v, err := json.parse(good, .JSON, true, context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer json.destroy_value(v, context.allocator)
	testing.expect(t, decode_record(c, "preview", v, d.state.preview, false))
	changed := d.state.preview
	changed.gmail = true
	testing.expect(t, !decode_record(c, "preview", v, changed, false))
	testing.expect(t, decode_record(c, "preview", v, d.state.preview, false))
}

@(test)
selection_itf_number_and_duplicate_key_validation :: proc(t: ^testing.T) {
	c := Trace_Context{"malformed ITF controls", 0, context.allocator}
	for text in ([]string{`0`, `{"#bigint":"00"}`, `{"#bigint":"-1"}`, `{"#bigint":"1e0"}`,
		`{"#bigint":"99999999999999999999999999"}`, `{"#bigint":"1","extra":false}`}) {
		v, err := json.parse(text, .JSON, true, context.allocator)
		if !testing.expect(t, err == nil) {return}
		defer json.destroy_value(v, context.allocator)
		_, ok := itf_integer(v)
		testing.expectf(t, !ok, "accepted invalid ITF number %s", text)
	}
	testing.expect(t, !check_bytes(c, transmute([]byte)string(`{"vars":[],"v\u0061rs":[]}`)))
}

@(test)
selection_catalog_binds_and_checks_committed_ticket :: proc(t: ^testing.T) {
	c := Trace_Context{"catalog fixture binding", 1, context.allocator}
	d: Driver
	defer fp.release(&d.plan)
	for fixture in ([?]struct{row, variant, binding, preparation: string, entries: int}{
		{WRIKE, "exact", "Accepted", "Prepared", 1},
		{UPDATE, "other_reader_account", "Refused", "", 0},
		{BATCH, "changed_file", "Refused", "", 0},
		{DRAFT, "exact", "Accepted", "Prepared", 1},
		{SEND, "changed_confirmation", "Refused", "", 0},
		{OCR, "not_fresh", "Accepted", "Refused", 0},
	}) {
		if !testing.expect(t, apply(c, &d, {op = "select", saved = fixture.row, location = "native", coordinate = "saved", sequence = 1})) {return}
		if !testing.expect(t, run_host_fixture(c, &d, {op = "host", saved = fixture.row, selector = fixture.row,
			variant = fixture.variant, sequence = 1}, resume_control = fixture.entries == 1)) {return}
		out := d.state.observed
		testing.expectf(t, out.parseKind == "Ok" && out.structural == "Matched" && out.binding == fixture.binding &&
			out.preparation == fixture.preparation && out.workerEntries == fixture.entries,
			"%s/%s yielded %v", fixture.row, fixture.variant, out)
	}
}


@(test)
selection_itf_compares_entire_initial_state :: proc(t: ^testing.T) {
	c := Trace_Context{"initial ITF control", -1, context.allocator}
	prefix :: `{"#meta":{"format":"ITF","source":"tests/flowproof/selection.qnt","status":"ok"},"vars":["draftBeforeSend","inp","lowered","observed","preview","previousExact","saved"],"states":[{"#meta":{"index":0},"draftBeforeSend":false,
"inp":{"coordinate":"","location":"","op":"init","saved":"","selector":"","sequence":{"#bigint":"0"},"variant":""},
"lowered":{"account":"","arm":"None","operation":"","tag":"Invalid"},
"observed":{"anchoredBeforeSample":false,"binding":"","budgetMs":{"#bigint":"0"},
"dispatch":{"activePresent":false,"cancelPresent":false,"deadlinePresent":false,"inode":{"#bigint":"0"},"item":{"#bigint":"0"},"livePresent":false,"policyPresent":false,"previewValid":false,"productivityBound":false,"runId":{"#bigint":"0"},"serial":{"#bigint":"0"},"serviceOnly":false,"startedPresent":false,"wave":{"#bigint":"0"}},
"grant":{"account":"","approvalId":"","arm":"None","bucketRight":"","confirmation":"","listRight":"","objectRight":"","operation":"","payment":"","readPath":"","readerAccount":"","readerRight":"","storageAccount":""},"guardResult":"","parseKind":"","preparation":"","remainingMs":{"#bigint":"0"},"structural":"","workerEntries":{"#bigint":"0"}},
"preview":{"gmail":false,"google":false,"instance":"","sequence":{"#bigint":"0"},"service":false,"source":"","stepId":""},`
	suffix :: `,"saved":""}]}`
	trace :: prefix + `"previousExact":false` + suffix
	changed :: prefix + `"previousExact":true` + suffix
	testing.expect(t, check_bytes(c, transmute([]byte)string(trace)))
	testing.expect(t, !check_bytes(c, transmute([]byte)string(changed)))
}
