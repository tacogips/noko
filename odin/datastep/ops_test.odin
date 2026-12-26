#+test
package datastep

import "core:strings"
import "core:testing"

// Expected texts are written by hand or taken from the Rust tests named in the
// design. None of them is copied from this package's output.

@(private="file")
run :: proc(op: Op, config, input: string, join: Maybe(Join_Source) = nil, limits := Limits{}) -> (string, Reason) {
	out := make([]u8, 1 << 20, context.temp_allocator)
	budget := limits
	if budget == (Limits{}) {budget = default_limits()}
	n, reason := evaluate_with({op = op, config = config, input = input, join = join}, out, context.allocator, budget)
	return string(out[:n]), reason
}

@(private="file")
expect_text :: proc(t: ^testing.T, op: Op, config, input, want: string, loc := #caller_location) {
	got, reason := run(op, config, input)
	testing.expect_value(t, reason, Reason.None, loc = loc)
	testing.expect_value(t, got, want, loc = loc)
}

@(private="file")
expect_reason :: proc(t: ^testing.T, op: Op, config, input: string, want: Reason, loc := #caller_location) {
	got, reason := run(op, config, input)
	testing.expect_value(t, reason, want, loc = loc)
	testing.expect_value(t, got, "", loc = loc)
}

@(test)
templates_insert_once_and_refuse_other_syntax :: proc(t: ^testing.T) {
	expect_text(t, .Compose, `{"payload":{"v":"{{x}}"}}`, `{"x":1}`, `{"v":1}`)
	expect_text(t, .Compose, `{"payload":{"v":"{{input.x.y}}"}}`, `{"x":{"y":"z"}}`, `{"v":"z"}`)
	expect_text(t, .Compose, `{"payload":{"v":"  {{ x }}  "}}`, `{"x":true}`, `{"v":true}`)
	for bad in ([?]string{`a{{x}}`, `{{x}}{{y}}`, `{{}}`, `{{x..y}}`}) {
		config := strings.concatenate({`{"payload":{"v":"`, bad, `"}}`}, context.temp_allocator)
		expect_reason(t, .Compose, config, `{"x":1,"y":2}`, .Template)
	}
	expect_reason(t, .Compose, `{"payload":{"v":"{{list.0}}"}}`, `{"list":[1]}`, .Missing)
	expect_reason(t, .Compose, `{"payload":{"v":"{{gone}}"}}`, `{}`, .Missing)
	// Text from the input is never read as a template.
	expect_text(t, .Compose, `{"payload":{"m":"{{input.m}}"}}`, `{"m":"{{secret}}","secret":"exposed"}`, `{"m":"{{secret}}"}`)
	// Unlike Rust, a whole input keeps the members named upstream and runtime.
	expect_text(t, .Compose, `{"payload":"{{input}}"}`, `{"upstream":2,"runtime":3}`, `{"runtime":3,"upstream":2}`)
}

@(test)
compose_sorts_members_and_keeps_number_spelling :: proc(t: ^testing.T) {
	expect_text(t, .Compose, `{"payload":{"b":1,"a":2}}`, `null`, `{"a":2,"b":1}`)
	expect_text(t, .Compose, `{"payload":{"n":1.50,"e":1E+2}}`, `null`, `{"e":1E+2,"n":1.50}`)
	schema := `{"payload":{"n":2},"jsonSchema":{"type":"object","required":["n"],"properties":{"n":{"type":"integer"}}}}`
	expect_text(t, .Compose, schema, `null`, `{"n":2}`)
	expect_reason(t, .Compose, `{"payload":{},"jsonSchema":{"type":"object","required":["n"]}}`, `null`, .Schema)
	expect_reason(t, .Compose, `{"payload":{},"jsonSchema":{"not":{}}}`, `null`, .Schema)
	expect_reason(t, .Compose, `{"payload":[1]}`, `null`, .Shape)
	expect_reason(t, .Compose, `{"payload":{},"extra":1}`, `null`, .Config)
	expect_reason(t, .Compose, `{"payload":{}}`, `{`, .Input)
	expect_reason(t, .Compose, `{"payload":{}}`, `{"a":1,"a":2}`, .Input)
}

@(test)
text_input_becomes_one_string :: proc(t: ^testing.T) {
	out := make([]u8, 64, context.temp_allocator)
	n, reason := evaluate({op = .Compose, config = `{"payload":{"v":"{{input}}"}}`, input = "a \"b\"\n", input_as = .Text}, out, context.allocator)
	testing.expect_value(t, reason, Reason.None)
	testing.expect_value(t, string(out[:n]), `{"v":"a \"b\"\n"}`)
}

