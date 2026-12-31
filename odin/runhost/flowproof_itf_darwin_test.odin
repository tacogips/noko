#+build darwin
#+test
package runhost

import "core:encoding/json"
import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:reflect"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:unicode/utf8"

@(private = "file")
FP_Model :: "tests/flowproof/selection.qnt"

@(private = "file")
FP_Trace_State :: struct {
	inp: FP_Input,
	saved: string,
	lowered: FP_Lowered,
	preview: FP_Preview,
	observed: FP_Observed,
	draftBeforeSend, previousExact: bool,
}

@(private = "file")
FP_Pair_Line_Limit :: 8*1024
@(private = "file")
FP_Pair_Row_Limit :: 61
@(private = "file")
FP_Pair_Trace_Count :: 104
@(private = "file")
FP_Pair_Row_Count :: 6118

@(private = "file")
FP_Pair_Header :: struct {
	version: int,
	runId, source, path: string,
	bytes: int,
	traceDigest: string,
	count: int,
}

@(private = "file")
FP_Pair_Row :: struct {index: int, actual: FP_Trace_State}

@(private = "file")
FP_Pair_Writer :: struct {
	fd: posix.FD,
	run_id: string,
	block: []u8,
	traces, rows: int,
}

@(private = "file")
fp_pair_fd :: proc(text: string) -> posix.FD {
	if len(text) == 0 {return -1}
	for digit in transmute([]u8)text {
		if digit < '0' || digit > '9' {return -1}
	}
	fd, ok := strconv.parse_u64(text, 10)
	if !ok || fd < 3 || fd > u64(max(i32)) {return -1}
	return posix.FD(fd)
}

@(private = "file")
fp_pair_run_id :: proc(text: string) -> bool {
	if len(text) != 64 {return false}
	for digit in transmute([]u8)text {
		if !(digit >= '0' && digit <= '9' || digit >= 'a' && digit <= 'f') {return false}
	}
	return true
}

// The JSON encoder uses the Odin field names and includes zero values. The
// fixed-capacity builder reserves one byte for LF and cannot grow.
@(private = "file")
fp_pair_line :: proc(dst: []u8, record: any) -> int {
	limit := min(len(dst), FP_Pair_Line_Limit)
	if limit <= 1 {return 0}
	builder := strings.builder_from_bytes(dst[:limit-1])
	if json.marshal_to_builder(&builder, record, {spec = .JSON}) != nil {return 0}
	n := strings.builder_len(builder)
	dst[n] = '\n'
	return n + 1
}

@(private = "file")
fp_pair_header :: proc(dst: []u8, run_id, path: string, data: []u8, count: int) -> int {
	digest := sha256(data)
	hex: [64]u8
	_ = hex_lower(hex[:], digest[:])
	return fp_pair_line(dst, FP_Pair_Header{
		version = 1, runId = run_id, source = FP_Model, path = path,
		bytes = len(data), traceDigest = string(hex[:]), count = count,
	})
}

@(private = "file")
fp_pair_write :: proc(fd: posix.FD, block: []u8) -> bool {
	for {
		n := posix.write(fd, raw_data(block), len(block))
		if n >= 0 || posix.errno() != .EINTR {return n == len(block)}
	}
}

@(private = "file")
fp_bigint :: proc(value: json.Value) -> (int, bool) {
	obj, typed := value.(json.Object)
	if !typed || len(obj) != 1 {return 0, false}
	s, present := obj["#bigint"].(string)
	if !present || len(s) == 0 || len(s) > 6 || len(s) > 1 && s[0] == '0' {return 0, false}
	for c in transmute([]u8)s {
		if c < '0' || c > '9' {return 0, false}
	}
	return strconv.parse_int(s, 10)
}

