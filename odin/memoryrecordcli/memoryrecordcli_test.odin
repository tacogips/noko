#+test
package memoryrecordcli

import "core:testing"
import mr "../memoryrecords"
import store "../memoryrecords/store"

@(test)
update_reaches_exactly_one_grammar :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	record := []string{"update", "m", "--memory-root", "/r", "--workflow-id", "w", "--record-id", "1", "--payload-json", "null"}
	raw := []string{"update", "--store", "/s", "--scope", "w", "--key", "k", "--expected", "1", "--delivery", "d2"}
	testing.expect_value(t, route(record), Route.Record)
	testing.expect_value(t, route(raw), Route.Raw)
	testing.expect_value(t, route({"update", "--help"}), Route.Raw)
	testing.expect_value(t, route({"update"}), Route.Reject)
	testing.expect_value(t, route({"update", "m", "--store", "/s", "--memory-root", "/r"}), Route.Reject)
	testing.expect_value(t, route({"update", "m", "--memory-root", "/r", "--workflow-id", "w", "--record-id", "1"}), Route.Reject)
	testing.expect_value(t, route({"put", "--store", "/s"}), Route.Raw)
	testing.expect_value(t, route({"history"}), Route.Raw)
	testing.expect_value(t, route({}), Route.Raw)
	for verb in ([]string{"save", "load", "search", "tags", "related-ids", "metadata"}) {
		testing.expect_value(t, route({verb}), Route.Record)
	}
}

@(test)
options_surround_the_id_and_attach_values :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	cmd, usage := parse({"save", "--workflow-id=w", "--tag", "b", "--memory-root=/r", "m", "--tag=a", "--payload-json=-1", "--related-id", "2", "--file=x"})
	testing.expect_value(t, usage, Usage.None)
	testing.expect_value(t, cmd.memory_id, "m")
	testing.expect_value(t, cmd.payload, "-1")
	testing.expect_value(t, len(cmd.tags), 2)
	testing.expect_value(t, len(cmd.related), 1)
	testing.expect_value(t, len(cmd.files), 1)
	query, qusage := parse({"load", "m", "--memory-root", "/r", "--workflow-id", "w"})
	testing.expect_value(t, qusage, Usage.None)
	testing.expect_value(t, query.limit, 30)
	testing.expect_value(t, query.max_payload, 1_000_000)
}

@(test)
strict_option_dispatch_refuses :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	base := []string{"m", "--memory-root", "/r", "--workflow-id", "w"}
	extras := [][]string {
		{"--payload-file", "f"}, {"--all-workflows"}, {"--registered-at", "x"}, {"--history-retention", "1"},
		{"--offset", "1"}, {"--sort", "x"}, {"--payload-json", "null"}, {"--node-id", "n"}, {"--unknown"},
		{"-x"}, {"--"}, {"extra"}, {"--limit", "0"}, {"--limit", "101"}, {"--limit", "01"},
		{"--max-payload-bytes", "1000001"}, {"--record-id", "-1"}, {"--tag"}, {"--tag", "--limit"}, {"--tag="},
		{"--limit", "1", "--limit", "1"}, {"--match", "["}, {"--match", "a*"}, {"--clear-files"},
	}
	for extra in extras {
		args := make([dynamic]string)
		append(&args, "load")
		append(&args, ..base)
		append(&args, ..extra)
		_, usage := parse(args[:])
		testing.expectf(t, usage == .Bad, "%v", extra)
	}
	update := []string{"update", "m", "--memory-root", "/r", "--workflow-id", "w", "--record-id", "1", "--payload-json", "null"}
	for extra in ([][]string{{"--clear-files=1"}, {"--clear-files", "--file", "f"}, {"--node-id", "n"}, {"--clear-files", "--clear-files"}}) {
		args := make([dynamic]string)
		append(&args, ..update)
		append(&args, ..extra)
		_, usage := parse(args[:])
		testing.expectf(t, usage == .Bad, "%v", extra)
	}
	_, relative := parse({"metadata", "m", "--memory-root", "r"})
	testing.expect_value(t, relative, Usage.Bad)
	_, scoped := parse({"metadata", "m", "--memory-root", "/r", "--workflow-id", "w"})
	testing.expect_value(t, scoped, Usage.Bad)
	_, help := parse({"search", "--help"})
	testing.expect_value(t, help, Usage.Help)
}