@(test)
batch_plan_counts_brackets_and_commas :: proc(t: ^testing.T) {
	ends: [4]int
	// "[1,2]" is five bytes.
	n, ok := batch_plan({1, 1, 1}, 3, 5, ends[:])
	testing.expect(t, ok && n == 2 && ends[0] == 2 && ends[1] == 3)
	// The second item's comma must remain charged when considering the third.
	n, ok = batch_plan({1, 1, 1}, 3, 6, ends[:])
	testing.expect(t, ok && n == 2 && ends[0] == 2 && ends[1] == 3)
	n, ok = batch_plan({1, 1, 1}, 3, 4, ends[:])
	testing.expect(t, ok && n == 3 && ends[0] == 1 && ends[1] == 2 && ends[2] == 3)
	_, ok = batch_plan({4}, 1, 5, ends[:])
	testing.expect(t, !ok)
	n, ok = batch_plan({}, 1, 2, ends[:])
	testing.expect(t, ok && n == 0)
	_, ok = batch_plan({1, 1}, 1, 9, ends[:1])
	testing.expect(t, !ok)
}

@(test)
batch_vectors :: proc(t: ^testing.T) {
	expect_text(t, .Batch, `{"items":[1,2,3],"size":3,"maxBatchBytes":5}`, `null`,
		`{"batchCount":2,"itemCount":3,"items":[[1,2],[3]]}`)
	expect_text(t, .Batch, `{"items":[1,2,3],"size":3,"maxBatchBytes":4}`, `null`,
		`{"batchCount":3,"itemCount":3,"items":[[1],[2],[3]]}`)
	expect_text(t, .Batch, `{"items":[{"id":"a"},{"id":"b"},{"id":"c"}],"size":2,"uniqueBy":"id","context":{"request":1}}`, `null`,
		`{"batchCount":2,"context":{"request":1},"itemCount":3,"items":[[{"id":"a"},{"id":"b"}],[{"id":"c"}]]}`)
	expect_text(t, .Batch, `{"items":[],"bindItems":true,"uniqueBy":"id"}`, `null`,
		`{"batchCount":0,"itemCount":0,"items":[],"receipt":{"batchDigests":[],"context":null,"identityKey":"id","version":1}}`)
	expect_text(t, .Batch, `{"items":[{"id":"a"}],"bindItems":true,"uniqueBy":"id"}`, `null`,
		`{"batchCount":1,"itemCount":1,"items":[[{"id":"a"}]],"receipt":{"batchDigests":["3f2d3382920cf76f6c108c87a501b0c6742601774c5db8bd3d71732299a9d852"],"context":null,"identityKey":"id","version":1}}`)
	expect_reason(t, .Batch, `{"items":[1],"maxBatchBytes":2}`, `null`, .Limit)
	expect_reason(t, .Batch, `{"items":[{"id":"x"},{"id":"x"}],"uniqueBy":"id"}`, `null`, .Identity)
	expect_reason(t, .Batch, `{"items":[{"id":""}],"uniqueBy":"id"}`, `null`, .Identity)
	expect_reason(t, .Batch, `{"items":[],"minItems":1}`, `null`, .Limit)
	expect_reason(t, .Batch, `{"items":[],"size":0}`, `null`, .Config)
	expect_reason(t, .Batch, `{"items":[],"size":1.0}`, `null`, .Config)
	expect_reason(t, .Batch, `{"items":[],"bindItems":true}`, `null`, .Config)
	expect_reason(t, .Batch, `{"items":[],"jsonSchema":{"type":"object","required":["missing"]}}`, `null`, .Schema)
	expect_reason(t, .Batch, `{"items":[{"id":"a","x":1.5}],"bindItems":true,"uniqueBy":"id"}`, `null`, .Shape)
	expect_reason(t, .Batch, `{"items":[{"id":"a","x":-0}],"bindItems":true,"uniqueBy":"id"}`, `null`, .Shape)
}

@(test)
canonical_bytes_sort_and_escape :: proc(t: ^testing.T) {
	expect_text(t, .Compose, `{"payload":{"\u00e9":"\u0001\n\"\\","a":1}}`, `null`,
		"{\"a\":1,\"\u00e9\":\"\\u0001\\n\\\"\\\\\"}")
}