// Use the JSON object directly so omitted zero-valued fields, duplicate keys,
// wrong types, extra fields and noncanonical ITF integers cannot pass.
@(private = "file")
fp_compare :: proc(t: ^testing.T, label, path: string, want: json.Value, got: any) -> bool {
	switch actual in got {
	case string:
		expected, ok := want.(string)
		return testing.expectf(t, ok && expected == actual && utf8.valid_string(actual) &&
			strings.index_byte(actual, 0) < 0, "%s %s got %q want %v", label, path, actual, want)
	case bool:
		expected, ok := want.(bool)
		return testing.expectf(t, ok && expected == actual, "%s %s got %v want %v", label, path, actual, want)
	case int:
		expected, ok := fp_bigint(want)
		return testing.expectf(t, ok && expected == actual, "%s %s got %d want %v", label, path, actual, want)
	case:
		obj, ok := want.(json.Object)
		fields := reflect.struct_fields_zipped(got.id)
		if !testing.expectf(t, ok && len(fields) > 0 && len(obj) == len(fields),
			"%s %s object fields got %d want %d", label, path, len(obj), len(fields)) {return false}
		for field in fields {
			value, found := obj[field.name]
			subpath := fmt.tprintf("%s.%s", path, field.name)
			if !testing.expectf(t, found, "%s missing %s", label, subpath) ||
				!fp_compare(t, label, subpath, value, reflect.struct_field_value(got, field)) {return false}
		}
	}
	return true
}

@(private = "file")
fp_decode_input :: proc(t: ^testing.T, label: string, value: json.Value, inp: ^FP_Input) -> bool {
	obj, ok := value.(json.Object)
	if !testing.expectf(t, ok && len(obj) == 7, "%s inp fields", label) {return false}
	text_fields := [?]struct{name: string, dst: ^string}{
		{"op", &inp.op}, {"saved", &inp.saved}, {"location", &inp.location},
		{"coordinate", &inp.coordinate}, {"selector", &inp.selector}, {"variant", &inp.variant},
	}
	for field in text_fields {
		v, valid := obj[field.name].(string)
		if !testing.expectf(t, valid, "%s inp.%s %v", label, field.name, obj[field.name]) {return false}
		field.dst^ = v
	}
	seq, integer := fp_bigint(obj["sequence"])
	if !testing.expectf(t, integer, "%s inp.sequence %v", label, obj["sequence"]) {return false}
	inp.sequence = seq
	return true
}

@(private = "file")
fp_compare_state :: proc(t: ^testing.T, label: string, want: json.Object, got: FP_Trace_State) -> bool {
	fields := reflect.struct_fields_zipped(FP_Trace_State)
	if !testing.expectf(t, len(want) == len(fields)+1, "%s state object fields got %d want %d",
		label, len(want), len(fields)+1) {return false}
	for field in fields {
		value, found := want[field.name]
		if !testing.expectf(t, found, "%s missing %s", label, field.name) ||
			!fp_compare(t, label, field.name, value, reflect.struct_field_value(got, field)) {return false}
	}
	return true
}

@(private = "file")
fp_itf_text :: proc(value: json.Value) -> string {
	s, _ := value.(string)
	return s
}

@(private = "file")
fp_itf_rows :: proc(t: ^testing.T, path: string, doc: json.Value, count: int) -> (json.Array, bool) {
	root, object := doc.(json.Object)
	if !testing.expectf(t, object && len(root) == 3, "%s top-level fields", path) {return nil, false}
	meta, metadata := root["#meta"].(json.Object)
	timestamp, time_known := meta["timestamp"].(i64)
	rows, states := root["states"].(json.Array)
	vars, labels := root["vars"].(json.Array)
	// The scope handoff verifies the manifest, hashes and exact filenames.
	if !testing.expectf(t, metadata && len(meta) == 6 &&
		fp_itf_text(meta["format"]) == "ITF" && fp_itf_text(meta["source"]) == FP_Model &&
		fp_itf_text(meta["status"]) == "ok" && fp_itf_text(meta["format-description"]) == "https://apalache-mc.org/docs/adr/015adr-trace.html" &&
		strings.has_prefix(fp_itf_text(meta["description"]), "Created by Quint on ") && time_known && timestamp > 0,
		"%s #meta", path) {return nil, false}
	want_vars := [?]string{"draftBeforeSend", "inp", "lowered", "observed", "preview", "previousExact", "saved"}
	if !testing.expectf(t, labels && len(vars) == len(want_vars), "%s vars", path) {return nil, false}
	for name, i in want_vars {
		if !testing.expectf(t, fp_itf_text(vars[i]) == name, "%s vars[%d] want %q", path, i, name) {return nil, false}
	}
	return rows, testing.expectf(t, states && len(rows) == count, "%s states count got %d want %d", path, len(rows), count)
}

