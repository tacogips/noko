#+test
package statestep

import "core:strings"
import "core:testing"

@(private = "file")
check :: proc(op: Op, config: string) -> Reason {
	_, r := check_config(op, config, context.allocator)
	return r
}

// Every accepted member of every operation, in one object each.
@(test)
every_listed_member_is_accepted :: proc(t: ^testing.T) {
	for op in Op {
		b := strings.builder_make(context.temp_allocator)
		strings.write_byte(&b, '{')
		rest := config_members(op)
		first := true
		for word in strings.split_iterator(&rest, " ") {
			if !first {strings.write_byte(&b, ',')}
			first = false
			strings.write_byte(&b, '"')
			strings.write_string(&b, word)
			strings.write_string(&b, `":1`)
		}
		strings.write_byte(&b, '}')
		testing.expectf(t, check(op, strings.to_string(b)) == .None, "%s", op_id(op))
		testing.expectf(t, check(op, `{"zzz":1}`) == .Config, "%s unknown", op_id(op))
	}
}

@(test)
reserved_and_malformed_configs_are_refused :: proc(t: ^testing.T) {
	for name in ([]string{"kvRoot", "storeId", "owner", "root", "cacheRoot", "memoryRoot", "eventRoot", "routineStoreRoot", "routineStore"}) {
		testing.expect(t, reserved_member(name))
		config := strings.concatenate({`{"`, name, `":1}`}, context.temp_allocator)
		for op in Op {
			testing.expectf(t, check(op, config) == .Config, "%s %s", op_id(op), name)
		}
	}
	testing.expect(t, !reserved_member("key"))
	testing.expect_value(t, check(.Kv_Get, `{"key":"a","key":"b"}`), Reason.Config)
	testing.expect_value(t, check(.Kv_Get, `[1]`), Reason.Config)
	testing.expect_value(t, check(.Kv_Get, `{`), Reason.Config)
	for bad in ([]string{`{"key":"{{}}"}`, `{"key":"{{a"}`, `{"key":"a}}"}`, `{"key":["{{ {{a}} }}"]}`}) {
		testing.expectf(t, check(.Kv_Get, bad) == .Template, "%s", bad)
	}
	testing.expect_value(t, check(.Kv_Get, `{"key":"x{{a.b}}y"}`), Reason.None)
}

@(test)
config_size_is_bounded :: proc(t: ^testing.T) {
	// {"key":"…"} is ten bytes around the text.
	filler := strings.repeat("x", 262_144 - 10, context.temp_allocator)
	exact := strings.concatenate({`{"key":"`, filler, `"}`}, context.temp_allocator)
	testing.expect_value(t, len(exact), 262_144)
	testing.expect_value(t, check(.Kv_Get, exact), Reason.None)
	over := strings.concatenate({`{"key":"x`, filler, `"}`}, context.temp_allocator)
	testing.expect_value(t, check(.Kv_Get, over), Reason.Limit)
}

@(test)
only_a_literal_load_action_reads :: proc(t: ^testing.T) {
	load, r := check_config(.Page_State, `{"action":"load","pageId":"p"}`, context.allocator)
	testing.expect(t, load && r == .None)
	load, r = check_config(.Checkpoint, `{"action":"{{a}}","key":"k"}`, context.allocator)
	testing.expect(t, !load && r == .None)
	load, _ = check_config(.Page_State, `{"action":"update","pageId":"p"}`, context.allocator)
	testing.expect(t, !load)
}
