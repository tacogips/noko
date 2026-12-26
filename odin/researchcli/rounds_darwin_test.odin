#+test
#+build darwin
package researchcli

import delegatehost "../delegate/host"
import "core:strings"
import "core:testing"

@(test)
a_drone_request_is_not_an_answer :: proc(t: ^testing.T) {
	asked := `{"answer_markdown":"","cited_doc_keys":["item:00000000000000000001"],"needs_research_drone":true,"research_plan":"Read the log"}`
	out, plan, problem := decode_answer(asked, nil)
	testing.expect_value(t, problem, "")
	testing.expect_value(t, plan, "Read the log")
	testing.expect_value(t, out.markdown, "")
	testing.expect_value(t, len(out.cited), 0)
	delete(plan)
	answer_release(&out)

	blank := `{"answer_markdown":"text","cited_doc_keys":[],"needs_research_drone":true,"research_plan":"  "}`
	refused, none, why := decode_answer(blank, nil)
	testing.expect_value(t, why, "research agent returned an invalid answer")
	testing.expect_value(t, none, "")
	testing.expect_value(t, refused.markdown, "")

	answered := `{"answer_markdown":"done","cited_doc_keys":[],"needs_research_drone":false,"research_plan":"ignored"}`
	final, unused, failed := decode_answer(answered, nil)
	testing.expect_value(t, failed, "")
	testing.expect_value(t, unused, "")
	testing.expect_value(t, final.markdown, "done")
	answer_release(&final)
}

@(test)
drone_output_is_redacted_before_it_is_cut :: proc(t: ^testing.T) {
	// The secret starts at byte 32761: a cut before redaction would keep "sk-".
	filler := strings.repeat("x", 32760)
	defer delete(filler)
	long := strings.concatenate({filler, " sk-abcdefgh12345678"})
	defer delete(long)
	kept, ok := drone_output(long)
	testing.expect(t, ok)
	defer delete(kept)
	testing.expect(t, len(kept) <= 32768)
	testing.expect(t, !strings.contains(kept, "sk-"))
	testing.expect(t, strings.has_prefix(kept, filler))

	// A three byte character over the edge is dropped whole.
	near := strings.repeat("x", 32767)
	defer delete(near)
	wide := strings.concatenate({near, "\u3042"})
	defer delete(wide)
	cut_text, cut_ok := drone_output(wide)
	testing.expect(t, cut_ok)
	defer delete(cut_text)
	testing.expect_value(t, cut_text, near)

	_, nul := drone_output("a\x00b")
	testing.expect(t, !nul)
	free_all(context.temp_allocator)
}

@(test)
an_unrecorded_drone_answer_is_not_used :: proc(t: ^testing.T) {
	outcome := delegatehost.Outcome{state = .Completed, answer = "the finding", stored = false}
	trail: Drone_Trail
	defer trail_release(&trail)
	problem := accept_drone(outcome, "0190a1b2-c3d4-4e5f-8a9b-0c1d2e3f4a5b", &trail)
	testing.expect_value(t, problem, "research drone failed: its outcome could not be stored")
	testing.expect_value(t, trail.count, 0)
	testing.expect_value(t, trail.ids[0], "")

	outcome.stored = true
	testing.expect_value(t, accept_drone(outcome, "0190a1b2-c3d4-4e5f-8a9b-0c1d2e3f4a5b", &trail), "")
	testing.expect_value(t, trail.count, 1)
	testing.expect_value(t, trail.ids[0], "0190a1b2-c3d4-4e5f-8a9b-0c1d2e3f4a5b")
	testing.expect_value(t, trail.outputs[0], "the finding")
	free_all(context.temp_allocator)
}
