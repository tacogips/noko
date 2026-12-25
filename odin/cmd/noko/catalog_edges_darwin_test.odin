#+test
package main

// Edge cases for the durable catalog selection that the other catalog tests do
// not pin: every rights combination, exact owner counts over repeated cycles,
// a selected copy that outlives an update and a historical delete, and
// allocation accounting after the copy. Everything runs over the real owner and
// the real adapter callbacks in a private temporary catalog.

import catalog "../../catalog"
import clispec "../../catalog/clispec"
import runhost "../../runhost"
import "core:mem"
import "core:sys/posix"
import "core:testing"

@(private="file")
EDGE_SOURCE_V2 :: `{"format":"noko-local-v1","id":"demo","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"two"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`

@(private="file")
EDGE_ID :: "demo"

@(private="file")
EDGE_FIRST_SEQUENCE :: 1

@(private="file")
EDGE_CYCLES :: 3

@(private="file")
EDGE_AUTHOR :: catalog.Caller{principal = "alice", author = true, delete = true}

// Counts calls and releases through the host callbacks. It never launches.
@(private="file")
Edge_Issuer :: struct {
 calls: int,
 release_first: bool,
 result: catalog.Error,
}

@(private="file")
edge_issue :: proc(user: rawptr, view: Catalog_Durable_View, host: Catalog_Durable_Host) -> catalog.Error {
 s := (^Edge_Issuer)(user)
 s.calls += 1
 if s.release_first {
  if e := host.release(host.ctx); e != .None { return e }
 }
 return s.result
}

@(private="file")
edge_owner_is_free :: proc(t: ^testing.T, root: catalog.Verified_Root) {
 owner, err := catalog.open(root, .Existing, context.allocator)
 testing.expect(t, err == .None)
 if err == .None { testing.expect(t, catalog.close(&owner) == .None) }
}

// Applies one change under an owner the caller holds. Each call uses a new
// request key so no change is mistaken for a replay.
@(private="file")
edge_apply :: proc(t: ^testing.T, owner: ^catalog.Owner, request: u8, intent: catalog.Intent, source: string, expected_sequence: i64) -> bool {
 key: catalog.Request_ID
 key[0] = request
 items := [1]catalog.Change_Item{{id = EDGE_ID, bytes = transmute([]u8)source}}
 items[0].expected = catalog.Snapshot{authority = owner.root.authority, id = EDGE_ID, sequence = expected_sequence}
 receipt, e := catalog.apply(owner, EDGE_AUTHOR, key, catalog.Change{intent = intent, items = items[:], reason = "edge"}, context.allocator)
 testing.expect(t, e == .None)
 if e == .None { release_receipt(&receipt) }
 return e == .None
}

@(test)
catalog_edges_only_read_with_source_reaches_the_owner :: proc(t: ^testing.T) {
 f: Selection_Fixture
 if !open_selection_fixture(t, &f) { return }
 defer _ = posix.close(posix.FD(f.fd))
 key := catalog.Snapshot{authority = f.authority, id = EDGE_ID, sequence = EDGE_FIRST_SEQUENCE}
 admitted, refused := 0, 0
 for bits in 0 ..< 16 {
  rights := clispec.Rights{read = bits & 1 != 0, source = bits & 2 != 0, author = bits & 4 != 0, delete = bits & 8 != 0}
  s := Edge_Issuer{release_first = true}
  report: Catalog_Durable_Report
  e := catalog_durable_issue(f.root, rights, key, nil, {}, edge_issue, &s, &report, context.allocator)
  if rights.read && rights.source {
   // Extra authoring rights never change the selection path.
   admitted += 1
   testing.expect(t, e == .None && s.calls == 1 && report.selected && report.releases == 1)
  } else {
   // Refused before the owner opens, so no side effect is observable.
   refused += 1
   testing.expect(t, e == .Unauthorized && s.calls == 0 && !report.selected && report.releases == 0)
  }
  edge_owner_is_free(t, f.root)
 }
 testing.expect_value(t, admitted, 4)
 testing.expect_value(t, refused, 12)
 // The mapping the adapter uses is exactly Read plus Source.
 export := clispec.rights_of(.Export)
 testing.expect(t, export.read && export.source && !export.author && !export.delete)
}

@(test)
catalog_edges_adapter_cycles_hold_exactly_one_owner :: proc(t: ^testing.T) {
 f: Selection_Fixture
 if !open_selection_fixture(t, &f) { return }
 defer _ = posix.close(posix.FD(f.fd))
 for _ in 0 ..< EDGE_CYCLES {
  st := Catalog_Run_State{root = f.root, expected = catalog.Snapshot{authority = f.authority, id = EDGE_ID, sequence = EDGE_FIRST_SEQUENCE}}
  sel: runhost.Catalog_Selected
  testing.expect(t, catalog_run_begin(&st, &sel) == .Ok)
  // Exactly one owner is held, so a second opener is refused until release.
  other, oe := catalog.open(f.root, .Existing, context.allocator)
  testing.expect(t, oe == .Busy || oe == .In_Use)
  if oe == .None { _ = catalog.close(&other) }
  // A repeated begin neither takes a second owner nor drops the first.
  again: runhost.Catalog_Selected
  testing.expect(t, catalog_run_begin(&st, &again) == .Usage)
  testing.expect(t, st.opened && catalog_run_revalidate(&st) == .Ok)
  testing.expect(t, catalog_run_release(&st))
  testing.expect(t, !st.opened)
  edge_owner_is_free(t, f.root)
 }
 // A refused begin holds nothing and a release after it is a no-op.
 st := Catalog_Run_State{root = f.root, expected = catalog.Snapshot{authority = f.authority, id = EDGE_ID, sequence = EDGE_FIRST_SEQUENCE + 1}}
 sel: runhost.Catalog_Selected
 testing.expect(t, catalog_run_begin(&st, &sel) == .Conflict)
 testing.expect(t, catalog_run_release(&st) && !st.opened)
 edge_owner_is_free(t, f.root)
}

