// Public boundary vectors for record version decisions, snapshot decoding and
// the history, show-version, restore-version, undo, redo and retire-history
// grammar.
package memory_versions_test

import "core:strings"
import "core:testing"
import mr "../../../odin/memoryrecords"
import cli "../../../odin/memoryrecordcli"

TOP :: max(i64)

@(test)
decisions_hold_at_the_bounds :: proc(t: ^testing.T) {
	head := mr.Head{2, 3, 4}
	testing.expect_value(t, mr.fence(head, 4), mr.Move_Status.Conflict)
	testing.expect_value(t, mr.decide_undo(head, 1, 1).status, mr.Move_Status.Conflict)
	testing.expect_value(t, mr.decide_undo(head, 1, 1).head, head)
	testing.expect_value(t, mr.decide_undo(head, 2, 0).status, mr.Move_Status.Missing)
	testing.expect_value(t, mr.decide_undo(head, 2, 1).head, mr.Head{1, 3, 5})
	testing.expect_value(t, mr.decide_redo(head, 2, 3).head, mr.Head{3, 3, 5})
	testing.expect_value(t, mr.decide_redo(head, 2, 4).status, mr.Move_Status.Corrupt)
	restored := mr.decide_restore(head, 2)
	testing.expect_value(t, restored.head, mr.Head{4, 4, 5})
	testing.expect_value(t, restored.parent, i64(2))
	testing.expect_value(t, mr.decide_restore({1, TOP, TOP}, 1).status, mr.Move_Status.Exhausted)
	testing.expect_value(t, mr.decide_undo({2, 2, TOP}, 2, 1).status, mr.Move_Status.Exhausted)
	testing.expect_value(t, mr.decide_restore({1, TOP - 1, TOP - 1}, 1).head, mr.Head{TOP, TOP, TOP})
	testing.expect_value(t, mr.fence({1, 2, 1}, 1), mr.Move_Status.Corrupt)

	best: i64
	for row in ([][2]i64{{1, 0}, {3, 1}, {2, 1}, {4, 3}}) {
		best = mr.redo_pick(best, row[0], row[1], 1)
	}
	testing.expect_value(t, best, i64(3))
	testing.expect(t, mr.retires(1, 2, 2) && !mr.retires(2, 2, 2) && !mr.retires(3, 2, 2))
	testing.expect(t, mr.retirement_writes(false) && !mr.retirement_writes(true))
	testing.expect(t, mr.history_admits(3, 0) && mr.history_admits(3, 4) && !mr.history_admits(4, 4))
}

spell :: proc(r: mr.Record) -> string {
	buf := make([]u8, mr.MAX_SNAPSHOT_BYTES, context.temp_allocator)
	b := strings.builder_from_bytes(buf)
	mr.write_sorted_record(&b, r)
	return strings.to_string(b)
}

@(test)
snapshots_round_trip_and_refuse_other_spellings :: proc(t: ^testing.T) {
	a := context.temp_allocator
	base := mr.Record {
		id = 7, memory_id = "m", workflow = "w", node = "n", has_node = true,
		registered_at = "2026-01-01T00:00:00.000000Z",
		tags = {"b", "b"}, related = {1, 1}, files = {"x"}, payload = `{"a":[1,null],"b":"c"}`,
	}
	text := spell(base)
	decoded, err := mr.decode_snapshot(text, a)
	testing.expect_value(t, err, mr.Json_Error.None)
	testing.expect_value(t, spell(decoded), text)
	testing.expect(t, mr.same_subject(base, decoded))

	deep := base
	deep.payload = strings.concatenate({strings.repeat("[", 64, a), strings.repeat("]", 64, a)}, a)
	_, deep_err := mr.decode_snapshot(spell(deep), a)
	testing.expect_value(t, deep_err, mr.Json_Error.None)
	wide := base
	wide.payload = strings.concatenate({`"`, strings.repeat("x", 999_000, a), `"`}, a)
	_, wide_err := mr.decode_snapshot(spell(wide), a)
	testing.expect_value(t, wide_err, mr.Json_Error.None)

	too_deep := base
	too_deep.payload = strings.concatenate({strings.repeat("[", 65, a), strings.repeat("]", 65, a)}, a)
	unsorted := base
	unsorted.payload = `{"b":1,"a":2}`
	for bad in ([]string{
		spell(too_deep),
		spell(unsorted),
		strings.concatenate({text, " "}, a),
		strings.concatenate({`{"extra":1,`, text[1:]}, a),
		strings.concatenate({`{"files":[],`, text[1:]}, a),
		`{}`,
		`[]`,
	}) {
		_, refused := mr.decode_snapshot(bad, a)
		testing.expect_value(t, refused, mr.Json_Error.Invalid)
	}
}

