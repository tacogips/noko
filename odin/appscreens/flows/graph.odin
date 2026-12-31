#+build darwin
// A workflow definition to the graph the canvas draws. No IO, no launch: the
// plan is compiled with the definition profile and released before returning.
package flows_screen

import "core:mem"
import "core:strings"

import flowcanvas "canvas"
import fp "../../flowplan"
import host "../../planhost"

@(private)
STEPS_UNREADABLE :: "The steps of this workflow cannot be read."

@(private)
step_kind :: proc(node: fp.Node_View) -> Step_Kind {
	switch node.kind {
	case .Literal: return .Text
	case .Pass: return .Pass
	case .Fail: return .Fail
	case .Command: return .Command
	case .Sleep: return .Wait
	case .Data: return .Data
	case .Container: return .Container
	case .Records: return .Records
	case .Plugin: return .Plugin
	case .Workflow: return .Workflow
	case .Git: return .Git
	case .Native: return .Native
	case .Media: return .Media
	case .Agent: return .Reviewer if node.role == .Reviewer else .Agent
	}
	return .Text
}

@(private)
step_part :: proc(role: fp.Step_Role) -> Step_Part {
	switch role {
	case .Ordinary: return .Plain
	case .Worker: return .Worker
	case .Join: return .Join
	}
	return .Plain
}

// Fills entry, world, steps and edges of graph from the source. Names are cloned
// into a, because the plan's are released here. False: nothing usable.
@(private)
graph_build :: proc(graph: ^Graph, source: []u8, a, scratch: mem.Allocator, inputs: host.Inputs = {}) -> bool {
	plan, diagnostic := host.open_inputs(source, inputs, host.definition_caps(), scratch)
	if diagnostic.code != .None {return false}
	defer fp.release(&plan)
	view, verr := new(host.View, scratch)
	if verr != nil {return false}
	if d := host.project(&plan, view); d.code != .None {return false}
	count := int(view.step_count)
	edge_count := int(view.edge_count)
	if count < 1 || count > flowcanvas.MAX_STEPS || edge_count > flowcanvas.MAX_EDGES {return false}
	steps, serr := make([]Step, count, a)
	edges, eerr := make([]flowcanvas.Edge, edge_count, a)
	places, perr := make([]flowcanvas.Place, count, scratch)
	if serr != nil || eerr != nil || perr != nil {return false}
	for i in 0 ..< count {
		st, found := fp.step(&plan, fp.Step_Index(i))
		if !found {return false}
		node, has := fp.node(&plan, st.node)
		if !has {return false}
		name, err := strings.clone(st.id, a)
		if err != nil {return false}
		steps[i] = {name = name, kind = step_kind(node), part = step_part(st.role)}
	}
	for i in 0 ..< edge_count {
		if view.edge_from[i] >= u32(count) || view.edge_to[i] >= u32(count) {return false}
		edges[i] = {from = u16(view.edge_from[i]), to = u16(view.edge_to[i])}
	}
	world, ok := flowcanvas.layout(count, int(view.entry), edges, places)
	if !ok {return false}
	for &s, i in steps {s.place = places[i]}
	graph.entry, graph.world, graph.steps, graph.edges = int(view.entry), world, steps, edges
	return true
}