@(private = "file")
fp_itf_select :: proc(t: ^testing.T, label: string, inp: FP_Input, plan: ^Admitted, out: ^FP_Trace_State) -> bool {
	if !testing.expectf(t,
		inp.selector == "" && inp.variant == "" &&
		(inp.location == "native" && (inp.coordinate == "saved" && (inp.sequence == 1 || inp.sequence == 2) ||
			inp.coordinate == "foreign" && inp.sequence == 1) ||
		 inp.location == "literal" && inp.coordinate == "saved" && inp.sequence == 1),
		"%s select inp %v", label, inp) {return false}
	source, allocated := fp_source(inp.saved, "exact")
	if !testing.expectf(t, allocated, "%s select source %q", label, inp.saved) {return false}
	defer delete(source)
	admitted_release(plan)
	ad, diagnostic := admit_catalog_source(transmute([]u8)source, {}, false, true, context.allocator)
	plan^ = ad
	if !testing.expectf(t, diagnostic == "" && fp_source_identity(plan, source), "%s plan admission/identity %s", label, diagnostic) {return false}
	return fp_itf_inspect(t, label, inp, plan, out)
}

@(private = "file")
fp_itf_inspect :: proc(t: ^testing.T, label: string, inp: FP_Input, plan: ^Admitted, out: ^FP_Trace_State) -> bool {
	coord := Catalog_Coord{authority = {0 = 1}, id = inp.coordinate, sequence = i64(inp.sequence)}
	lowered, preview, _, _, _, valid := fp_preview(plan, coord, 1 if inp.location == "native" else 0)
	if !testing.expectf(t, valid, "%s selected native lowering", label) {return false}
	out.saved, out.lowered, out.preview = inp.saved, lowered, preview
	return true
}

@(private = "file")
fp_itf_probe :: proc(t: ^testing.T, label: string, inp: FP_Input, plan: ^Admitted, fd: posix.FD,
	args: ^FP_Argv, out: ^FP_Trace_State) -> bool {
	if !testing.expectf(t, inp.saved == out.saved && out.preview.sequence != 0 &&
		inp.sequence == out.preview.sequence && inp.location == "" && inp.coordinate == "" &&
		inp.variant != "" && (inp.op == "selector" || inp.selector == inp.saved),
		"%s probe inp %v", label, inp) {return false}
	coord := Catalog_Coord{authority = {0 = 1}, id = "saved", sequence = i64(inp.sequence)}
	_, _, pin, op, view, ready := fp_preview(plan, coord, 1)
	if !testing.expectf(t, ready, "%s probe preview", label) {return false}
	if inp.op == "guard" {
		return testing.expectf(t, fp_guard(inp, pin, op, view, &out.observed), "%s guard inp %v", label, inp)
	}
	domain := fp_selector_variant(inp.saved, inp.selector, inp.variant) if inp.op == "selector" else
		fp_host_variant(inp.saved, inp.variant, inp.sequence)
	if !testing.expectf(t, domain, "%s %s variant %q", label, inp.op, inp.variant) {return false}
	verb, snapshot, deadline := "resume", "", ""
	if inp.op == "host" {
		verb = "run"
		snapshot = fmt.tprintf("01000000000000000000000000000000/saved/%d", inp.sequence)
		deadline = "1" if inp.variant == "budget_one" else "600002" if inp.variant == "long_mail_budget" else "2"
	}
	// Selector projections borrow the caller's argv through the row comparison.
	if !testing.expectf(t, fp_args(args, inp.selector, inp.variant, "/private/flowproof-unused", snapshot, deadline),
		"%s selector inp %v", label, inp) {return false}
	req, parsed := parse_request(verb, args.items[:args.count])
	if !testing.expectf(t, fp_selector(req, parsed, plan, op, view, &out.observed), "%s private selector projection", label) {return false}
	if inp.op == "selector" {return true}
	if !testing.expectf(t, parsed == .Ok && out.observed.structural == "Matched" && (out.preview.service || inp.saved == FP_DRAFT),
		"%s binding prerequisites %v/%s", label, parsed, out.observed.structural) {return false}

	source, allocated := fp_source(inp.saved, inp.variant)
	if !testing.expectf(t, allocated, "%s host source", label) {return false}
	defer delete(source)
	if inp.variant != "changed_file" {return fp_prepare_probe(t, label, inp, plan, pin, pin, req, source, fd, &out.observed)}
	changed, diagnostic := admit_catalog_source(transmute([]u8)source, {}, false, true, context.allocator)
	defer admitted_release(&changed)
	if !testing.expectf(t, diagnostic == "" && fp_source_identity(&changed, source), "%s changed source admission/identity %s", label, diagnostic) {return false}
	_, _, changed_pin, _, _, changed_ready := fp_preview(&changed, coord, 1)
	if !testing.expectf(t, changed_ready && changed_pin.source != pin.source, "%s changed source preview", label) {return false}
	return fp_prepare_probe(t, label, inp, &changed, changed_pin, pin, req, source, fd, &out.observed)
}