@(test)
transform_chain_keeps_application_data_literal :: proc(t: ^testing.T) {
	config := `{"input":"{{input.items}}","steps":[{"filter":{"path":"/active","equals":true}},{"map":{"id":"/id","text":"/text","missing":{"path":"/missing","default":"fallback"}}},{"unique":"/id"},{"take":2}],"jsonSchema":{"type":"object","required":["value"]}}`
	input := `{"items":[{"active":false,"id":0,"text":"excluded"},{"active":true,"id":1,"text":"{{input.secret}}"},{"active":true,"id":1,"text":"duplicate"},{"active":true,"id":2,"text":"second"},{"active":true,"id":3,"text":"third"}],"secret":"unsafe"}`
	expect_text(t, .Transform, config, input,
		`{"value":[{"id":1,"missing":"fallback","text":"{{input.secret}}"},{"id":2,"missing":"fallback","text":"second"}]}`)
}

@(test)
transform_projection_missing_null_and_nested :: proc(t: ^testing.T) {
	config := `{"input":{"nested":{"a":1},"null":null,"empty":[],"by":{"one":{"v":2}}},"steps":[{"project":{"a":{"from":"/nested","fields":{"x":"/a","missing":"/x"}},"n":"/null","absent":"/absent","has":{"nonEmpty":"/empty"},"mapped":{"from":"/by","mapValues":{"v":"/v"}}}}]}`
	expect_text(t, .Transform, config, `{}`, `{"value":{"a":{"x":1},"has":false,"mapped":{"one":{"v":2}},"n":null}}`)
}

@(test)
transform_refuses_bad_programs :: proc(t: ^testing.T) {
	expect_reason(t, .Transform, `{"input":{},"steps":[{"pick":"/missing/~2"}]}`, `{}`, .Pointer)
	expect_reason(t, .Transform, `{"input":{},"steps":[{"pick":"/missing"}]}`, `{}`, .Missing)
	expect_reason(t, .Transform, `{"input":{},"steps":[{"project":{"a":{"from":"/x","fields":{},"extra":1}}}]}`, `{}`, .Config)
	expect_reason(t, .Transform, `{"input":[],"steps":[{"take":10001}]}`, `{}`, .Config)
	expect_reason(t, .Transform, `{"input":{},"steps":[],"jsonSchema":{"type":"object","required":["missing"]}}`, `{}`, .Schema)
	many := strings.repeat(`{"take":1},`, 32, context.temp_allocator)
	config := strings.concatenate({`{"input":[],"steps":[`, many, `{"take":1}]}`}, context.temp_allocator)
	expect_reason(t, .Transform, config, `{}`, .Config)
}

@(test)
transform_numbers_compare_exactly :: proc(t: ^testing.T) {
	expect_text(t, .Transform, `{"input":[{"k":1.0},{"k":2}],"steps":[{"filter":{"path":"/k","equals":1}}]}`, `{}`,
		`{"value":[{"k":1.0}]}`)
	expect_text(t, .Transform, `{"input":[{"k":1.0,"id":"first"},{"k":1,"id":"duplicate"},{"k":9007199254740993,"id":"large"},{"k":9007199254740992,"id":"other"}],"steps":[{"unique":"/k"}]}`, `{}`,
		`{"value":[{"id":"first","k":1.0},{"id":"large","k":9007199254740993},{"id":"other","k":9007199254740992}]}`)
	expect_text(t, .Transform, `{"input":[{"k":9007199254740993},{"k":9007199254740992}],"steps":[{"filter":{"path":"/k","equals":9007199254740993}}]}`, `{}`,
		`{"value":[{"k":9007199254740993}]}`)
	expect_reason(t, .Transform, `{"input":[{"k":1.5}],"steps":[{"unique":"/k"}]}`, `{}`, .Shape)
}

