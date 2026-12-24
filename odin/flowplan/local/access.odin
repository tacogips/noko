package local

// Whether a route can express the access level of the plan's agent nodes. Pure:
// used before any callback, child, store entry or provider process.

import fp ".."
import fr "../../flowrun"
import "../../agentaccess"

@(private)
node_refusal :: proc(n: fp.Node_View, g: ^fr.Grant) -> (r: fr.Access_Refusal) {
 if n.kind == .Agent && !fr.route_expresses(g.route, n.access.level) {
  return {true, n.id, fr.route_name(g.route), n.access.level}
 }
 return
}

// Every agent node against one grant; the first refused node wins. `node` borrows
// the plan.
access_refusal :: proc(p: ^fp.Plan, g: ^fr.Grant) -> (r: fr.Access_Refusal) {
 s, ok := fp.summary(p)
 if !ok || g == nil {return}
 for i in 0..<s.nodes {
  n, found := fp.node(p, fp.Node_Index(i))
  if !found {continue}
  if r = node_refusal(n, g); r.refused {return}
 }
 return
}

// The node of one selected step only.
step_access_refusal :: proc(p: ^fp.Plan, ordinal: fp.Step_Index, g: ^fr.Grant) -> (r: fr.Access_Refusal) {
 st, found := fp.step(p, ordinal)
 if !found || g == nil {return}
 n, ok := fp.node(p, st.node)
 if !ok {return}
 return node_refusal(n, g)
}

// The review controller runs an operator program with Noko's review protocol. It
// has no field for a level, so like HTTP an omitted value passes none and any
// stated value is an error.
review_access_refusal :: proc(p: ^fp.Plan) -> (r: fr.Access_Refusal) {
 s, ok := fp.summary(p)
 if !ok {return}
 for i in 0..<s.nodes {
  n, found := fp.node(p, fp.Node_Index(i))
  if found && n.kind == .Agent && n.access.source == agentaccess.Source.Stated {
   return {true, n.id, "review-controller", n.access.level}
  }
 }
 return
}

@(private)
access_diagnostic :: proc(p: ^fp.Plan, node: string) -> (d: fp.Diagnostic) {
 d.code, d.phase = .Unsupported_Access, .Admission
 if i, ok := fp.find_node(p, node); ok {
  if n, found := fp.node(p, i); found {d.at = n.at}
 }
 return
}