@(private = "file")
fp_itf_row :: proc(t: ^testing.T, label: string, row: json.Value, index: int, plan: ^Admitted, fd: posix.FD,
	args: ^FP_Argv, state: ^FP_Trace_State, selection: ^FP_Input) -> bool {
	obj, typed := row.(json.Object)
	meta, indexed := obj["#meta"].(json.Object)
	i, integer := meta["index"].(i64)
	if !testing.expectf(t, typed && indexed && len(meta) == 1 && integer && i == i64(index),
		"%s #meta.index got %v", label, meta["index"]) {return false}
	inp: FP_Input
	if !fp_decode_input(t, label, obj["inp"], &inp) {return false}
	old := state^
	state.inp, state.observed, state.draftBeforeSend, state.previousExact = inp, FP_EMPTY_OBS, false, false
	switch inp.op {
	case "init":
		if !testing.expectf(t, index == 0 && inp == FP_Input{op = "init"}, "%s init inp %v", label, inp) {return false}
	case "status":
		if !testing.expectf(t, index > 0 && state.saved != "" && inp == FP_Input{op = "status", saved = state.saved},
			"%s status inp %v", label, inp) {return false}
		if !fp_itf_inspect(t, label, selection^, plan, state) {return false}
	case "select":
		if !testing.expectf(t, index > 0, "%s missing init", label) || !fp_itf_select(t, label, inp, plan, state) {return false}
		selection^ = inp
		state.draftBeforeSend = old.inp.op == "select" && old.saved == FP_DRAFT && old.preview.gmail &&
			state.saved == FP_SEND && state.preview.service && old.preview.sequence == state.preview.sequence
	case "selector", "guard", "host":
		if !fp_itf_probe(t, label, inp, plan, fd, args, state) {return false}
		state.draftBeforeSend = old.draftBeforeSend && old.inp.op == "select" && inp.op == "selector" &&
			inp.saved == FP_SEND && inp.selector == FP_DRAFT && inp.variant == "exact"
		consecutive := old.inp.saved == inp.saved && old.inp.op == inp.op && old.inp.variant == "exact"
		if consecutive {
			state.previousExact = (old.inp.selector == inp.selector && old.observed.structural == "Matched" &&
				inp.op == "selector" && (inp.saved == FP_UPDATE && inp.selector == FP_UPDATE && inp.variant == "wrong_reader_right" ||
				inp.saved == FP_OCR && inp.selector == FP_OCR && inp.variant == "duplicate_storage")) ||
				(old.observed.guardResult == "Accepted" && inp.op == "guard" && inp.variant == "nonzero_item")
		}
	case: return testing.expectf(t, false, "%s unknown inp.op %q", label, inp.op)
	}
	return fp_compare_state(t, label, obj, state^)
}

