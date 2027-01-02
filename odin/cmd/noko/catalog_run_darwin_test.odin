#+test
package main

import catalog "../../catalog"
import runhost "../../runhost"
import "core:testing"
import "core:sys/posix"

@(test)
catalog_run_status_keeps_distinct_classes :: proc(t: ^testing.T) {
 testing.expect(t, catalog_run_status(.None) == .Ok)
 testing.expect(t, catalog_run_status(.Invalid_Input) == .Usage)
 testing.expect(t, catalog_run_status(.Unauthorized) == .Unauthorized)
 testing.expect(t, catalog_run_status(.Conflict) == .Conflict)
 testing.expect(t, catalog_run_status(.Missing) == .Missing)
 testing.expect(t, catalog_run_status(.Busy) == .Busy)
 testing.expect(t, catalog_run_status(.Damaged_Snapshot) == .Corrupt)
 testing.expect(t, catalog_run_status(.Out_Of_Memory) == .Out_Of_Memory)
 testing.expect(t, catalog_run_status(.Write_Failed) == .Io)
}

@(test)
catalog_run_nested_uses_whole_components :: proc(t: ^testing.T) {
 testing.expect(t, catalog_run_nested("/a/b", "/a/b"))
 testing.expect(t, catalog_run_nested("/a/b/c", "/a/b"))
 testing.expect(t, catalog_run_nested("/a/b", "/a/b/c"))
 testing.expect(t, catalog_run_nested("/", "/a"))
 testing.expect(t, !catalog_run_nested("/a/bc", "/a/b"))
 testing.expect(t, !catalog_run_nested("/x/y", "/a/b"))
}

@(test)
catalog_run_callbacks_release_once_and_borrow_exact_bytes :: proc(t: ^testing.T) {
 f: Selection_Fixture
 if !open_selection_fixture(t, &f) { return }
 defer _ = posix.close(posix.FD(f.fd))
 st := Catalog_Run_State{root = f.root, expected = catalog.Snapshot{authority = f.authority, id = "demo", sequence = 1}}
 sel: runhost.Catalog_Selected
 testing.expect(t, catalog_run_begin(&st, &sel) == .Ok)
 testing.expect(t, string(sel.source) == SELECTION_SOURCE && sel.coord.id == "demo" && sel.coord.sequence == 1 && sel.coord.authority == f.authority)
 // A second begin is refused while the first is held.
 other: runhost.Catalog_Selected
 testing.expect(t, catalog_run_begin(&st, &other) == .Usage)
 testing.expect(t, catalog_run_revalidate(&st) == .Ok)
 testing.expect(t, catalog_run_release(&st))
 // A repeated release changes nothing and the catalog can be reopened.
 testing.expect(t, catalog_run_release(&st))
 testing.expect(t, catalog_run_revalidate(&st) == .Usage)
 owner, err := catalog.open(f.root, .Existing, context.allocator)
 testing.expect(t, err == .None)
 if err == .None { _ = catalog.close(&owner) }
}

@(test)
catalog_run_begin_refusals_leave_nothing_held :: proc(t: ^testing.T) {
 f: Selection_Fixture
 if !open_selection_fixture(t, &f) { return }
 defer _ = posix.close(posix.FD(f.fd))
 stale := catalog.Snapshot{authority = f.authority, id = "demo", sequence = 2}
 absent := catalog.Snapshot{authority = f.authority, id = "absent", sequence = 1}
 want := [2]runhost.Catalog_Status{.Conflict, .Missing}
 for key, i in ([]catalog.Snapshot{stale, absent}) {
  st := Catalog_Run_State{root = f.root, expected = key}
  sel: runhost.Catalog_Selected
  testing.expect(t, catalog_run_begin(&st, &sel) == want[i])
  testing.expect(t, !st.opened && catalog_run_release(&st))
  owner, err := catalog.open(f.root, .Existing, context.allocator)
  testing.expect(t, err == .None)
  if err == .None { _ = catalog.close(&owner) }
 }
}

@(test)
catalog_run_roots_apart_rejects_aliases_and_nesting :: proc(t: ^testing.T) {
 f: Selection_Fixture
 if !open_selection_fixture(t, &f) { return }
 defer _ = posix.close(posix.FD(f.fd))
 buf: [CATALOG_PATH_BUF]u8
 path, ok := catalog_run_fd_path(f.fd, &buf)
 testing.expect(t, ok)
 if !ok { return }
 // The catalog directory itself, a child and an unresolvable path all fail.
 testing.expect(t, !catalog_run_roots_apart(f.root, path))
 child := make([]u8, len(path) + 6, context.temp_allocator)
 copy(child, path)
 copy(child[len(path):], "/child")
 testing.expect(t, !catalog_run_roots_apart(f.root, string(child)))
 testing.expect(t, !catalog_run_roots_apart(f.root, ""))
 // The parent contains the catalog directory.
 cut := len(path)
 for cut > 1 && path[cut - 1] != '/' { cut -= 1 }
 if cut > 1 { testing.expect(t, !catalog_run_roots_apart(f.root, path[:cut - 1])) }
}
