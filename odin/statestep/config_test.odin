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

@(test)
transaction_action_and_coordinates_are_literal :: proc(t: ^testing.T) {
	Row :: struct {op: Op, source: string, reason: Reason, load: bool}
	for row in ([]Row{
		{.Durable_Queue, `{"action":"enqueue","storage":{"memoryId":"chat-memory","nodeId":null},"requestId":"r","value":null}`, .None, false},
		{.Durable_Queue, `{"action":"consume","storage":{"memoryId":"x"},"requestId":"r","value":null}`, .Config, false},
		{.Durable_Queue, `{"action":"enqueue","storage":{"memoryId":"x"},"requestId":"r","value":{"a":1,"a":2}}`, .Config, false},
		{.Durable_Queue, `{"action":"enqueue","storage":{"memoryId":"x"},"requestId":"{{a..b}}","value":null}`, .Template, false},
		{.Snapshot_Store, `{"action":"load-retained","storage":{"memoryId":"x"},"label":"{{label}}"}`, .None, true},
		{.Snapshot_Store, `{"action":"{{action}}","storage":{"memoryId":"x"}}`, .Config, false},
		{.Snapshot_Store, `{"action":"commit","storage":{"memoryId":"x"},"value":0}`, .Config, false},
		{.Snapshot_Scan, `{"storage":{"memoryId":"{{x}}"}}`, .Config, false},
		{.Snapshot_Rotate, `{"storage":{"memoryId":"x"},"keep":257}`, .Config, false},
		{.Write_Intent_Store, `{"action":"clear","storage":{"storeId":"x","scope":"write"},"released":false}`, .Config, false},
		{.Write_Intent_Store, `{"action":"load","storage":{"storeId":"x","scope":"write","rootDirectory":"/tmp"},"reference":"{{ref}}"}`, .Config, true},
		{.Write_Intent_Store, `{"action":"load","storage":{"storeId":"x","scope":"write"},"reference":"{{ref}}"}`, .None, true},
	}) {
		load, structural := check_config(row.op, row.source, context.allocator)
		testing.expect_value(t, structural, Reason.None)
		testing.expect_value(t, load, row.load)
		reason := check_transaction(row.op, row.source, context.allocator)
		testing.expectf(t, reason == row.reason, "%s: %v != %v", row.source, reason, row.reason)
	}
}