@(private = "file")
fp_itf_file :: proc(t: ^testing.T, dir, relative, witness: string, count: int, fd: posix.FD, writer: ^FP_Pair_Writer) -> bool {
	// Strings projected through fmt.tprintf only borrow this trace's arena.
	arena: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) {return false}
	defer virtual.arena_destroy(&arena)
	context.temp_allocator = virtual.arena_allocator(&arena)
	path := fmt.tprintf("%s/%s", dir, relative)
	info, stated := os.lstat(path, context.temp_allocator)
	if !testing.expectf(t, stated == nil && info.type == .Regular && 0 < info.size && info.size <= 1024*1024,
		"%s invalid trace file", path) {return false}
	bytes, read := os.read_entire_file(path, context.allocator)
	if !testing.expectf(t, read == nil, "%s read %v", path, read) {return false}
	defer delete(bytes)
	if !testing.expectf(t, len(bytes) == int(info.size) && utf8.valid_string(string(bytes)) && strings.index_byte(string(bytes), 0) < 0, "%s invalid UTF-8, NUL or changed size", path) {return false}
	value, err := json.parse(bytes, spec = .JSON, parse_integers = true, allocator = context.temp_allocator)
	if !testing.expectf(t, err == nil, "%s ITF decode %v", path, err) {return false}
	rows, ok := fp_itf_rows(t, path, value, count)
	if !ok {return false}
	if !testing.expectf(t, len(rows) > 0 && len(rows) <= FP_Pair_Row_Limit &&
		writer.traces < FP_Pair_Trace_Count && len(rows) <= FP_Pair_Row_Count - writer.rows,
		"%s private observation inventory limit", path) {return false}
	used := fp_pair_header(writer.block, writer.run_id, relative, bytes, len(rows))
	if !testing.expectf(t, used > 0, "%s encode private observation header", path) {return false}
	plan: Admitted
	defer admitted_release(&plan)
	state := FP_Trace_State{lowered = FP_EMPTY_LOWER, observed = FP_EMPTY_OBS}
	crossed_reader, refused_reader := false, false
	selection: FP_Input
	args: FP_Argv
	for row, i in rows {
		label := fmt.tprintf("%s step %d", path, i)
		if !fp_itf_row(t, label, row, i, &plan, fd, &args, &state, &selection) {return false}
		// Native projections may borrow the row's argv, plan or arena.
		n := fp_pair_line(writer.block[used:], FP_Pair_Row{index = i, actual = state})
		if !testing.expectf(t, n > 0, "%s encode private observation row", label) {return false}
		used += n
		if state.inp.variant == "wrong_reader_right" && state.previousExact {refused_reader = true}
		if state.inp.variant == "other_reader_account" && state.observed.structural == "Matched" {crossed_reader = true}
	}
	switch witness {
	case "scope":
		if !testing.expectf(t, state.draftBeforeSend && state.observed.structural == "Mismatch", "%s final scope witness", path) {return false}
	case "secondary":
		if !testing.expectf(t, refused_reader && crossed_reader && state.observed.binding == "Refused" &&
			state.observed.workerEntries == 0, "%s final secondary witness", path) {return false}
	case "ticket":
		if !testing.expectf(t, state.previousExact && state.observed.guardResult == "Refused", "%s final ticket witness", path) {return false}
	case "storage":
		if !testing.expectf(t, state.previousExact && state.observed.parseKind == "Usage", "%s final storage witness", path) {return false}
	case "":
	case: return testing.expectf(t, false, "%s unknown witness %q", path, witness)
	}
	if !testing.expectf(t, fp_pair_write(writer.fd, writer.block[:used]), "%s write private observation block", path) {return false}
	writer.traces += 1
	writer.rows += len(rows)
	return true
}

@(test)
flowproof_ocr_exact_rights :: proc(t: ^testing.T) {
	plan: Admitted
	defer admitted_release(&plan)
	state: FP_Trace_State
	args: FP_Argv
	if !fp_itf_select(t, FP_OCR, {op = "select", saved = FP_OCR, location = "native", coordinate = "saved", sequence = 1},
		&plan, &state) {return}
	for variant in ([?]string{"exact", "other_reader_account", "wrong_reader_right", "missing_storage", "wrong_storage", "duplicate_storage"}) {
		label := fmt.tprintf("%s %s", FP_OCR, variant)
		if !fp_itf_probe(t, label, {op = "selector", saved = FP_OCR, selector = FP_OCR, variant = variant, sequence = 1},
			&plan, -1, &args, &state) {return}
		want := FP_EMPTY_OBS
		want.parseKind = "Usage"
		if variant == "exact" || variant == "other_reader_account" {
			want.parseKind = "Ok"
			want.structural = "Matched" if variant == "exact" else "Mismatch"
			want.grant = {arm = "DocumentOCR", operation = FP_OCR, account = "saved", payment = "ocr-paid",
				readerAccount = "reader" if variant == "exact" else "other-reader", readerRight = "operations.get",
				storageAccount = "storage", bucketRight = "buckets.get", objectRight = "objects.get", listRight = "objects.list",
				approvalId = "approved", confirmation = "approved"}
		}
		if !testing.expectf(t, state.observed == want, "%s got %v want %v", label, state.observed, want) {return}
	}
}

