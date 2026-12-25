#+test
#+build darwin
package main

import "core:strings"
import "core:sys/posix"
import "core:testing"
import catalog "../../catalog"
import workflowcli "../../workflowcli"

@(test)
workflow_cli_claims_only_the_direct_verbs :: proc(t: ^testing.T) {
	for args in ([][]string{{"list"}, {"show", "demo"}, {"update", "demo", "-"}, {"delete", "demo"}}) {
		testing.expect(t, workflowcli.claims(args))
		testing.expect(t, !lifecycle_selected(args))
	}
	for args in ([][]string{{}, {"restore", "demo"}, {"catalog", "list"}, {"definition", "show"}, {"run"}, {"activate"}, {"versions"}}) {
		testing.expect(t, !workflowcli.claims(args))
	}
}

@(test)
workflow_cli_grants_only_the_needed_rights :: proc(t: ^testing.T) {
	listed := workflow_cli_caller({verb = .List})
	testing.expect(t, listed.read && !listed.source && !listed.author && !listed.delete)
	searched := workflow_cli_caller({verb = .List, has_description = true})
	testing.expect(t, searched.read && searched.source && !searched.author && !searched.delete)
	shown := workflow_cli_caller({verb = .Show})
	testing.expect(t, shown.read && shown.source && !shown.author && !shown.delete)
	updated := workflow_cli_caller({verb = .Update})
	testing.expect(t, updated.read && updated.source && updated.author && !updated.delete)
	deleted := workflow_cli_caller({verb = .Delete})
	testing.expect(t, deleted.read && !deleted.source && !deleted.author && deleted.delete)
}

@(test)
workflow_cli_input_is_bounded :: proc(t: ^testing.T) {
	for size in ([]int{0, 4, 5}) {
		fds: [2]posix.FD
		if posix.pipe(&fds) != .OK {
			testing.expect(t, false)
			return
		}
		text := "abcde"
		if size > 0 {
			testing.expect(t, int(posix.write(fds[1], raw_data(text), uint(size))) == size)
		}
		_ = posix.close(fds[1])
		data, ok := workflow_cli_read_bounded(fds[0], 4, context.temp_allocator)
		_ = posix.close(fds[0])
		testing.expect_value(t, ok, size <= 4)
		if ok {
			testing.expect_value(t, string(data), text[:size])
		}
	}
	for path in ([]string{"", "../absent", "absent-workflow-input", "/dev/null"}) {
		_, ok := workflow_cli_load(path, context.temp_allocator)
		testing.expect(t, !ok)
	}
}

@(test)
workflow_cli_maps_errors_to_distinct_refusals :: proc(t: ^testing.T) {
	testing.expect_value(t, workflow_cli_storage_refusal(.Missing), workflowcli.Refusal.Missing)
	testing.expect_value(t, workflow_cli_storage_refusal(.Reserved), workflowcli.Refusal.Ownership)
	testing.expect_value(t, workflow_cli_storage_refusal(.Conflict), workflowcli.Refusal.Stale_Revision)
	testing.expect_value(t, workflow_cli_storage_refusal(catalog.Error.Corrupt), workflowcli.Refusal.None)
	ownership := workflow_cli_refusal_message(.Ownership, "demo", "", context.temp_allocator)
	testing.expect_value(t, ownership, "ownership conflict: workflow 'demo' is not user-owned")
	mismatch := workflow_cli_refusal_message(.Id_Mismatch, "demo", "other", context.temp_allocator)
	testing.expect_value(t, mismatch, "replacement workflow id 'other' does not match target 'demo'")
	testing.expect(t, strings.contains(workflow_cli_refusal_message(.Missing, "demo", "", context.temp_allocator), "'demo'"))
}
