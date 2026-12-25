#+test
package flowplan

import "core:fmt"
import "core:strings"
import "core:testing"

@(private)
check_graph :: proc(t: ^testing.T, input: string, expected: Graph_Code, graph: ^Graph) -> bool {
	p, err := prepare(transmute([]u8)input,nil,context.allocator)
	defer discard(&p)
	if !testing.expect_value(t,err.phase,.None) {return false}
	failure := resolve_graph(p,graph)
	if !testing.expect_value(t,failure.code,expected) {return false}
	if expected != .None {testing.expect(t,failure.offset < u32(len(input)))}
	return true
}

@(test)
graph_fanout :: proc(t: ^testing.T) {
	g: Graph
	if !check_graph(t,#load("../../examples/workflows/fanout.json",string),.None,&g) {return}
	testing.expect_value(t,g.steps[0].route,.Fanout)
	testing.expect_value(t,g.steps[1].role,.Worker)
	testing.expect_value(t,g.steps[2].role,.Join)
	testing.expect_value(t,g.steps[1].incoming,4096)
	testing.expect_value(t,g.steps[2].incoming,196633)
	testing.expect_value(t,g.edges[0].count,2)
	testing.expect_value(t,g.edges[0].concurrency,2)
}

@(private)
BRANCH_ROOT :: `{"format":"noko-plan-1","id":"r","entryStepId":"a",
"nodes":[{"id":"n","kind":"literal","text":"go"},{"id":"p","kind":"pass"}],
"steps":[{"id":"a","nodeId":"n"},{"id":"b","nodeId":"p"},{"id":"c","nodeId":"p"}],`

@(private)
YES :: `{"fromStepId":"a","target":{"kind":"local","toStepId":"b","equals":"go"}}`

@(private)
NO :: `{"fromStepId":"a","target":{"kind":"local","toStepId":"c","otherwise":true}}`

@(private)
WAVE :: `{"fromStepId":"a","target":{"kind":"fanout","targetStepId":"b","joinStepId":"c","fanoutDecl":{"items":["a"],"concurrency":1}}}`

@(test)
graph_normalize_branch :: proc(t: ^testing.T) {
	g: Graph
	for i in 0..<2 {
		input := fmt.aprintf("%s\"transitions\":[%s,%s]}",BRANCH_ROOT,YES if i == 0 else NO,NO if i == 0 else YES)
		defer delete(input)
		if !check_graph(t,input,.None,&g) {return}
		testing.expect_value(t,g.steps[0].route,.Branch)
		testing.expect_value(t,g.edges[0].ordinal,u32(i))
		testing.expect_value(t,g.edges[0].destination,Step_Index(1))
		testing.expect_value(t,g.edges[1].destination,Step_Index(2))
		testing.expect_value(t,g.steps[1].incoming,2)
		testing.expect_value(t,g.steps[2].incoming,2)
	}
}

@(test)
graph_rejection_order :: proc(t: ^testing.T) {
	g: Graph
	cases := []struct{edges: string, want: Graph_Code}{
		{"",.Unreachable},
		{YES,.Invalid_Guard},
		{YES+","+YES,.Invalid_Guard},
		{NO+","+NO,.Invalid_Guard},
		{NO+","+WAVE,.Ambiguous_Route},
		{YES+","+NO+","+YES,.Ambiguous_Route},
		{YES+","+NO+","+YES+`,{"fromStepId":"absent","target":{"kind":"local","toStepId":"a"}}`,.Missing_Source},
		{YES+`,{"fromStepId":"a","target":{"kind":"local","toStepId":"b","otherwise":true}}`,.Invalid_Guard},
		{`{"fromStepId":"a","target":{"kind":"local","toStepId":"none"}}`,.Missing_Target},
		{`{"fromStepId":"b","target":{"kind":"local","toStepId":"b"}}`,.Cycle},
		{WAVE+`,{"fromStepId":"b","target":{"kind":"local","toStepId":"a"}}`,.Role_Conflict},
		{WAVE+`,{"fromStepId":"c","target":{"kind":"local","toStepId":"b"}}`,.Role_Conflict},
		{WAVE+`,{"fromStepId":"c","target":{"kind":"local","toStepId":"a"}}`,.Cycle},
	}
	for c in cases {
		input := fmt.aprintf("%s\"transitions\":[%s]}",BRANCH_ROOT,c.edges)
		defer delete(input)
		check_graph(t,input,c.want,&g)
	}
}

@(test)
graph_budget_cycle_and_limits :: proc(t: ^testing.T) {
	g: Graph
	input := BRANCH_ROOT+`"maxIssues":256,"transitions":[`+WAVE+`,{"fromStepId":"c","target":{"kind":"local","toStepId":"a"}}]}`
	if check_graph(t,input,.None,&g) {testing.expect_value(t,g.max_issues,256)}
	check_graph(t,BRANCH_ROOT+`"maxIssues":1,"transitions":[{"fromStepId":"a","target":{"kind":"local","toStepId":"a"}}]}`,.Unreachable,&g)
	base :: `{"format":"noko-plan-1","id":"r","entryStepId":"a",
	"nodes":[{"id":"n","kind":"literal","text":"start"},{"id":"p","kind":"pass"},{"id":"g","kind":"agent"}],
	"steps":[{"id":"a","nodeId":"n"},{"id":"b","nodeId":"p"},{"id":"c","nodeId":"g",`
	for c in ([]struct{fields: string,want: Graph_Code}{
		{`"input":{"kind":"prefix","value":"x"}`,.Projection_Limit},
		{`"input":{"kind":"constant","value":"x"}`,.None},
		{`"failurePolicy":{"kind":"advisory","text":"fallback"}`,.Invalid_Policy},
	}) {
		json := fmt.aprintf("%s%s}],\"transitions\":[%s]}",base,c.fields,WAVE)
		defer delete(json)
		check_graph(t,json,c.want,&g)
	}
	check_graph(t,`{"format":"noko-plan-1","id":"r","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"go"}],
	"steps":[{"id":"s","nodeId":"n","input":{"kind":"incoming"}}],
	"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"s"}}]}`,.Unsupported,&g)
}

// Cross-check the reviewed Lean branch vectors through compile and route.
@(test)
lean_branch_public_vectors :: proc(t: ^testing.T) {
 eq :: `{"fromStepId":"a","target":{"kind":"local","toStepId":"b","equals":"green"}}`
 other :: `{"fromStepId":"a","target":{"kind":"local","toStepId":"c","otherwise":true}}`
 for reverse in ([]bool{false, true}) {
  source := fmt.aprintf("%s\"transitions\":[%s,%s]}", BRANCH_ROOT, eq if !reverse else other, other if !reverse else eq)
  p, d := compile(transmute([]u8)source, nil, context.allocator)
  delete(source)
  if !testing.expect_value(t, d.code, .None) {return}
  for c in ([]struct{value: string, target: Step_Index}{{"green",1},{"red",2}}) {
   result, diagnostic := route(&p, 0, c.value)
   testing.expect_value(t, diagnostic.code, .None)
   next, ok := result.(Next)
   testing.expect(t, ok)
   if ok {testing.expect_value(t, next.step, c.target)}
  }
  release(&p)
 }
 for edges in ([]string{
  eq+`,{"fromStepId":"a","target":{"kind":"local","toStepId":"c","equals":"red"}}`,
  other+`,{"fromStepId":"a","target":{"kind":"local","toStepId":"b","otherwise":true}}`,
  eq+`,{"fromStepId":"a","target":{"kind":"local","toStepId":"b","otherwise":true}}`,
 }) {
  source := fmt.aprintf("%s\"transitions\":[%s]}", BRANCH_ROOT, edges)
  p, d := compile(transmute([]u8)source, nil, context.allocator)
  delete(source)
  testing.expect_value(t, d.code, .Invalid_Guard)
  testing.expect(t, p == nil)
  release(&p)
 }
}

// Graph-phase precedence ladder through public compile. One workflow carries
// four faults; removing each winner exposes the next in the reviewed order:
// explicit input on a non-agent, then cycle, then unreachable, then the
// overflowing join projection. Removing all four compiles.
@(test)
compile_graph_precedence_ladder :: proc(t: ^testing.T) {
 head :: `{"format":"noko-plan-1","id":"r","entryStepId":"s","nodes":[{"id":"lit","kind":"literal","text":"go"},{"id":"p","kind":"pass"},{"id":"a","kind":"agent"}],"steps":[`
 wave :: `{"fromStepId":"s","target":{"kind":"fanout","targetStepId":"w","joinStepId":"j","fanoutDecl":{"items":["a"],"concurrency":1}}}`
 loop :: `{"fromStepId":"u","target":{"kind":"local","toStepId":"u"}}`
 cases := [?]struct{join, extra, step, loop: bool, want: Code}{
  {true, true, true, true, .Unsupported},
  {true, false, true, true, .Cycle},
  {true, false, true, false, .Unreachable},
  {true, false, false, false, .Projection_Limit},
  {false, false, false, false, .None},
 }
 for c in cases {
  b: strings.Builder
  strings.builder_init(&b, context.allocator)
  strings.write_string(&b, head)
  strings.write_string(&b, `{"id":"s","nodeId":"lit"},{"id":"w","nodeId":"p"},{"id":"j","nodeId":"a"`)
  if c.join {strings.write_string(&b, `,"input":{"kind":"prefix","value":"x"}`)}
  strings.write_string(&b, `},{"id":"e","nodeId":"p"}`)
  if c.step {
   strings.write_string(&b, `,{"id":"u","nodeId":"p"`)
   if c.extra {strings.write_string(&b, `,"input":{"kind":"incoming"}`)}
   strings.write_string(&b, "}")
  }
  strings.write_string(&b, `],"transitions":[`)
  strings.write_string(&b, wave)
  strings.write_string(&b, `,{"fromStepId":"j","target":{"kind":"local","toStepId":"e"}}`)
  if c.loop {strings.write_string(&b, ","); strings.write_string(&b, loop)}
  strings.write_string(&b, "]}")
  source := strings.to_string(b)
  defer delete(source)
  p, d := compile(transmute([]u8)source, nil, context.allocator)
  testing.expect_value(t, d.code, c.want)
  if c.want == .None {
   testing.expect(t, p != nil && d.phase == .None)
  } else {
   testing.expect(t, p == nil && d.phase == .Graph && !d.has_related)
   #partial switch c.want {
   case .Unsupported:
    first := strings.index(source, `"input"`)
    second := strings.index(source[first+1:], `"input"`) + first + 1
    testing.expect_value(t, d.at.offset, u32(second+len(`"input":`)))
    testing.expect(t, d.at.segments[0].field == "steps" && d.at.segments[1].index == 4 && d.at.segments[2].field == "input")
   case .Cycle, .Unreachable:
    testing.expect_value(t, d.at.offset, u32(strings.index(source, `{"id":"u"`)))
    testing.expect(t, d.at.segments[0].field == "steps" && d.at.segments[1].index == 4)
   case .Projection_Limit:
    testing.expect_value(t, d.at.offset, u32(strings.index(source, `"input":`) + len(`"input":`)))
    testing.expect(t, d.at.segments[0].field == "steps" && d.at.segments[1].index == 2 && d.at.segments[2].field == "input")
   case: testing.expect(t, false)
   }
  }
  release(&p)
 }
}