@(test)
history_reaches_exactly_one_grammar :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	record := []string{"history", "m", "--memory-root", "/r", "--record-id", "1"}
	raw := []string{"history", "--store", "/s", "--scope", "w", "--key", "k"}
	testing.expect_value(t, cli.route(record), cli.Route.Record)
	testing.expect_value(t, cli.route({"history", "m", "--memory-root", "/r", "--record-id", "1", "--limit", "0"}), cli.Route.Record)
	testing.expect_value(t, cli.route(raw), cli.Route.Raw)
	testing.expect_value(t, cli.route({"history"}), cli.Route.Raw)
	testing.expect_value(t, cli.route({"history", "--help"}), cli.Route.Raw)
	testing.expect_value(t, cli.route({"history", "m", "--store", "/s", "--memory-root", "/r"}), cli.Route.Reject)
	testing.expect_value(t, cli.route({"history", "m", "--memory-root", "/r"}), cli.Route.Reject)
	for verb in ([]string{"show-version", "restore-version", "undo", "redo", "retire-history"}) {
		testing.expect_value(t, cli.route({verb}), cli.Route.Record)
	}
}

with :: proc(base: []string, extra: ..string) -> []string {
	out := make([dynamic]string, context.temp_allocator)
	append(&out, ..base)
	append(&out, ..extra)
	return out[:]
}

@(test)
version_grammar_is_strict :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	root := []string{"m", "--memory-root", "/r", "--record-id=1"}
	show := with({"show-version"}, ..root)
	restore := with({"restore-version"}, ..root)
	undo := with({"undo"}, ..root)
	history := with({"history"}, ..root)
	retire := with({"retire-history"}, ..root)
	full := with(retire, "--workflow-id", "w", "--node-id", "n", "--tag", "a", "--tag=b", "--expected-head-version", "2", "--through-version", "1")

	cmd, usage := cli.parse(with(restore, "--version", "1", "--expected-head-version", "9223372036854775807"))
	testing.expect_value(t, usage, cli.Usage.None)
	testing.expect_value(t, cmd.expected_head, TOP)
	cmd, usage = cli.parse(with(full, "--dry-run"))
	testing.expect_value(t, usage, cli.Usage.None)
	testing.expect(t, cmd.dry_run && len(cmd.tags) == 2 && cmd.through_version == 1)
	cmd, usage = cli.parse(history)
	testing.expect_value(t, usage, cli.Usage.None)
	testing.expect_value(t, cmd.limit, 30)
	cmd, usage = cli.parse(with(history, "--limit", "1000", "--before-version", "4"))
	testing.expect_value(t, usage, cli.Usage.None)
	testing.expect(t, cmd.limit == 1000 && cmd.before_version == 4)
	_, usage = cli.parse(with(undo, "--expected-head-version", "1", "--output", "json"))
	testing.expect_value(t, usage, cli.Usage.None)

	for limit in ([]string{"0", "1001"}) {
		_, ranged := cli.parse(with(history, "--limit", limit))
		testing.expect_value(t, ranged, cli.Usage.Range)
	}
	for partial in ([][]string{retire, full[:len(full) - 2], {"retire-history", "m"}}) {
		_, incomplete := cli.parse(partial)
		testing.expect_value(t, incomplete, cli.Usage.Incomplete)
	}
	for bad in ([][]string{
		show,
		restore,
		undo,
		with(show, "--version", "0"),
		with(show, "--version", "01"),
		with(show, "--version", "9223372036854775808"),
		with(show, "--version", "1", "--version", "1"),
		with(show, "--version", "1", "--workflow-id", "w"),
		with(show, "--version", "1", "--diff-against", "1"),
		with(show, "--version", "1", "--output", "json"),
		with(show, "--version", "1", "--dry-run"),
		with(history, "--limit", "01"),
		with(history, "--history-retention", "1"),
		with(undo, "--expected-head-version", "-1"),
		with(undo, "--expected-head-version="),
		with(undo, "--expected-head-version", "1", "--output", "text"),
		with(undo, "--expected-head-version", "1", "--tag", "a"),
		with(full, "--dry-run=1"),
		with(full, "--dry-run", "--dry-run"),
	}) {
		_, refused := cli.parse(bad)
		testing.expectf(t, refused == .Bad, "%v", bad)
	}
}

@(test)
direct_commands_are_revalidated :: proc(t: ^testing.T) {
	a := context.temp_allocator
	base := mr.Command{verb = .Undo, memory_id = "m", root = "/r", record_id = 1, expected_head = 1}
	cmd := base
	testing.expect(t, mr.valid_command(&cmd, a))
	cmd.expected_head = 0
	testing.expect(t, !mr.valid_command(&cmd, a))
	cmd = base
	cmd.dry_run = true
	testing.expect(t, !mr.valid_command(&cmd, a))
	cmd = base
	cmd.verb = .Retire_History
	cmd.through_version = 1
	testing.expect(t, !mr.valid_command(&cmd, a))
	cmd.workflow, cmd.node, cmd.has_node, cmd.tags = "w", "n", true, {"t"}
	testing.expect(t, mr.valid_command(&cmd, a))
	load := mr.Command{verb = .Load, memory_id = "m", root = "/r", workflow = "w", limit = 1, max_payload = 1, expected_head = 1}
	testing.expect(t, !mr.valid_command(&load, a))
}
