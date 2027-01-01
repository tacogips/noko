#+test
package x

import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"
import soc "../soceffects"
import "spec"

@(private)
Posts_Coverage_Case :: struct {
	name, arguments, target, selected: string,
	code: int,
	category: soc.Category,
	pages: u32,
	items: u64,
	errors: int,
}

@(private)
posts_coverage_cases :: proc() -> [12]Posts_Coverage_Case {
	pair :: `{"ids":["42","43"]}`
	single :: `{"ids":["42"]}`
	reversed :: `{"ids":["43","42"]}`
	// Length-prefixed domain, operation 2 (u64 LE), then each requested ID in order.
	pair_target :: "sha256:5b0a9e9ab6b109b945b33062ff14859156b257b381dba952c0a27fea51581d53"
	single_target :: "sha256:ed70a27f705ca983024ed7b62283b91276079aaa389dc5cc599917065fa9e1f5"
	reversed_target :: "sha256:d04ae129717d1356592c2a92c2f01af21568a1913359aec182304cc8f894f4f5"
	both :: `[{"id":"42"},{"id":"43"}]`
	first :: `[{"id":"42"}]`
	second :: `[{"id":"43"}]`
	return {
		{"full", pair, pair_target, both, 0, .Complete, 1, 2, 0},
		{"singleton", single, single_target, first, 0, .Complete, 1, 1, 0},
		{"historical-clean-omission", pair, pair_target, first, 1, .Partial, 1, 1, 0},
		{"only-second", pair, pair_target, second, 1, .Partial, 1, 1, 0},
		{"reversed-request", reversed, reversed_target, first, 1, .Partial, 1, 1, 0},
		{"omission-with-error", pair, pair_target, first, 1, .Partial, 1, 1, 1},
		{"full-with-error", pair, pair_target, both, 1, .Partial, 1, 2, 1},
		{"duplicate-id", pair, pair_target, "", 1, .Partial, 0, 0, 0},
		{"foreign-id", pair, pair_target, "", 1, .Partial, 0, 0, 0},
		{"malformed-json", pair, pair_target, "", 1, .Partial, 0, 0, 0},
		{"nonobject-root", pair, pair_target, "", 1, .Partial, 0, 0, 0},
		{"nonarray-data", pair, pair_target, "", 1, .Partial, 0, 0, 0},
	}
}

@(private)
posts_coverage_output :: proc(t: ^testing.T, out: []u8, n: int, expected: string, lane: string) {
	if testing.expect_value(t, n, len(expected), value_expr = lane) {
		testing.expect_value(t, string(out[:n]), expected, value_expr = lane)
	}
}

@(private)
posts_coverage_reader_page :: proc(t: ^testing.T, f: ^Execution_Test, cmd: Command,
                                    row: Posts_Coverage_Case, a: mem.Allocator) {
	op: Operation
	defer operation_close(&op)
	if !testing.expect_value(t, reader_init(&op, &f.env, cmd, a), .Complete) {return}
	if !testing.expect(t, reader_take_lease(&op)) {return}
	budget := Reader_Budget{1, u64(spec.MAX_JSON_BYTES)}
	if !testing.expect_value(t, reader_prepare_wire(&op, &budget, "", .Ordinary), .Complete) {return}

	// Use the real Reader callbacks and pager to observe the accepted page.
	// The stack state is borrowed only for the synchronous read_pages call.
	state := Reader_Exchange{op = &op, a = a, cursor_limit = spec.MAX_CURSOR_BYTES}
	ctx := effects_context(&op)
	ctx.user, ctx.live, ctx.authorize = &state, reader_exchange_live, reader_exchange_authorize
	ctx.wall_seconds, ctx.fault = reader_exchange_wall, reader_exchange_fault
	before := f.writes
	page, items := soc.read_pages(&ctx, op.main_access, "", {1, op.wire.limits.body, 100, spec.MAX_CURSOR_BYTES},
		reader_exchange_build, reader_exchange_decode, a)
	testing.expect_value(t, f.writes - before, 1)
	testing.expect(t, state.received_bytes > 0, "reader exchange received response bytes")
	testing.expect_value(t, page.category, row.category)
	testing.expect_value(t, page.confirmed, row.pages)
	testing.expect_value(t, items, row.items)
	testing.expect_value(t, state.category, row.category)
	testing.expect_value(t, len(state.report.rows), int(row.items))
	testing.expect_value(t, state.report.partial, row.pages == 1 && row.category == .Partial)
	testing.expect_value(t, len(state.report.errors), row.errors)
	for problem in state.report.errors {
		resource, has_resource := member_kind(problem, "resource_id", .String)
		title, has_title := member_kind(problem, "title", .String)
		testing.expect(t, has_resource && resource.text == "43" && has_title && title.text == "Not Found")
	}
	testing.expect(t, !page.durable && page.poll_after == 0 && page.continuation_len == 0)
}

