// Test consumer of odin/statestep for tests/state_steps/check.py. It owns no
// rule: it applies the checkpoint changes of a file to one row, stores and
// reopens the row after each, and prints one line per change.
package main

import "core:fmt"
import "core:os"

import ss "../../../odin/statestep"
import policy "../../../odin/cachepolicy"

fail :: proc(message: string) -> ! {
	fmt.eprintfln("consumer: %s", message)
	os.exit(2)
}

// The result line, or "!reason". row is replaced only on success.
apply :: proc(entry: policy.Value, row: ^string, revision: ^u64) -> (string, ss.Reason) {
	action, _ := policy.member(entry, "action")
	items, _ := policy.member(entry, "items")
	change: ss.Change
	change.acknowledge = action.text == "acknowledge"
	reason: ss.Reason
	change.items, reason = ss.checkpoint_items(items, context.allocator)
	if reason != .None {return "", reason}
	if !change.acknowledge {
		cursor, has_cursor := policy.member(entry, "cursor")
		complete, has_complete := policy.member(entry, "complete")
		if !has_cursor || !has_complete {fail("record without cursor")}
		if reason = ss.cursor_valid(cursor, context.allocator); reason != .None {return "", reason}
		change.cursor, change.complete = cursor, complete.boolean
	}
	current := ss.Checkpoint{cursor = {kind = .Null}}
	if row^ != "" {
		current, reason = ss.checkpoint_decode(row^, "k", context.allocator)
		if reason != .None {return "", reason}
	}
	next: ss.Checkpoint
	next, reason = ss.checkpoint_apply(current, change, context.allocator)
	if reason != .None {return "", reason}
	stored: string
	stored, reason = ss.checkpoint_encode(&next, "k", context.allocator)
	if reason != .None {return "", reason}
	row^ = stored
	revision^ += 1
	return ss.checkpoint_result(next, revision^, context.allocator)
}

main :: proc() {
	if len(os.args) != 2 {fail("usage: consumer CHANGES")}
	data, err := os.read_entire_file_from_path(os.args[1], context.allocator)
	if err != nil {fail("unreadable file")}
	changes, ok := policy.parse(string(data))
	if !ok || changes.kind != .Array {fail("bad changes")}
	row := ""
	revision: u64
	for entry in changes.items {
		text, reason := apply(entry, &row, &revision)
		if reason != .None {
			fmt.println("!", ss.reason_name(reason), sep = "")
		} else {
			fmt.println(text)
		}
	}
}
