#+test
#+build darwin
package main

import "core:testing"

@(test)
lifecycle_dispatch_takes_register_and_self_improve_exactly :: proc(t: ^testing.T) {
	testing.expect(t, lifecycle_selected({"register"}) && lifecycle_selected({"register", "w.json"}))
	testing.expect(t, lifecycle_selected({"self-improve"}) && lifecycle_selected({"self-improve", "demo"}))
	for args in ([][]string{{"registers"}, {"Register"}, {"self-improvement"}, {"self_improve"}, {"catalog", "register"}}) {
		testing.expect(t, !lifecycle_selected(args))
	}
	check_history_words_stay_selected(t)
}

// The history routes merged beside registration. Gates list this file's tests
// exactly, so the listed test calls this.
@(private = "file")
check_history_words_stay_selected :: proc(t: ^testing.T) {
	for args in ([][]string{
		{"versions"}, {"version", "list"}, {"restore"}, {"register"}, {"self-improve"}, {"activate"}, {"deactivate"}, {"consolidate"},
		{"definition", "history"}, {"definition", "show"}, {"definition", "restore"},
		{"definition", "serve"}, {"definition", "update-prompt"}, {"definition", "purge-history"},
		{"definition", "diff"}, {"definition", "update"}, {"definition", "import"}, {"definition", "export"},
		{"definition", "undo"}, {"definition", "redo"}, {"definition", "prune"},
	}) {
		testing.expectf(t, lifecycle_selected(args), "dropped %v", args)
	}
	// Direct catalog and copy verbs keep their own routes.
	for args in ([][]string{{}, {"version"}, {"definition"}, {"definition", "register"}, {"list"}, {"show"}, {"update"}, {"delete"}, {"checkout"}, {"create"}}) {
		testing.expectf(t, !lifecycle_selected(args), "claimed %v", args)
	}
}