@(test)
flowproof_gmail_scope_observation :: proc(t: ^testing.T) {
	for saved in ([?]string{FP_DRAFT, FP_SEND}) {
		plan: Admitted
		defer admitted_release(&plan)
		state: FP_Trace_State
		args: FP_Argv
		if !fp_itf_select(t, saved, {op = "select", saved = saved, location = "native", coordinate = "saved", sequence = 1},
			&plan, &state) {return}
		if !testing.expectf(t, state.preview.gmail == (saved == FP_DRAFT) && state.preview.service == (saved == FP_SEND) &&
			!state.preview.google, "%s preview class %v", saved, state.preview) {return}
		for selector in ([?]string{FP_DRAFT, FP_SEND}) {
			label := fmt.tprintf("%s with %s", saved, selector)
			if !fp_itf_probe(t, label, {op = "selector", saved = saved, selector = selector, variant = "exact", sequence = 1},
				&plan, -1, &args, &state) {return}
			want := FP_Observed{parseKind = "Ok", structural = "Matched" if saved == selector else "Mismatch",
				grant = {arm = "Gmail" if selector == FP_DRAFT else "Gmail_Action", operation = selector, account = "saved",
					payment = "Send" if selector == FP_SEND else "", approvalId = "approved", confirmation = "approved"}}
			if !testing.expectf(t, state.observed == want, "%s got %v want %v", label, state.observed, want) {return}
		}
	}
}

// Exercise the same encoder and descriptor write on a live preparation sample
// from the existing matrix. The JSON assertions use literal wire keys and types.
@(private = "file")
fp_pair_value_is :: proc(value: json.Value, want: $T) -> bool {
	got, ok := value.(T)
	return ok && got == want
}

@(private = "file")
fp_pair_writer_regression :: proc(t: ^testing.T, dir: posix.FD, state: FP_Trace_State) {
	run_id :: "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
	testing.expect(t, fp_pair_run_id(run_id) && !fp_pair_run_id(run_id[:63]) &&
		!fp_pair_run_id("A123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"))
	testing.expect_value(t, fp_pair_fd("3"), posix.FD(3))
	for invalid in ([?]string{"", "2", "-3", "+3", "3_0", "3x", "2147483648", "18446744073709551619"}) {
		testing.expect_value(t, fp_pair_fd(invalid), posix.FD(-1))
	}

	record := FP_Pair_Row{index = 2, actual = state}
	block: [2*FP_Pair_Line_Limit]u8
	trace_bytes := [?]u8{'a', 'b', 'c'}
	header := fp_pair_header(block[:], run_id, "named/scope_run.itf.json", trace_bytes[:], 4)
	want_header :: `{"version":1,"runId":"` + run_id + `","source":"tests/flowproof/selection.qnt","path":"named/scope_run.itf.json","bytes":3,"traceDigest":"ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad","count":4}` + "\n"
	if !testing.expect_value(t, string(block[:header]), want_header) {return}
	row := fp_pair_line(block[header:], record)
	if !testing.expect(t, row > 1 && block[header+row-1] == '\n' &&
		strings.index_byte(string(block[header:header+row-1]), '\n') == -1, "one framed observation row") {return}
	retry: [2*FP_Pair_Line_Limit]u8
	testing.expect(t, fp_pair_line(retry[:row-1], record) == 0, "reject a row without room for LF")
	oversized: [FP_Pair_Line_Limit]u8
	for &digit in oversized {digit = 'a'}
	testing.expect(t, fp_pair_line(retry[:], string(oversized[:])) == 0, "enforce the 8 KiB line limit")
	// Retry with the untouched record after the bounded encoding controls.
	n := fp_pair_line(retry[:], record)
	if !testing.expect(t, n == row && string(retry[:n]) == string(block[header:header+row]),
		"restore the exact observation row after encoding failures") {return}
	block_bytes := block[:header+row]
	testing.expect(t, !fp_pair_write(dir, block_bytes), "reject a descriptor that cannot write observations")
	sink := posix.openat(dir, "pair-wire-test", {.CREAT, .EXCL, .RDWR, .CLOEXEC}, {.IRUSR, .IWUSR})
	if !testing.expect(t, sink >= 3, "open private wire test file") {return}
	defer testing.expect_value(t, posix.close(sink), posix.result.OK)
	if !testing.expect(t, posix.unlinkat(dir, "pair-wire-test", {}) == .OK &&
		fp_pair_write(sink, block_bytes) && posix.fsync(sink) == .OK && posix.lseek(sink, 0, .SET) == 0,
		"write and rewind the anonymous observation file") {return}
	readback: [2*FP_Pair_Line_Limit]u8
	read := posix.read(sink, raw_data(readback[:]), len(readback))
	if !testing.expect(t, read == len(block_bytes) && string(readback[:read]) == string(block_bytes),
		"read exactly the complete block") {return}

	value, err := json.parse(readback[header:read-1], spec = .JSON, parse_integers = true)
	if !testing.expect(t, err == nil, "decode the native observation row") {return}
	defer json.destroy_value(value)
	envelope, _ := value.(json.Object)
	actual, _ := envelope["actual"].(json.Object)
	inp, _ := actual["inp"].(json.Object)
	observed, _ := actual["observed"].(json.Object)
	grant, _ := observed["grant"].(json.Object)
	dispatch, _ := observed["dispatch"].(json.Object)
	preview, _ := actual["preview"].(json.Object)
	testing.expect(t, len(envelope) == 2 && fp_pair_value_is(envelope["index"], i64(2)) && len(actual) == 7 &&
		len(inp) == 7 && fp_pair_value_is(inp["sequence"], i64(1)) && fp_pair_value_is(inp["variant"], "long_mail_budget") &&
		len(grant) == 13 && fp_pair_value_is(grant["arm"], "Gmail_Action") && fp_pair_value_is(grant["readerAccount"], "") &&
		len(dispatch) == 14 && fp_pair_value_is(dispatch["runId"], i64(0)) && fp_pair_value_is(dispatch["policyPresent"], false) &&
		fp_pair_value_is(preview["service"], true) && fp_pair_value_is(preview["gmail"], false) &&
		fp_pair_value_is(actual["draftBeforeSend"], false) && fp_pair_value_is(actual["previousExact"], false) &&
		fp_pair_value_is(observed["remainingMs"], i64(600002)) && fp_pair_value_is(observed["budgetMs"], i64(600000)) &&
		fp_pair_value_is(observed["workerEntries"], i64(1)) && fp_pair_value_is(observed["anchoredBeforeSample"], true),
		"native preparation observation preserves nested field spelling, zero values and JSON types")
}