@(test)
only_retirement_requires_a_root :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	for args in ([][]string {
		{"save", "m", "--workflow-id", "w", "--payload-json", "1"},
		{"update", "m", "--workflow-id", "w", "--record-id", "1", "--payload-file", "f"},
		{"load", "m", "--workflow-id", "w"},
		{"search", "m", "--workflow-id", "w"},
		{"tags", "m", "--workflow-id", "w"},
		{"related-ids", "m", "--workflow-id", "w"},
		{"metadata", "m"},
		{"history", "m", "--record-id", "1"},
		{"show-version", "m", "--record-id", "1", "--version", "1"},
		{"restore-version", "m", "--record-id", "1", "--version", "1", "--expected-head-version", "1"},
		{"undo", "m", "--record-id", "1", "--expected-head-version", "1"},
		{"redo", "m", "--record-id", "1", "--expected-head-version", "1"},
	}) {
		cmd, meta, usage := parse_request(args, true)
		testing.expectf(t, usage == .None && !meta.has_explicit_root && cmd.root == "", "%v", args)
		testing.expectf(t, route(args) == .Record, "%v", args)
	}
	retire := []string{"retire-history", "m", "--record-id", "1", "--workflow-id", "w", "--node-id", "n", "--tag", "a", "--expected-head-version", "2", "--through-version", "1"}
	_, rootless := parse(retire)
	testing.expect_value(t, rootless, Usage.Incomplete)
	cmd, meta, usage := parse_request({"metadata", "m", "--memory-root", "/r"}, true)
	testing.expect(t, usage == .None && meta.has_explicit_root && cmd.root == "/r")
}

@(test)
payload_source_is_exclusive :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	base := []string{"save", "m", "--workflow-id", "w"}
	for extra in ([][]string{{}, {"--payload-json", "1", "--payload-file", "f"}, {"--payload-file="}, {"--payload-file", "f", "--payload-file", "g"}}) {
		args := make([dynamic]string)
		append(&args, ..base)
		append(&args, ..extra)
		_, usage := parse(args[:])
		testing.expectf(t, usage == .Bad, "%v", extra)
	}
	cmd, meta, usage := parse_request({"save", "m", "--workflow-id", "w", "--payload-file", "no/such/file"}, true)
	testing.expect(t, usage == .None && meta.payload_file == "no/such/file" && cmd.payload == "")
}

@(test)
version_output_is_admitted_for_processes_only :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	history := []string{"history", "m", "--record-id", "1"}
	show := []string{"show-version", "m", "--record-id", "1", "--version", "1"}
	restore := []string{"restore-version", "m", "--record-id", "1", "--version", "1", "--expected-head-version", "1"}
	for base in ([][]string{history, show, restore}) {
		json := make([dynamic]string)
		append(&json, ..base)
		append(&json, "--output=json")
		_, _, admitted := parse_request(json[:], true)
		testing.expectf(t, admitted == .None, "%v", base)
		_, direct := parse(json[:])
		testing.expectf(t, direct == .Bad, "%v", base)
		text := make([dynamic]string)
		append(&text, ..base)
		append(&text, "--output=text")
		_, _, refused := parse_request(text[:], true)
		testing.expectf(t, refused == .Bad, "%v", base)
	}
}

@(test)
policy_creates_only_for_an_ambient_save :: proc(t: ^testing.T) {
	for verb in mr.Verb {
		writes := verb == .Save || verb == .Update
		d := decide_legacy_policy({verb = verb, home = .Missing_Dirs, payload = .Inline if writes else .Absent})
		testing.expectf(t, (d.dirs == .Create) == (verb == .Save), "%v %v", verb, d)
		testing.expectf(t, (d.db == .Create) == (verb == .Save), "%v %v", verb, d)
		testing.expectf(t, (d.outcome == .Usage_Incomplete) == (verb == .Retire_History), "%v %v", verb, d)
	}
	linked := decide_legacy_policy({verb = .Save, home = .Missing_Dirs, has_links = true, payload = .File})
	testing.expect_value(t, linked, Legacy_Decision{outcome = .Link})
	unsafe_home := decide_legacy_policy({verb = .Load, home = .Unsafe})
	testing.expect_value(t, unsafe_home.outcome, Policy_Outcome.Unsafe_Home)
	explicit := decide_legacy_policy({verb = .Load, root_arg = .Absolute, home = .Unsafe, db_exists = true})
	testing.expect_value(t, explicit, Legacy_Decision{root = .Explicit, db = .Use})
	// A direct store caller cannot reach retirement through the ambient root.
	retire := mr.Command{verb = .Retire_History}
	out, err := store.execute_ambient(&retire, "/unused")
	testing.expect(t, out == nil && err == .Invalid)
}
