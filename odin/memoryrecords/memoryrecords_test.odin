#+test
package memoryrecords

import "core:mem"
import "core:strings"
import "core:testing"

@(private = "file")
expect_canonical :: proc(t: ^testing.T, src, want: string) {
	got, err := canonicalize(src)
	defer delete(got)
	testing.expectf(t, err == .None && got == want, "%q gave %q %v", src, got, err)
}

@(test)
canonical_form_sorts_keys_and_keeps_array_order :: proc(t: ^testing.T) {
	expect_canonical(t, ` { "z" : {"z":1,"a":2} , "a":[3,1,3] } `, `{"a":[3,1,3],"z":{"a":2,"z":1}}`)
	expect_canonical(t, `"\u00e9\/\u000a\u0001\ud83d\ude00"`, "\"é/\\n\\u0001😀\"")
	expect_canonical(t, `-0`, `0`)
	expect_canonical(t, `-9223372036854775808`, `-9223372036854775808`)
	expect_canonical(t, `9223372036854775807`, `9223372036854775807`)
	expect_canonical(t, `[null,true,false,{},[]]`, `[null,true,false,{},[]]`)
}

@(test)
strict_json_refuses_everything_else :: proc(t: ^testing.T) {
	bad := []string {
		"", " ", "1.5", "1e3", "01", "-", "9223372036854775808", "-9223372036854775809", "{}{}", "[1,]", "{\"a\":1,}",
		`{"a":1,"\u0061":2}`, `"\ud800"`, `"\udc00"`, `"\ud800\u0041"`, "\"\n\"", "\"open", "nul", "{a:1}", "\"\\x\"", "\xff",
	}
	for src in bad {
		got, err := canonicalize(src)
		testing.expectf(t, err == .Invalid, "%q gave %q %v", src, got, err)
		delete(got)
	}
}

@(test)
depth_value_and_byte_limits_are_exact :: proc(t: ^testing.T) {
	nested :: proc(depth: int) -> string {
		open := strings.repeat("[", depth)
		closing := strings.repeat("]", depth)
		defer delete(open)
		defer delete(closing)
		return strings.concatenate({open, closing})
	}
	at, above := nested(MAX_JSON_DEPTH), nested(MAX_JSON_DEPTH + 1)
	defer delete(at)
	defer delete(above)
	expect_canonical(t, at, at)
	_, deep := canonicalize(above)
	testing.expect_value(t, deep, Json_Error.Invalid)

	body := strings.repeat("x", MAX_JSON_BYTES - 2)
	defer delete(body)
	largest := strings.concatenate({"\"", body, "\""})
	defer delete(largest)
	expect_canonical(t, largest, largest)
	over := strings.concatenate({largest, " "})
	defer delete(over)
	_, long := canonicalize(over)
	testing.expect_value(t, long, Json_Error.Invalid)

	items := strings.repeat("0,", MAX_JSON_VALUES - 2)
	defer delete(items)
	full := strings.concatenate({"[", items, "0]"})
	defer delete(full)
	expect_canonical(t, full, full)
	many := strings.concatenate({"[", items, "0,0]"})
	defer delete(many)
	_, count := canonicalize(many)
	testing.expect_value(t, count, Json_Error.Invalid)
}

@(private = "file")
Failing :: struct {
	backing: mem.Allocator,
	left:    int,
}