@(test)
flowproof_preparation_matrix :: proc(t: ^testing.T) {
	tmp: [posix.PATH_MAX + 1]u8
	store := fp_store(t, &tmp)
	if store == "" {return}
	defer testing.expect(t, os.remove_all(store) == nil)
	fd := posix.open(cstring(&tmp[0]), {.DIRECTORY, .CLOEXEC, .NOFOLLOW})
	if !testing.expect(t, fd >= 0, "open private preparation directory") {return}
	defer testing.expect_value(t, posix.close(fd), posix.result.OK)

	for saved in ([?]string{FP_WR, FP_BATCH, FP_UPDATE, FP_OCR, FP_DRAFT, FP_SEND}) {
		for sequence in 1..=2 {
			plan: Admitted
			defer admitted_release(&plan)
			state: FP_Trace_State
			args: FP_Argv
			if !fp_itf_select(t, saved, {op = "select", saved = saved, location = "native", coordinate = "saved", sequence = sequence},
				&plan, &state) {return}
			for example in ([?]struct{variant, bind, prepare: string, left, budget, entries: int}{
				{"exact", "Accepted", "Prepared", 2, 1, 1},
				{"changed_confirmation", "Refused", "", 0, 0, 0},
				{"changed_file", "Refused", "", 0, 0, 0},
				{"other_reader_account", "Refused", "", 0, 0, 0},
				{"foreign_run", "Accepted", "Refused", 0, 0, 0},
				{"other_step", "Accepted", "Refused", 0, 0, 0},
				{"not_fresh", "Accepted", "Refused", 0, 0, 0},
				{"budget_one", "Accepted", "Refused", 1, 0, 0},
				{"long_mail_budget", "Accepted", "Prepared", 600002, 600000, 1},
			}) {
				if !fp_host_variant(saved, example.variant, sequence) {continue}
				label := fmt.tprintf("%s snapshot %d %s", saved, sequence, example.variant)
				inp := FP_Input{op = "host", saved = saved, selector = saved, variant = example.variant, sequence = sequence}
				if !fp_itf_probe(t, label, inp, &plan, fd, &args, &state) {return}
				seen := state.observed
				bind, prepare, left, budget, entries := example.bind, example.prepare, example.left, example.budget, example.entries
				if sequence == 2 {bind, prepare, left, budget, entries = "Refused", "", 0, 0, 0}
				if !testing.expectf(t, seen.binding == bind && seen.preparation == prepare && seen.remainingMs == left &&
					seen.budgetMs == budget && seen.workerEntries == entries && seen.anchoredBeforeSample == (left > 0),
					"%s binding/preparation/remaining/budget/entries/sampled = %s/%s/%d/%d/%d/%v", label,
					seen.binding, seen.preparation, seen.remainingMs, seen.budgetMs, seen.workerEntries, seen.anchoredBeforeSample) {return}
				if saved == FP_SEND && sequence == 1 && example.variant == "long_mail_budget" {
					state.inp = inp
					fp_pair_writer_regression(t, fd, state)
				}
			}
		}
	}
}