@(test)
catalog_edges_selected_copy_survives_update_and_historical_delete :: proc(t: ^testing.T) {
 f: Selection_Fixture
 if !open_selection_fixture(t, &f) { return }
 defer _ = posix.close(posix.FD(f.fd))
 v1 := catalog.Snapshot{authority = f.authority, id = EDGE_ID, sequence = EDGE_FIRST_SEQUENCE}
 st := Catalog_Run_State{root = f.root, expected = v1}
 sel: runhost.Catalog_Selected
 if !testing.expect(t, catalog_run_begin(&st, &sel) == .Ok) { return }
 // The host would copy here. This private copy stands for that staged copy.
 copied := make([]u8, len(sel.source))
 defer delete(copied)
 copy(copied, sel.source)
 testing.expect(t, string(copied) == SELECTION_SOURCE)

 // The fence permits an update by the held owner. The late check sees it,
 // while the selected bytes and key stay those of the first sequence.
 if !edge_apply(t, &st.owner, 2, .Update, EDGE_SOURCE_V2, EDGE_FIRST_SEQUENCE) {
  _ = catalog_run_release(&st)
  return
 }
 testing.expect(t, catalog_run_revalidate(&st) == .Conflict)
 testing.expect(t, string(st.selection.bytes) == SELECTION_SOURCE && st.selection.sequence == EDGE_FIRST_SEQUENCE)
 testing.expect(t, catalog.durable_key(&st.selection) == v1)
 testing.expect(t, catalog_run_release(&st))
 testing.expect(t, string(copied) == SELECTION_SOURCE)

 // The old sequence is stale now, whatever bytes remain stored for it.
 stale := Catalog_Run_State{root = f.root, expected = v1}
 testing.expect(t, catalog_run_begin(&stale, &sel) == .Conflict)
 testing.expect(t, !stale.opened)
 edge_owner_is_free(t, f.root)

 // Delete the updated head, which leaves a tombstone over the history.
 owner, oe := catalog.open(f.root, .Existing, context.allocator)
 if !testing.expect(t, oe == .None) { return }
 deleted := edge_apply(t, &owner, 3, .Delete, "", EDGE_FIRST_SEQUENCE + 1)
 testing.expect(t, catalog.close(&owner) == .None)
 if !deleted { return }
 for sequence in ([]i64{EDGE_FIRST_SEQUENCE + 1, EDGE_FIRST_SEQUENCE + 2}) {
  gone := Catalog_Run_State{root = f.root, expected = catalog.Snapshot{authority = f.authority, id = EDGE_ID, sequence = sequence}}
  testing.expect(t, catalog_run_begin(&gone, &sel) == .Missing)
  testing.expect(t, !gone.opened && catalog_run_release(&gone))
 }
 edge_owner_is_free(t, f.root)
 // Nothing that happened to the catalog reached the staged copy.
 testing.expect(t, string(copied) == SELECTION_SOURCE)
}

@(test)
catalog_edges_issue_frees_every_allocation_on_every_exit :: proc(t: ^testing.T) {
 f: Selection_Fixture
 if !open_selection_fixture(t, &f) { return }
 defer _ = posix.close(posix.FD(f.fd))
 good := catalog.Snapshot{authority = f.authority, id = EDGE_ID, sequence = EDGE_FIRST_SEQUENCE}
 stale := good
 stale.sequence += 1
 export := clispec.rights_of(.Export)
 Case :: struct {
  key: catalog.Snapshot,
  rights: clispec.Rights,
  issuer: Edge_Issuer,
  want: catalog.Error,
  calls: int,
 }
 cases := [?]Case{
  {good, export, {release_first = true}, .None, 1},
  {good, export, {}, .None, 1},
  {good, export, {result = .Conflict}, .Conflict, 1},
  {good, export, {release_first = true, result = .Corrupt}, .Corrupt, 1},
  {stale, export, {}, .Conflict, 0},
  {good, clispec.rights_of(.Run), {}, .Unauthorized, 0},
 }
 for c in cases {
  track: mem.Tracking_Allocator
  mem.tracking_allocator_init(&track, context.allocator)
  issuer := c.issuer
  report: Catalog_Durable_Report
  e := catalog_durable_issue(f.root, c.rights, c.key, nil, {}, edge_issue, &issuer, &report, mem.tracking_allocator(&track))
  testing.expect_value(t, e, c.want)
  testing.expect_value(t, issuer.calls, c.calls)
  // The selected copy and every owner buffer are returned after the issue.
  testing.expect_value(t, len(track.allocation_map), 0)
  testing.expect_value(t, len(track.bad_free_array), 0)
  // A refusal before the issuer never releases what it did not take.
  testing.expect_value(t, report.releases, c.calls)
  mem.tracking_allocator_destroy(&track)
  edge_owner_is_free(t, f.root)
 }
}
