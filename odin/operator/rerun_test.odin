#+test
package operator

import "core:strings"
import "core:testing"

@(test)
rerun_and_lineage_are_appended_with_their_own_groups_and_authority :: proc(t: ^testing.T) {
	r, rok := lookup(DERIVE_REFERENCE[0])
	testing.expect(t, rok)
	testing.expect_value(t, int(r.op), DERIVE_BASE)
	testing.expect_value(t, r.group, Group.Derive)
	testing.expect_value(t, r.effect, Effects{.Reads_Store, .Writes_Store, .Launches})
	testing.expect_value(t, r.grant, Grant.Store_Launch)
	testing.expect_value(t, r.syntax, "noko workflow rerun --store ROOT --run-id NEW --from-run SOURCE --from-step STEP [GRANT]")
	l, lok := lookup(LINEAGE_REFERENCE[0])
	testing.expect(t, lok)
	testing.expect_value(t, int(l.op), LINEAGE_BASE)
	// Topic, Serve_Generation and Events_Occurrence precede the installed serve tail;
	// rerun and lineage keep their explicit ordinals, independent of the tail position.
	testing.expect_value(t, int(r.op), DERIVE_BASE)
	testing.expect_value(t, int(l.op), DERIVE_BASE + 1)
	testing.expect_value(t, int(r.op), 96)
	testing.expect_value(t, int(l.op), 97)
	testing.expect_value(t, int(Operation.Topic), LINEAGE_BASE + 1)
	testing.expect_value(t, int(Operation.Topic), 98)
	testing.expect_value(t, int(Operation.Serve_Generation), LINEAGE_BASE + 2)
	testing.expect_value(t, int(Operation.Events_Occurrence), LINEAGE_BASE + 3)
	testing.expect_value(t, int(Operation.Events_Occurrence), 100)
	testing.expect_value(t, int(Operation.Events_Occurrence), OCCURRENCE_BASE + len(OCCURRENCE_REFERENCE) - 1)
	for id, i in ([]string{DERIVE_REFERENCE[0], LINEAGE_REFERENCE[0], "noko.topic", "noko.workflow.serve.generation", "noko.events.occurrence"}) {
		e, ok := at(DERIVE_BASE + i)
		testing.expect(t, ok)
		testing.expect_value(t, e.id, id)
	}
	testing.expect_value(t, int(Operation.Serve_Generation), GENERATION_BASE + len(GENERATION_REFERENCE) - 1)
	testing.expect_value(t, int(Operation.Topic), TOPIC_BASE + len(TOPIC_REFERENCE) - 1)
	testing.expect_value(t, int(l.op), LINEAGE_BASE + len(LINEAGE_REFERENCE) - 1)
	testing.expect_value(t, int(r.op), DERIVE_BASE + len(DERIVE_REFERENCE) - 1)
	testing.expect_value(t, STORAGE_BASE, 119)
	testing.expect_value(t, prefix_total(), 159)
	testing.expect_value(t, total(), 181)
	testing.expect_value(t, count(), 181)
	// The six hierarchy entries sit just before the workflow reconcile and service tail and move no earlier ordinal.
	testing.expect_value(t, TREE_BASE, prefix_total() - len(SERVICE_REFERENCE) - len(KEY_LIST_REFERENCE) - len(CLIENT_REFERENCE) - len(WORKFLOW_RECONCILE_REFERENCE) - len(TREE_REFERENCE))
	testing.expect_value(t, WORKFLOW_RECONCILE_BASE, prefix_total() - len(SERVICE_REFERENCE) - len(KEY_LIST_REFERENCE) - len(CLIENT_REFERENCE) - 1)
	testing.expect_value(t, l.group, Group.Lineage)
	testing.expect_value(t, l.effect, Effects{.Reads_Store})
	testing.expect_value(t, l.grant, Grant.None)
	testing.expect_value(t, l.syntax, "noko session lineage N --store ROOT [--output json]")
	// Existing durable entries keep their exact text and ordinals.
	resume, resume_ok := lookup("noko.workflow.resume")
	testing.expect(t, resume_ok && int(resume.op) == 11 && resume.grant == .Store_Launch)
	run, run_ok := lookup("noko.workflow.run.durable")
	testing.expect(t, run_ok && int(run.op) == 6)
	// The plain form gains the catalog alternative and the durable window form follows it.
	testing.expect_value(t, run.syntax, "noko workflow run --store ROOT --run-id N [GRANT [--allow-model NAME] | PGRANT] (FILE | --catalog-snapshot AUTHORITY/ID/SEQ [--param K=V ...] [--allow-dependency ID ...])" +
		" | noko workflow run --store ROOT --run-id N --durable-window [--max-steps N] [--deadline-ms MS] [GRANT] FILE")
	testing.expect_value(t, resume.syntax, "noko workflow resume --store ROOT --run-id N [GRANT [--allow-model NAME] | PGRANT]" +
		" | noko workflow resume --store ROOT --run-id N --durable-window [GRANT]" +
		" | noko workflow resume --store ROOT --run-id N [GRANT [--allow-model NAME] | PGRANT] [--param K=V ...] [--allow-dependency ID ...]")
	buf: [ROOT_BUF_CAP]u8
	out, ok := render_root(buf[:])
	testing.expect(t, ok)
	text := string(out)
	testing.expect(t, strings.contains(text, "\nderived reruns (one settled run in a private store becomes a new linked run; the source is never changed):\n  noko.workflow.rerun  "))
	testing.expect(t, strings.contains(text, "\nderived run lineage (read-only report of a saved derived run; no launch, no write):\n  noko.session.lineage  "))
	testing.expect(t, strings.index(text, "noko.workflow.rerun  ") > strings.index(text, "noko.session.diff  "))
	testing.expect(t, strings.index(text, "noko.session.lineage  ") > strings.index(text, "noko.workflow.rerun  "))
	for id in ([]string{DERIVE_REFERENCE[0], LINEAGE_REFERENCE[0]}) {
		block: [4096]u8
		one, bok := render_operation(id, block[:])
		testing.expect(t, bok && strings.contains(text, string(one)))
		testing.expect(t, !strings.contains(string(one), "/Users") && !strings.contains(string(one), "/Volumes"))
	}
}

