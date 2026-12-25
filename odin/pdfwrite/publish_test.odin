#+test
package pdfwrite

import "core:testing"

@(private = "file")
run :: proc(inputs: []Pub_Input) -> Pub_State {
	s := pub_init()
	for i in inputs {
		s = pub_step(s, i)
	}
	return s
}

@(test)
test_publish_commits_only_a_full_batch :: proc(t: ^testing.T) {
	begin := Pub_Input{op = .Begin, parts = 2, ok = true}
	part := Pub_Input{op = .Part, ok = true}
	seal := Pub_Input{op = .Seal, ok = true}

	full := run({begin, part, part, seal})
	testing.expect_value(t, full.phase, Pub_Phase.Sealed)
	testing.expect(t, full.may_commit)

	short := run({begin, part, seal})
	testing.expect_value(t, short.err, Pub_Err.Short_Batch)
	testing.expect(t, !short.may_commit && short.stage_exists)

	refused := run({begin, part, part, seal, {op = .Commit, ok = false}})
	testing.expect_value(t, refused.err, Pub_Err.Collision)
	testing.expect(t, !refused.committed)

	residue := pub_step(refused, {op = .Clean, ok = false})
	testing.expect(t, residue.stage_exists)
	cleaned := pub_step(refused, {op = .Clean, ok = true})
	testing.expect(t, !cleaned.stage_exists)
	testing.expect_value(t, cleaned.err, Pub_Err.Collision)

	late := run({begin, part, part, seal, {op = .Commit, ok = true}, {op = .Report, ok = false}})
	testing.expect(t, late.committed)
	testing.expect_value(t, late.err, Pub_Err.Report_Failed)
}
