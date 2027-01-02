#+test
package runstore

import rs "../runstate"
import fc "../flowcore"
import "core:sys/posix"
import "core:testing"

derived_store_json :: `{"format":"noko-local-v1","id":"test","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"child","kind":"agent"},{"id":"join","kind":"pass"}],"steps":[{"id":"start","nodeId":"seed"},{"id":"each","nodeId":"child"},{"id":"end","nodeId":"join"}],"transitions":[{"fromStepId":"start","target":{"kind":"fanout","targetStepId":"each","joinStepId":"end","fanoutDecl":{"items":["left"],"concurrency":1}}}]}`

@(private)
derived_store_step :: proc(p: ^fc.Plan, id: string) -> u32 {
 for i in 0..<p.n_steps {
  if fc.plan_step_id(p, u32(i)) == id {return u32(i)}
 }
 return 0
}

@(private)
derived_store_header :: proc(seed: rs.Seed) -> rs.Header {
 h := rs.Header{identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = 4, deadline_ms = 1000000}
 commitment, _ := rs.seed_commitment(h.identity, seed)
 h.identity.policy = rs.derived_policy(seed.manifest, seed.grant, commitment)
 return h
}

// A worker wave child. Creation selects the seeded image, an appended
// reservation uses serial 2, and only the same seed reopens it.
@(test)
derived_wave_create_append_and_reopen_bind_the_seed :: proc(t: ^testing.T) {
 owner: Owner
 token: u64
 root, _, ok := coverage_root(t, &owner, &token, "dwv")
 if !ok {return}
 defer close(&owner, token)
 defer posix.unlinkat(root, "owner.lock", {})
 defer posix.unlinkat(root, "0000000000000007/journal", {})
 defer posix.unlinkat(root, "0000000000000007", {.REMOVEDIR})
 defer posix.close(root)
 plan, code := fc.plan_compile(transmute([]u8)string(derived_store_json), context.allocator)
 if !testing.expect(t, code == .None && plan != nil) {return}
 defer fc.plan_release(&plan)
 seed := rs.Seed{kind = .Wave, step = derived_store_step(plan, "start"), manifest = {0 = 7}, grant = {0 = 8}}
 h := derived_store_header(seed)
 binding := Binding{plan = plan, identity = h.identity}
 a, b, saved := new(rs.Workspace), new(rs.Workspace), new(rs.Workspace)
 defer {free(a); free(b); free(saved)}
 created, stamp := create_derived(&owner, token, h, binding, seed, a)
 if !testing.expect(t, created.status.reason == .None && created.revision == 1 && stamp.revision == 1) {return}
 testing.expect(t, a.scheduler.used == 1 && a.scheduler.has_wave && !a.scheduler.has_ready && a.active_n == 0)
 saved^ = a^
 cmd := rs.Command{event = {op = .Reserve}}
 d := rs.prepare(a, plan, h.identity, 1, {now_ms = 5}, cmd, b)
 if !testing.expect(t, d.status == .Prepared) {return}
 appended, stamp2 := append(&owner, token, stamp, a, binding, {now_ms = 5}, cmd, d.record, nil, nil, b)
 if !testing.expect(t, appended.status.reason == .None && stamp2.revision == 2) {return}
 testing.expect(t, b.active_n == 1 && b.active[0].key.ticket.serial == 2 && b.active[0].key.ticket.wave == 1)

 head, rstamp, status := rebuild_derived(&owner, token, h, binding, seed, 0, {}, nil, nil, a, b)
 if !testing.expect(t, status.reason == .None && head != nil) {return}
 testing.expect(t, head.revision == 2 && head.active_n == 1 && head.active[0].key.ticket.serial == 2 && rstamp.digest == stamp2.digest)
 // Plain reopen never replays a derived journal with entry state.
 head, _, status = rebuild(&owner, token, h, binding, 0, {}, nil, nil, a, b)
 testing.expect(t, status.reason == .Corrupt && head == nil && a.revision == 0 && b.revision == 0)
 // Corrupted seed evidence fails closed.
 for variant in 0..<3 {
  bad := seed
  switch variant {
  case 0: bad.manifest[0] = 9
  case 1: bad.grant[0] = 9
  case 2: bad = {kind = .Ready, step = seed.step, manifest = seed.manifest, grant = seed.grant}
  }
  head, _, status = rebuild_derived(&owner, token, h, binding, bad, 0, {}, nil, nil, a, b)
  testing.expectf(t, status.reason == .Corrupt && head == nil && a.revision == 0 && b.revision == 0, "corrupted seed %d", variant)
 }
 head, _, status = rebuild_derived(&owner, token, h, binding, seed, 0, {}, nil, nil, a, b)
 testing.expect(t, status.reason == .None && head != nil && head.revision == 2)
}