@(test)
transform_matches_keys_and_strings_by_nfd :: proc(t: ^testing.T) {
	// The step path and value are decomposed, the data precomposed.
	expect_text(t, .Transform,
		`{"input":[{"caf\u00e9":{"\u00e9":["\u00e9"]},"id":1},{"caf\u00e9":{"\u00e9":["e"]},"id":2}],"steps":[{"filter":{"path":"/cafe\u0301","equals":{"e\u0301":["e\u0301"]}}}]}`,
		`{}`, "{\"value\":[{\"caf\u00e9\":{\"\u00e9\":[\"\u00e9\"]},\"id\":1}]}")
	expect_text(t, .Transform,
		`{"input":[{"k":"\u00e9","id":1},{"k":"e\u0301","id":2},{"k":"e","id":3}],"steps":[{"unique":"/k"}]}`,
		`{}`, "{\"value\":[{\"id\":1,\"k\":\"\u00e9\"},{\"id\":3,\"k\":\"e\"}]}")
	// Output keeps each row's own spelling and byte order.
	expect_text(t, .Transform,
		`{"input":[{"k":{"\u00e9":[{"\u00f1":"\u00e9"}],"same":1},"id":"first"},{"k":{"\u00e9":[{"\u00f1":"\u00e9"}],"same":2},"id":"different"},{"k":{"e\u0301":[{"n\u0303":"e\u0301"}],"same":1},"id":"equivalent"}],"steps":[{"filter":{"path":"/k","equals":{"e\u0301":[{"n\u0303":"e\u0301"}],"same":1}}}]}`,
		`{}`,
		"{\"value\":[{\"id\":\"first\",\"k\":{\"same\":1,\"\u00e9\":[{\"\u00f1\":\"\u00e9\"}]}},{\"id\":\"equivalent\",\"k\":{\"e\u0301\":[{\"n\u0303\":\"e\u0301\"}],\"same\":1}}]}")
}

@(test)
transform_refuses_canonically_equal_keys :: proc(t: ^testing.T) {
	for config in ([?]string{
		`{"input":[{"k":{"\u00e9":1,"e\u0301":1}}],"steps":[{"filter":{"path":"/k","equals":{"\u00e9":1,"x":1}}}]}`,
		`{"input":[{"k":{"\u00e9":1,"x":1}}],"steps":[{"filter":{"path":"/k","equals":{"\u00e9":1,"e\u0301":1}}}]}`,
		`{"input":[{"k":{"outer":[{"\u00e9":1,"e\u0301":1}]}}],"steps":[{"take":0}]}`,
	}) {
		expect_reason(t, .Transform, config, `{}`, .Input)
	}
}

// The three Rust vectors whose inputs exceed a step input run with smaller budgets.
@(test)
transform_budgets_bound_amplification_and_comparisons :: proc(t: ^testing.T) {
	blob := strings.repeat("x", 300, context.temp_allocator)
	config := strings.concatenate({`{"input":[{"blob":"`, blob, `"}],"steps":[{"map":{"a":"/blob","b":"/blob","c":"/blob"}}]}`}, context.temp_allocator)
	small := default_limits()
	small.transform_bytes = 700
	_, reason := run(.Transform, config, `{}`, limits = small)
	testing.expect_value(t, reason, Reason.Limit)
	_, reason = run(.Transform, config, `{}`)
	testing.expect_value(t, reason, Reason.None)

	// Two copies of n bytes give a rows text of 2n+17 bytes.
	small = default_limits()
	small.transform_bytes, small.value_bytes = 1000, 900
	for row in ([?]struct {n: int, shrink: bool, want: Reason}{{490, true, .None}, {495, true, .Limit}, {490, false, .Limit}}) {
		text := strings.repeat("x", row.n, context.temp_allocator)
		tail := `,{"take":0}` if row.shrink else ""
		envelope := strings.concatenate({`{"input":[{"blob":"`, text, `"}],"steps":[{"map":{"a":"/blob","b":"/blob"}}`, tail, `]}`}, context.temp_allocator)
		got, r := run(.Transform, envelope, `{}`, limits = small)
		testing.expect_value(t, r, row.want)
		if row.want == .None {testing.expect_value(t, got, `{"value":[]}`)}
	}

	long := strings.repeat("x", 200, context.temp_allocator)
	item := strings.concatenate({`{"k":{"\u00e9":"`, long, `"}}`}, context.temp_allocator)
	rows := strings.concatenate({strings.repeat(strings.concatenate({item, ","}, context.temp_allocator), 29, context.temp_allocator), item}, context.temp_allocator)
	compare := strings.concatenate({`{"input":[`, rows, `],"steps":[{"filter":{"path":"/k","equals":{"e\u0301":"`, long, `"}}}]}`}, context.temp_allocator)
	// The ticks of the same rows without comparisons. 30 row comparisons cost more
	// than 100 further ticks, parsing the longer program far less.
	plain := strings.concatenate({`{"input":[`, rows, `],"steps":[{"take":30}]}`}, context.temp_allocator)
	w: Work
	work_begin(&w, context.allocator, {}, default_limits())
	_, pr := run_operation(&w, {op = .Transform, config = plain, input = `{}`})
	baseline := w.ticks
	work_end(&w)
	testing.expect_value(t, pr, Reason.None)
	small = default_limits()
	small.work = baseline + 100
	_, reason = run(.Transform, compare, `{}`, limits = small)
	testing.expect_value(t, reason, Reason.Limit)
	_, reason = run(.Transform, compare, `{}`)
	testing.expect_value(t, reason, Reason.None)
}

