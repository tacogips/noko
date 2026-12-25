#+test
package flowplan

import "core:testing"

@(private)
schema_fixture :: proc(t: ^testing.T, input: string, s: ^Schema, pool: []u8, tape: []Token) -> bool {
	bytes := transmute([]u8)input
	result := scan(bytes,pool,tape)
	testing.expect_value(t,result.code,.None)
	if result.code != .None {return false}
	s^ = {source=bytes,pool=pool,tape=tape[:result.count]}
	return schema_check(s)
}

@(test)
example_to_layers :: proc(t: ^testing.T) {
	s: Schema
	pool: [4096]u8
	tape: [512]Token
	m: Merged
	if !testing.expect(t,schema_fixture(t,#load("../../examples/workflows/fanout.json",string),&s,pool[:],tape[:])) {return}
	testing.expect(t,!s.extended)
	testing.expect_value(t,merge_layers(s.layers[:s.definitions],s.tape[0].end-1,&m).code,.None)
	testing.expect_value(t,m.entry.decl.id,"start")
	testing.expect_value(t,m.nodes.count,2)
	testing.expect_value(t,m.steps.count,3)
	testing.expect_value(t,m.edge_count,1)
	testing.expect_value(t,m.steps.rows[2].decl.id,"end")
	testing.expect_value(t,s.tape[m.transitions[0].token].kind,.Object)
}

@(test)
overlay_to_layers :: proc(t: ^testing.T) {
	s: Schema
	pool: [4096]u8
	tape: [512]Token
	m: Merged
	source :: `{
	  "format":"noko-plan-1","id":"root","extends":"parent","maxIssues":256,
	  "nodes":[{"id":"w","kind":"agent","role":"reviewer","requires":["local"]}],
	  "steps":[{"id":"work","nodeId":"w","input":{"kind":"prefix","value":{"param":"p"}},
	            "failurePolicy":{"kind":"advisory","text":"failed"}}],
	  "bases":[{"id":"parent","nodes":[{"id":"start","kind":"literal","text":"go"},{"id":"w","kind":"pass"}],
	            "entryStepId":"seed","steps":[{"id":"seed","nodeId":"start"},{"id":"work","nodeId":"w"}],
	            "parameters":[{"name":"p","type":"text","default":"文"}],
	            "transitions":[{"fromStepId":"seed","target":{"kind":"local","toStepId":"work"}}]}]
	}`
	if !testing.expect(t,schema_fixture(t,source,&s,pool[:],tape[:])) {return}
	testing.expect_value(t,s.param_count,1)
	testing.expect_value(t,merge_layers(s.layers[:s.definitions],s.tape[0].end-1,&m).code,.None)
	testing.expect_value(t,m.nodes.count,2)
	testing.expect_value(t,m.nodes.rows[1].origin.layer,0)
	testing.expect_value(t,m.steps.rows[0].origin.layer,1)
	testing.expect_value(t,m.steps.rows[1].origin.layer,0)
	testing.expect_value(t,m.entry.decl.id,"seed")
	testing.expect_value(t,m.transitions[0].layer,1)
}

@(test)
closed_schema :: proc(t: ^testing.T) {
	s: Schema
	pool: [4096]u8
	tape: [512]Token
	for c in ([]struct{source: string, code: type_of(Schema_Error{}.code)}{
		{`{"id":"a","\u0069d":"b"}`,.Duplicate_Key},
		{`{"format":"noko-local-v1","bases":[]}`,.Unsupported},
		{`{"format":"noko-plan-1","id":"a","maxIssues":1e1}`,.Invalid_Value},
		{`{"format":"noko-plan-1","id":"a","maxIssues":257}`,.Invalid_Value},
		{`{"format":"noko-plan-1","id":"a","maxIssues":0}`,.Invalid_Value},
		{`{"format":"noko-plan-1","id":"a","steps":[{"id":"x","nodeId":"y","input":{"kind":"incoming","value":"x"}}]}`,.Unsupported},
		{`{"format":"noko-plan-1","id":"a","nodes":[{"id":"x","kind":"pass"}],"bases":[{"id":"b","nodes":[{"id":"x","kind":"literal","text":" "}]}]}`,.Invalid_Text},
		{`{"format":"noko-plan-1","id":"a","requires":["x","x"]}`,.Duplicate_Id},
		{`{"format":"noko-plan-1","id":"a","nodes":[{"id":"x","kind":"literal"}]}`,.Missing_Field},
		{`{"format":"noko-plan-1","id":"a","transitions":[{"fromStepId":"a","target":{"kind":"fanout","targetStepId":"b","joinStepId":"c","fanoutDecl":{"items":["x"],"concurrency":2}}}]}`,.Invalid_Value},
		{`{"format":"noko-plan-1","id":"a","transitions":[{"fromStepId":"a","target":{"kind":"local","toStepId":"b","otherwise":false}}]}`,.Invalid_Value},
	}) {
		testing.expect(t,!schema_fixture(t,c.source,&s,pool[:],tape[:]))
		testing.expect_value(t,s.err.code,c.code)
	}
}

// The root occupies one definition slot. An overflowing malformed base must
// report the dimension limit before inspecting that base's fields.
@(test)
definition_limit_precedes_overflowing_base_fields :: proc(t: ^testing.T) {
 s: Schema
 pool: [4096]u8
 tape: [512]Token
 source :: `{"format":"noko-plan-1","id":"root","bases":[{"id":"b0"},{"id":"b1"},{"id":"b2"},{"id":"b3"},{"id":"b4"},{"id":"b5"},{"id":"b6"},{"id":"b7"},{"id":"b8"},{"id":"b9"},{"id":"b10"},{"id":"b11"},{"id":"b12"},{"id":"b13"},{"id":"b14"},{"unknown":true}]}`
 testing.expect(t, !schema_fixture(t, source, &s, pool[:], tape[:]))
 testing.expect_value(t, s.err.code, .Count_Limit)
 testing.expect_value(t, s.tape[s.err.token].kind, .Object)
}