// A non worker child carries verified input. A changed input is refused and
// the committed reservation view returns the bound bytes.
@(test)
derived_ready_input_is_bound_on_reopen :: proc(t: ^testing.T) {
 owner: Owner
 token: u64
 root, _, ok := coverage_root(t, &owner, &token, "drd")
 if !ok {return}
 defer close(&owner, token)
 defer posix.unlinkat(root, "owner.lock", {})
 defer posix.unlinkat(root, "0000000000000007/journal", {})
 defer posix.unlinkat(root, "0000000000000007", {.REMOVEDIR})
 defer posix.close(root)
 plan, code := fc.plan_compile(transmute([]u8)string(derived_store_json), context.allocator)
 if !testing.expect(t, code == .None && plan != nil) {return}
 defer fc.plan_release(&plan)
 input := "carried"
 seed := rs.Seed{kind = .Ready, step = derived_store_step(plan, "end"), input = transmute([]u8)input, manifest = {0 = 7}, grant = {0 = 8}}
 h := derived_store_header(seed)
 binding := Binding{plan = plan, identity = h.identity}
 a, b := new(rs.Workspace), new(rs.Workspace)
 defer {free(a); free(b)}
 created, stamp := create_derived(&owner, token, h, binding, seed, a)
 if !testing.expect(t, created.status.reason == .None && stamp.revision == 1) {return}
 testing.expect(t, a.scheduler.used == 0 && a.scheduler.has_ready && a.scheduler.ready == seed.step)
 cmd := rs.Command{event = {op = .Reserve}}
 d := rs.prepare(a, plan, h.identity, 1, {now_ms = 5}, cmd, b)
 if !testing.expect(t, d.status == .Prepared) {return}
 appended, stamp2 := append(&owner, token, stamp, a, binding, {now_ms = 5}, cmd, d.record, nil, nil, b)
 if !testing.expect(t, appended.status.reason == .None && stamp2.revision == 2) {return}
 head, _, status := rebuild_derived(&owner, token, h, binding, seed, 0, {}, nil, nil, a, b)
 if !testing.expect(t, status.reason == .None && head != nil) {return}
 kind, view, live := rs.reservation_input(head, plan, head.active[0].key)
 testing.expect(t, live && kind == .Pass && view == input && head.active[0].key.ticket.serial == 1)
 changed := "carrier"
 bad := seed
 bad.input = transmute([]u8)changed
 head, _, status = rebuild_derived(&owner, token, h, binding, bad, 0, {}, nil, nil, a, b)
 testing.expect(t, status.reason == .Corrupt && head == nil && a.revision == 0 && b.revision == 0)
}

// A refused seed publishes nothing and does not consume the identifier.
@(test)
derived_create_refusal_keeps_the_identifier_free :: proc(t: ^testing.T) {
 owner: Owner
 token: u64
 root, _, ok := coverage_root(t, &owner, &token, "drf")
 if !ok {return}
 defer close(&owner, token)
 defer posix.unlinkat(root, "owner.lock", {})
 defer posix.unlinkat(root, "0000000000000007/journal", {})
 defer posix.unlinkat(root, "0000000000000007", {.REMOVEDIR})
 defer posix.close(root)
 plan, code := fc.plan_compile(transmute([]u8)string(derived_store_json), context.allocator)
 if !testing.expect(t, code == .None && plan != nil) {return}
 defer fc.plan_release(&plan)
 seed := rs.Seed{kind = .Wave, step = derived_store_step(plan, "start"), manifest = {0 = 7}, grant = {0 = 8}}
 h := derived_store_header(seed)
 binding := Binding{plan = plan, identity = h.identity}
 a := new(rs.Workspace)
 defer free(a)
 bad := seed
 bad.grant[0] = 9
 a.revision = 42
 refused, refused_stamp := create_derived(&owner, token, h, binding, bad, a)
 info: posix.stat_t
 testing.expect(t, refused.status.reason == .Invalid && refused.status.phase == .Validate && refused_stamp == (Stamp{}))
 testing.expect(t, a.revision == 0 && !owner.poisoned && owner.workspace == nil)
 testing.expect(t, posix.fstatat(root, "0000000000000007", &info, {.SYMLINK_NOFOLLOW}) != .OK)
 created, stamp := create_derived(&owner, token, h, binding, seed, a)
 testing.expect(t, created.status.reason == .None && stamp.revision == 1)
}

