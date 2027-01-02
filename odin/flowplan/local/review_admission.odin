package local

import fp ".."

// Validate the complete graph before a guarded runner can issue a ticket.
// Roles are explicit step indices in verify, review, repair, accept order.
review_shape_valid :: proc(p: ^fp.Plan, roles: [4]fp.Step_Index) -> bool {
 s, ok := fp.summary(p)
 if !ok || !s.explicit_limit || s.steps != 5 || s.agents != 4 {return false}
 for role, i in roles {
  if role == s.entry {return false}
  for j in 0..<i {if role == roles[j] {return false}}
  st, found := fp.step(p, role)
  if !found || st.role != .Ordinary || st.advisory_size != 0 {return false}
  n, valid := fp.node(p, st.node)
  if !valid || n.kind != .Agent {return false}
 }
 entry, found := fp.step(p, s.entry)
 if !found || entry.role != .Ordinary || entry.route != .Local || entry.advisory_size != 0 {return false}
 n, valid := fp.node(p, entry.node)
 if !valid || n.kind != .Literal {return false}
 edge, exists := fp.edge(p, entry.first)
 if !exists || edge.destination != roles[0] {return false}
 for role, i in roles {
  st, _ := fp.step(p, role)
  if i == 3 {if st.route != .Finish {return false}; continue}
  if i == 1 {
   if st.route != .Branch {return false}
   a, aok := fp.edge(p, st.first)
   b, bok := fp.edge(p, fp.Edge_Index(u32(st.first)+1))
   if !aok || !bok || a.destination != roles[3] || b.destination != roles[2] {return false}
  } else {
   if st.route != .Local {return false}
   e, eok := fp.edge(p, st.first)
   target := roles[1] if i == 0 else roles[0]
   if !eok || e.destination != target {return false}
  }
 }
 return true
}
