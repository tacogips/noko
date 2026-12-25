#+test
package pkgpublish

import "core:testing"
import reg "../pkgregistry"

@(private = "file")
confirmed :: proc() -> Attempt {
	return pending_attempt(Options{yes = true})
}

@(test)
only_a_complete_current_attempt_commits :: proc(t: ^testing.T) {
	testing.expect_value(t, decide_commit(confirmed()), Decision.Commit)
	a := confirmed()
	a.captured_digest, a.current_digest = "one", "two"
	testing.expect_value(t, decide_commit(a), Decision.Stale_Source)
	a = confirmed()
	a.dirty_checkout = true
	testing.expect_value(t, decide_commit(a), Decision.Dirty_Checkout)
	a = confirmed()
	a.destination_exists = true
	testing.expect_value(t, decide_commit(a), Decision.Destination_Exists)
	a = confirmed()
	a.staged = false
	testing.expect_value(t, decide_commit(a), Decision.Not_Staged)
	a = confirmed()
	a.flushed = false
	testing.expect_value(t, decide_commit(a), Decision.Not_Flushed)
}

@(test)
options_are_admitted_in_order :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	testing.expect_value(t, decide_commit(pending_attempt({})), Decision.Unconfirmed)
	testing.expect_value(t, decide_commit(pending_attempt({pr_base = "release", has_pr_base = true, yes = true})), Decision.Pr_Base_Without_Create_Pr)
	testing.expect_value(t, decide_commit(pending_attempt({create_pr = true, yes = true})), Decision.Live_Pr_Deferred)
	testing.expect_value(t, decide_commit(pending_attempt({create_pr = true, dry_run = true})), Decision.Dry_Run)
	bad := Options{yes = true, branch = "a b", has_branch = true}
	testing.expect_value(t, decide_commit(pending_attempt(bad)), Decision.Invalid_Branch)
	testing.expect_value(t, effective_branch({create_pr = true, pr_base = "release", has_pr_base = true, branch = "x", has_branch = true}), "release")
	testing.expect_value(t, effective_branch({branch = "x", has_branch = true}), "x")
	testing.expect_value(t, effective_branch({create_pr = true}), "main")
}

@(test)
branches_and_push_destinations_are_narrow :: proc(t: ^testing.T) {
	for good in ([]string{"main", "feature/pub", "v1.0_x"}) {
		testing.expect(t, valid_branch(good), good)
	}
	for bad in ([]string{"", "-x", "a..b", "a b", "a\n", "a/", "/a", "x.lock", "caf\u00e9", "a~1"}) {
		testing.expect(t, !valid_branch(bad), bad)
	}
	for local in ([]string{"file:///srv/registry.git", "/srv/registry.git", "../registry.git"}) {
		testing.expect(t, is_local_push_destination(local), local)
	}
	for remote in ([]string{"", "-o", "file://host/x", "https://github.com/a/b", "git@github.com:a/b", "ssh://host/x", "/a\n/b"}) {
		testing.expect(t, !is_local_push_destination(remote), remote)
	}
}

@(test)
registry_selection_and_record_follow_history :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	rows := []reg.Row{{id = "one", url = "https://github.com/owner/one"}}
	row, found, err := select_registry(rows, "one")
	testing.expect(t, found && err == "" && row.id == "one")
	_, found, err = select_registry(rows, "local")
	testing.expect(t, !found && err == "")
	row, found, err = select_registry(rows, "https://github.com/OWNER/one")
	testing.expect(t, found && row.id == "one", err)
	_, found, err = select_registry(rows, "ftp://nowhere")
	testing.expect(t, !found && err != "")
	record := make_record("@team/tool", "local", "sha256:00")
	testing.expect_value(t, record.source_path, "packages/%40team%2Ftool")
}