@(private)
posts_coverage_tls :: proc(t: ^testing.T, f: ^Execution_Test, root: File_Root, a: mem.Allocator) {
	name, found := os.lookup_env_alloc("NOKO_X_POSTS_COVERAGE_ROW", a)
	if !testing.expect(t, found, "posts-decoder-coverage fixture row required") {return}
	row: Posts_Coverage_Case
	for candidate in posts_coverage_cases() {
		if candidate.name == name {row = candidate; break}
	}
	if !testing.expect(t, row.name != "", "unknown posts coverage row") {return}
	cmd, parsed := parse({"posts", "--account", "xr", "--grant", "posts", "--arguments",
		row.arguments, "--select", "id"}, a)
	if !testing.expect(t, parsed && cmd.operands.projection.fields == nil) {return}
	if !testing.expect(t, execution_test_login(f, "xr", "9", .X_Reader, {right_of(.posts)}, {row.target})) {return}

	expected := ""
	if row.pages == 1 {
		count := "2" if row.items == 2 else "1"
		complete := "true" if row.category == .Complete else "false"
		err: mem.Allocator_Error
		expected, err = strings.concatenate({`{"posts":`, row.selected, `,"pageInfo":{"resultCount":`, count,
			`,"nextToken":null,"previousToken":null,"newestId":null,"oldestId":null},"complete":`, complete, "}"}, a)
		if !testing.expect(t, err == nil) {return}
	}

	flat_out, reader_out: [4096]u8
	before := f.writes
	code, flat := execute(&f.env, cmd, flat_out[:], a)
	testing.expect_value(t, f.writes - before, 1)
	testing.expect_value(t, code, row.code)
	testing.expect_value(t, flat.category, row.category)
	testing.expect_value(t, flat.confirmed, row.pages)
	testing.expect(t, !flat.durable && flat.poll_after == 0 && flat.continuation_len == 0)
	posts_coverage_output(t, flat_out[:], flat.written, expected, "flat execute output")
	if row.name == "historical-clean-omission" {
		// e70b2738 required exit 0 and Complete on this exact clean one-row reply.
		testing.expect(t, !(code == 0 && flat.category == .Complete), "historical Complete predicate")
	}

	before = f.writes
	reader_code, reader := reader_execute(&f.env, cmd, .Fail, reader_out[:], a)
	testing.expect_value(t, f.writes - before, 1)
	testing.expect_value(t, reader_code, row.code)
	testing.expect_value(t, reader.category, row.category)
	testing.expect_value(t, reader.confirmed, u32(0))
	testing.expect(t, !reader.durable && reader.poll_after == 0 && reader.continuation_len == 0)
	posts_coverage_output(t, reader_out[:], reader.written, expected, "reader execute output")

	posts_coverage_reader_page(t, f, cmd, row, a)
	dir, opened := os.open(root.path, os.O_RDONLY)
	if !testing.expect(t, opened == nil) {return}
	defer testing.expect(t, os.close(dir) == nil)
	files, read := os.read_dir(dir, -1, a)
	if !testing.expect(t, read == nil) {return}
	defer os.file_info_slice_delete(files, a)
	testing.expect_value(t, len(files), 2)
	for file in files {
		testing.expect(t, file.name == "x-journal-key" || file.name == "credentials", file.name)
	}
}

when #config(NOKO_X_EXECUTION_TLS_TEST, false) {
	@(test)
	x_execution_tls_posts_decoder_coverage :: proc(t: ^testing.T) {execution_tls(t, posts_coverage_tls)}
}