// Loss before and after selection. The reservation stays permanent, and a
// selected image reopens only through the same seed.
@(test)
derived_interrupted_creation_resolves_without_entry_fallback :: proc(t: ^testing.T) {
 plan, code := fc.plan_compile(transmute([]u8)string(derived_store_json), context.allocator)
 if !testing.expect(t, code == .None && plan != nil) {return}
 defer fc.plan_release(&plan)
 seed := rs.Seed{kind = .Wave, step = derived_store_step(plan, "start"), manifest = {0 = 7}, grant = {0 = 8}}
 h := derived_store_header(seed)
 binding := Binding{plan = plan, identity = h.identity}
 a, b := new(rs.Workspace), new(rs.Workspace)
 defer {free(a); free(b)}
 {
  owner: Owner
  token: u64
  root, _, rooted := coverage_root(t, &owner, &token, "dsy")
  if !rooted {return}
  defer close(&owner, token)
  defer posix.unlinkat(root, "owner.lock", {})
  defer posix.unlinkat(root, "0000000000000007/pending", {})
  defer posix.unlinkat(root, "0000000000000007", {.REMOVEDIR})
  defer posix.close(root)
  checked := seed
  failed, failed_stamp := create_internal(&owner, token, h, binding, a, nil, nil, nil, fault_sync_io, &checked)
  testing.expect(t, failed.status.reason == .IO && failed.revision == 1 && failed_stamp == (Stamp{}) && !owner.poisoned)
  outcome, status := resolve_initial(&owner, token, h.identity, failed.digest)
  testing.expect(t, outcome == .Unresolved && status.reason == .Incomplete)
  head, _, rebuilt := rebuild_derived(&owner, token, h, binding, seed, 0, {}, nil, nil, a, b)
  testing.expect(t, rebuilt.reason == .Incomplete && head == nil)
  again, again_stamp := create_derived(&owner, token, h, binding, seed, a)
  testing.expect(t, again.status.reason != .None && again_stamp == (Stamp{}))
 }
 {
  owner: Owner
  token: u64
  root, _, rooted := coverage_root(t, &owner, &token, "dsa")
  if !rooted {return}
  defer posix.unlinkat(root, "owner.lock", {})
  defer posix.unlinkat(root, "0000000000000007/journal", {})
  defer posix.unlinkat(root, "0000000000000007", {.REMOVEDIR})
  defer posix.close(root)
  checked := seed
  failed, failed_stamp := create_internal(&owner, token, h, binding, a, nil, nil, fault_select_after_rename, nil, &checked)
  testing.expect(t, failed.status.reason == .Unknown_Commit && failed.revision == 1 && failed_stamp == (Stamp{}) && owner.poisoned)
  testing.expect(t, close(&owner, token).reason == .None)
  owner = {}
  root_meta, meta_ok := fd_metadata(i32(root))
  testing.expect(t, meta_ok)
  token2, acquired := acquire(&owner, i32(root), root_meta.device, root_meta.inode)
  if !testing.expect(t, acquired.reason == .None) {return}
  defer close(&owner, token2)
  outcome, status := resolve_initial(&owner, token2, h.identity, failed.digest)
  testing.expect(t, outcome == .Selected && status.reason == .None && status.revision == 1)
  head, rstamp, rebuilt := rebuild_derived(&owner, token2, h, binding, seed, 0, {}, nil, nil, a, b)
  if !testing.expect(t, rebuilt.reason == .None && head != nil) {return}
  testing.expect(t, head.revision == 1 && head.scheduler.used == 1 && head.scheduler.has_wave && !head.scheduler.has_ready && rstamp.digest == failed.digest)
  bad := seed
  bad.manifest[0] = 9
  head, _, rebuilt = rebuild_derived(&owner, token2, h, binding, bad, 0, {}, nil, nil, a, b)
  testing.expect(t, rebuilt.reason == .Corrupt && head == nil)
 }
}