@(test)
search_index_entries_write_only_for_rebuild_and_sync :: proc(t: ^testing.T) {
	limits := [4]string {
		"derived and rebuildable; no network",
		"derived and rebuildable; no network",
		"derived and rebuildable; no network",
		"query 1..4096 bytes, limit 1..50, local lexical coverage only",
	}
	testing.expect_value(t, group_title(.Search_Index), "local persistent search index (one explicit private index directory; derived, rebuildable, no network, no provider)")
	for id, i in INDEX_REFERENCE {
		e, ok := lookup(id)
		testing.expectf(t, ok, "%s missing", id)
		testing.expect_value(t, int(e.op), INDEX_BASE + i)
		by_index, aok := at(INDEX_BASE + i)
		testing.expect(t, aok && by_index == e)
		testing.expect_value(t, e.group, Group.Search_Index)
		writes := i < 2
		testing.expect_value(t, .Writes_Store in e.effect, writes)
		testing.expect_value(t, e.grant, writes ? Grant.Store_Write : Grant.None)
		testing.expect_value(t, e.result, Result.Report)
		testing.expect_value(t, e.limit, limits[i])
		testing.expect(t, .Reads_Store in e.effect)
		testing.expect(t, .Launches not_in e.effect && .Listens not_in e.effect && .Network not_in e.effect)
		testing.expect(t, strings.contains(e.syntax, "--index DIR"))
	}
	// Plain search stays disposable and write-free.
	plain, pok := lookup("noko.search")
	testing.expect(t, pok)
	testing.expect_value(t, plain.effect, Effects{.Reads_Store})
	testing.expect_value(t, plain.grant, Grant.None)
	testing.expect(t, !strings.contains(plain.syntax, "--index"))
}
