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
	testing.expect_value(t, int(Operation.Events_Occurrence), total() - 1 - len(SERVE_REFERENCE) - len(MANAGED_REFERENCE) - len(DELEGATION_REFERENCE))
	for id, i in ([]string{DERIVE_REFERENCE[0], LINEAGE_REFERENCE[0], "noko.topic", "noko.workflow.serve.generation", "noko.events.occurrence"}) {
		e, ok := at(DERIVE_BASE + i)
		testing.expect(t, ok)
		testing.expect_value(t, e.id, id)
	}
	testing.expect_value(t, int(Operation.Serve_Generation), total() - 2 - len(SERVE_REFERENCE) - len(MANAGED_REFERENCE) - len(DELEGATION_REFERENCE))
	testing.expect_value(t, int(Operation.Topic), total() - 3 - len(SERVE_REFERENCE) - len(MANAGED_REFERENCE) - len(DELEGATION_REFERENCE))
	testing.expect_value(t, int(l.op), total() - 4 - len(SERVE_REFERENCE) - len(MANAGED_REFERENCE) - len(DELEGATION_REFERENCE))
	testing.expect_value(t, int(r.op), total() - 5 - len(SERVE_REFERENCE) - len(MANAGED_REFERENCE) - len(DELEGATION_REFERENCE))
	testing.expect_value(t, total(), 115)
	testing.expect_value(t, count(), 115)
	testing.expect_value(t, l.group, Group.Lineage)
	testing.expect_value(t, l.effect, Effects{.Reads_Store})
	testing.expect_value(t, l.grant, Grant.None)
	testing.expect_value(t, l.syntax, "noko session lineage N --store ROOT [--output json]")
	// Existing durable entries keep their exact text and ordinals.
	resume, resume_ok := lookup("noko.workflow.resume")
	testing.expect(t, resume_ok && int(resume.op) == 11 && resume.grant == .Store_Launch)
	run, run_ok := lookup("noko.workflow.run.durable")
	testing.expect(t, run_ok && int(run.op) == 6)
	// The plain form is unchanged and the durable window form follows it.
	testing.expect_value(t, run.syntax, "noko workflow run --store ROOT --run-id N [GRANT [--allow-model NAME] | PGRANT] FILE" +
		" | noko workflow run --store ROOT --run-id N --durable-window [--max-steps N] [--deadline-ms MS] [GRANT] FILE")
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
