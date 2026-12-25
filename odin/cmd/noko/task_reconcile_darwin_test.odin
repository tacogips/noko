#+test
#+build darwin
package main

import "core:testing"
import workcli "../../workcli"

// Reconcile stays behind the one task dispatcher and accepts its two switches
// as a set in either order. It never reaches the attempt or packet parsers.
@(test)
task_reconcile_arguments_are_a_set :: proc(t: ^testing.T) {
	testing.expect(t, !task_attempts_selected({"reconcile", "--expired-leases"}))
	for args in ([][]string{
		{"--expired-leases", "--dry-run"},
		{"--dry-run", "--expired-leases"},
		{"--dry-run", "--expired-leases", "--dry-run"},
	}) {
		parsed, _, ok := workcli.reconcile_parse(args)
		testing.expect(t, ok)
		testing.expect_value(t, parsed, workcli.Reconcile_Args{expired_leases = true, dry_run = true})
	}
	bare, _, bare_ok := workcli.reconcile_parse({})
	testing.expect(t, bare_ok && !bare.expired_leases && !bare.dry_run)
	for args in ([][]string{
		{"t-a"}, {"--scope", "x"}, {"--working-dir", "x"}, {"--output", "json"}, {"--store", "/x"},
		{"--profile", "local"}, {"--sink"}, {"--sink", "file"}, {"--expired-leases=true"},
	}) {
		_, refusal, ok := workcli.reconcile_parse(args)
		testing.expect(t, !ok, args[0])
		testing.expect(t, refusal.option == args[0])
	}
	_, missing, _ := workcli.reconcile_parse({"--sink"})
	testing.expect_value(t, missing.after, " requires a value")
}