@(private = "file")
failing_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	f := (^Failing)(data)
	if mode == .Alloc || mode == .Alloc_Non_Zeroed {
		if f.left == 0 {
			return nil, .Out_Of_Memory
		}
		f.left -= 1
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(test)
every_allocation_failure_is_reported_and_leaks_nothing :: proc(t: ^testing.T) {
	src := `{"b":1,"a":2}`
	succeeded := false
	for budget in 0 ..< 16 {
		state := Failing{context.allocator, budget}
		a := mem.Allocator{failing_proc, &state}
		got, err := canonicalize(src, a)
		if err == .None {
			testing.expect_value(t, got, `{"a":2,"b":1}`)
			delete(got, a)
			succeeded = true
			break
		}
		testing.expect_value(t, err, Json_Error.Resource)
	}
	testing.expect(t, succeeded)
}

@(test)
update_versions_follow_the_high_water_mark :: proc(t: ^testing.T) {
	w := decide_update(Head{1, 3, 3}, true, true)
	testing.expect_value(t, w, Write{status = .Accept, head = Head{4, 4, 4}, parent = 1})
	testing.expect_value(t, decide_update(Head{1, 1, 1}, false, true), Write{status = .Not_Owner, head = Head{1, 1, 1}})
	testing.expect_value(t, decide_update(Head{1, 1, 1}, true, false).status, Write_Status.Bad_Link)
	testing.expect_value(t, decide_update(Head{0, 1, 1}, true, true).status, Write_Status.Corrupt)
	testing.expect_value(t, decide_update(Head{2, 1, 1}, true, true).status, Write_Status.Corrupt)
	top := max(i64)
	testing.expect_value(t, decide_update(Head{1, top, 1}, true, true), Write{status = .Exhausted, head = Head{1, top, 1}})
	testing.expect_value(t, decide_update(Head{1, 1, top}, true, true).status, Write_Status.Exhausted)
	testing.expect_value(t, decide_update(Head{1, top - 1, top - 1}, true, true).head, Head{top, top, top})
	id, first := decide_save(0, true)
	testing.expect_value(t, id, 1)
	testing.expect_value(t, first.head, Head{1, 1, 1})
	_, full := decide_save(top, true)
	testing.expect_value(t, full.status, Write_Status.Exhausted)
}

@(test)
ownership_order_and_files_are_exact :: proc(t: ^testing.T) {
	testing.expect(t, owns("w", "n", true, "w", "n", true))
	testing.expect(t, owns("w", "", false, "w", "", false))
	testing.expect(t, !owns("w", "", false, "w", "n", true))
	testing.expect(t, !owns("w", "n", true, "W", "", false))
	testing.expect(t, precedes("b", 1, "a", 2))
	testing.expect(t, precedes("a", 10, "a", 2))
	testing.expect(t, !precedes("a", 2, "a", 10))
	old := []string{"a"}
	testing.expect_value(t, len(resolve_files(.Keep, old, nil)), 1)
	testing.expect_value(t, len(resolve_files(.Replace, old, nil)), 0)
	testing.expect_value(t, len(resolve_files(.Clear, old, nil)), 0)
}

@(test)
scan_budgets_are_charged_before_filtering :: proc(t: ^testing.T) {
	s := default_scan()
	testing.expect(t, !charge(&s, MAX_ROW_BYTES + 1))
	for _ in 0 ..< 10 {
		testing.expect(t, charge(&s, MAX_ROW_BYTES))
	}
	testing.expect(t, !charge(&s, 1))
	rows := default_scan()
	for _ in 0 ..< MAX_SCAN_ROWS {
		testing.expect(t, charge(&rows, 1))
	}
	testing.expect(t, !charge(&rows, 1))
}

@(test)
filters_are_any_within_and_all_across_groups :: proc(t: ^testing.T) {
	tags := []string{"a", "b"}
	related := []i64{2}
	cmd := Command{tags = []string{"x", "b"}, related = []i64{2, 9}, max_payload = 8}
	testing.expect_value(t, admit(&cmd, tags, related, `"hello"`), Admit.Select)
	testing.expect_value(t, admit(&cmd, tags, nil, `"hello"`), Admit.Skip)
	testing.expect_value(t, admit(&cmd, nil, related, `"hello"`), Admit.Skip)
	testing.expect_value(t, admit(&cmd, tags, related, `"too long"`), Admit.Oversized)
	cmd.patterns = []string{"nothing", "ell"}
	testing.expect_value(t, admit(&cmd, tags, related, `"hello"`), Admit.Select)
	cmd.patterns = []string{"ELL"}
	testing.expect_value(t, admit(&cmd, tags, related, `"hello"`), Admit.Skip)
}

@(test)
only_literal_patterns_and_canonical_numbers_are_admitted :: proc(t: ^testing.T) {
	for good in ([]string{"a", "two words", "snake_case-9", "日本語"}) {
		testing.expectf(t, valid_pattern(good), "%q", good)
	}
	for bad in ([]string{"", "[", "a.b", "a*", `(abc) \1`, "x(?=y)", "^a", "a|b", "a\tb", "é\u0301"}) {
		testing.expectf(t, !valid_pattern(bad), "%q", bad)
	}
	for bad in ([]string{"", "0", "01", "+1", "-1", "1 ", "9223372036854775808"}) {
		_, ok := parse_positive(bad)
		testing.expectf(t, !ok, "%q", bad)
	}
	top, ok := parse_positive("9223372036854775807")
	testing.expect(t, ok && top == max(i64))
	testing.expect(t, valid_timestamp("2026-12-22T23:59:59.000001Z"))
	testing.expect(t, !valid_timestamp("2026-12-22T23:59:59Z"))
	testing.expect(t, !valid_timestamp("2026-13-22T23:59:59.000001Z"))
}

@(test)
direct_callers_are_revalidated :: proc(t: ^testing.T) {
	good := Command{verb = .Save, memory_id = "m", root = "/r", workflow = "w", files_mode = .Replace, payload = `{"a":1}`}
	testing.expect(t, valid_command(&good))
	cases := [6]Command{good, good, good, good, good, good}
	cases[0].payload = `{ "a":1}`
	cases[1].workflow = "  "
	cases[2].memory_id = "../m"
	cases[3].record_id = 1
	cases[4].related = []i64{0}
	cases[5].patterns = []string{"a"}
	for &c, i in cases {
		testing.expectf(t, !valid_command(&c), "case %d", i)
	}
}

@(test)
write_and_query_spellings_differ_only_in_field_order :: proc(t: ^testing.T) {
	r := Record {
		id = 2, memory_id = "m", workflow = "w", registered_at = "2026-01-01T00:00:00.000000Z",
		tags = []string{"é", "a"}, related = []i64{1, 1}, files = []string{"f"}, payload = `{"a":1}`,
	}
	b := strings.builder_make()
	defer strings.builder_destroy(&b)
	write_record(&b, r)
	testing.expect_value(t, strings.to_string(b), `{"recordId":2,"memoryId":"m","workflowId":"w","nodeId":null,"registeredAt":"2026-01-01T00:00:00.000000Z","tags":["é","a"],"relatedRecordIds":[1,1],"files":["f"],"payload":{"a":1}}`)
	strings.builder_reset(&b)
	write_sorted_record(&b, r)
	again, err := canonicalize(strings.to_string(b))
	defer delete(again)
	testing.expect(t, err == .None && again == strings.to_string(b))
}