// The full selection corpus is created by verify:flowproof. Its runner
// registers this test explicitly and requires a completed result by name.
when #config(NOKO_FLOWPROOF_REPLAY, false) {
	@(test)
	flowproof_selection_itf :: proc(t: ^testing.T) {
		fd_env: [32]u8
		output := fp_pair_fd(os.get_env(fd_env[:], "FLOWPROOF_SELECTION_FD"))
		if !testing.expect(t, output >= 3, "FLOWPROOF_SELECTION_FD must be a decimal descriptor >= 3") {return}
		defer testing.expect_value(t, posix.close(output), posix.result.OK)
		run_env: [64]u8
		run_id := os.get_env(run_env[:], "FLOWPROOF_SELECTION_RUN_ID")
		if !testing.expect(t, fp_pair_run_id(run_id), "FLOWPROOF_SELECTION_RUN_ID must be lowercase SHA-256 hex") {return}
		info: posix.stat_t
		flags := posix.fcntl(output, .GETFL)
		access := transmute(posix.O_Flags)flags & posix.O_ACCMODE
		if !testing.expect(t, flags >= 0 && (access == {.RDWR} || access == {.WRONLY}) &&
			posix.fstat(output, &info) == .OK && posix.S_ISREG(info.st_mode) && info.st_size == 0 &&
			posix.lseek(output, 0, .CUR) == 0 && posix.fcntl(output, .SETFD, posix.FD_CLOEXEC) == 0,
			"FLOWPROOF_SELECTION_FD must be a fresh writable file at offset zero") {return}
		block, allocated := make([]u8, (FP_Pair_Row_Limit+1)*FP_Pair_Line_Limit)
		if !testing.expectf(t, allocated == nil, "allocate private observation block: %v", allocated) {return}
		defer delete(block)
		writer := FP_Pair_Writer{fd = output, run_id = run_id, block = block}
		fp_selection_corpus(t, &writer)
		if !testing.expectf(t, writer.traces == FP_Pair_Trace_Count && writer.rows == FP_Pair_Row_Count,
			"private observation inventory: %d traces, %d rows", writer.traces, writer.rows) {return}
		testing.expect_value(t, posix.fsync(output), posix.result.OK)
	}
}

@(private = "file")
fp_selection_corpus :: proc(t: ^testing.T, writer: ^FP_Pair_Writer) {
	env: [posix.PATH_MAX + 1]u8
	dir := os.get_env(env[:], "FLOWPROOF_SELECTION_DIR")
	if !testing.expect(t, dir != "" && strings.has_prefix(dir, "/"),
		"FLOWPROOF_SELECTION_DIR must name the absolute verified selection corpus") {return}
	tmp: [posix.PATH_MAX + 1]u8
	store := fp_store(t, &tmp)
	if store == "" {return}
	defer testing.expect(t, os.remove_all(store) == nil)
	fd := posix.open(cstring(&tmp[0]), {.DIRECTORY, .CLOEXEC, .NOFOLLOW})
	if !testing.expect(t, fd >= 0, "open private preparation directory") {return}
	defer testing.expect_value(t, posix.close(fd), posix.result.OK)

	for witness in ([?]struct{name: string, count: int}{{"scope", 4}, {"secondary", 6}, {"ticket", 4}, {"storage", 4}}) {
		relative := fmt.tprintf("named/%s_run.itf.json", witness.name)
		if !fp_itf_file(t, dir, relative, witness.name, witness.count, fd, writer) {return}
	}
	for i in 0..<100 {
		relative := fmt.tprintf("random/%d.itf.json", i)
		if !fp_itf_file(t, dir, relative, "", FP_Pair_Row_Limit, fd, writer) {return}
	}
}