@(test)
select_is_stable_and_checks_excluded_rows :: proc(t: ^testing.T) {
	config := `{"items":[{"status":"yes","name":"b","i":1},{"status":"yes","name":"a","i":2},{"status":"yes","name":"a","i":3},{"status":"no","name":"z"}],"whereAll":[{"path":"/status","equals":"yes"}],"sortBy":[{"path":"/name"}],"limit":2}`
	expect_text(t, .Select, config, `{}`,
		`{"inputCount":4,"items":[{"i":2,"name":"a","status":"yes"},{"i":3,"name":"a","status":"yes"}],"matchedCount":3}`)
	expect_reason(t, .Select, `{"items":[{"status":"no"}],"whereAll":[{"path":"/status","equals":"yes"}],"sortBy":[{"path":"/name"}]}`, `{}`, .Missing)
	expect_reason(t, .Select, `{"items":[],"sortBy":[{"path":"/x","rank":["a","a"]}]}`, `{}`, .Config)
	expect_text(t, .Select, `{"items":[{"s":"z"},{"s":"b"},{"s":"a"}],"sortBy":[{"path":"/s","rank":["a","b"]}]}`, `{}`,
		`{"inputCount":3,"items":[{"s":"a"},{"s":"b"},{"s":"z"}],"matchedCount":3}`)
	expect_text(t, .Select, `{"items":[{"s":"b"},{}],"sortBy":[{"path":"/s","default":"a"}]}`, `{}`,
		`{"inputCount":2,"items":[{},{"s":"b"}],"matchedCount":2}`)
	expect_text(t, .Select, `{"items":[{"s":"a"},{"s":"b"}],"whereAll":[{"path":"/s","notIn":["a"]}]}`, `{}`,
		`{"inputCount":2,"items":[{"s":"b"}],"matchedCount":1}`)
}

@(test)
select_limits_and_byte_matching :: proc(t: ^testing.T) {
	expect_reason(t, .Select, `{"items":[],"whereAll":[{"path":"/x/~","equals":"a"}]}`, `{}`, .Pointer)
	many := strings.repeat(`{"path":"/x"},`, 16, context.temp_allocator)
	expect_reason(t, .Select, strings.concatenate({`{"items":[],"sortBy":[`, many, `{"path":"/x"}]}`}, context.temp_allocator), `{}`, .Config)
	expect_reason(t, .Select, `{"items":[{"x":null}],"sortBy":[{"path":"/x","default":"fallback"}]}`, `{}`, .Shape)
	expect_text(t, .Select, `{"items":[{"k":"\u00e9"},{"k":"e\u0301"}],"whereAll":[{"path":"/k","equals":"\u00e9"}]}`, `{}`,
		"{\"inputCount\":2,\"items\":[{\"k\":\"\u00e9\"}],\"matchedCount\":1}")
	expect_text(t, .Select, `{"items":[1,2],"limit":1.0}`, `{}`, `{"inputCount":2,"items":[1],"matchedCount":2}`)
	for limit in ([?]string{"1.5", "-1", "10001", "9223372036854775808"}) {
		config := strings.concatenate({`{"items":[],"limit":`, limit, `}`}, context.temp_allocator)
		expect_reason(t, .Select, config, `{}`, .Config)
	}
}

// The worked example of design section 3.
@(test)
select_design_example :: proc(t: ^testing.T) {
	expect_text(t, .Select,
		`{"items":"{{rows}}","whereAll":[{"path":"/s","equals":"open"}],"sortBy":[{"path":"/n"}],"limit":2}`,
		`{"rows":[{"s":"open","n":"b"},{"s":"open","n":"a"},{"s":"done","n":"c"}]}`,
		`{"inputCount":3,"items":[{"n":"a","s":"open"},{"n":"b","s":"open"}],"matchedCount":2}`)
}
