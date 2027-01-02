#+test
package main

import catalog "../../catalog"
import clispec "../../catalog/clispec"
import "core:os"
import "core:testing"
import "core:sys/posix"

SELECTION_SOURCE :: `{"format":"noko-local-v1","id":"demo","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"one"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`

Selection_Fixture :: struct { fd: i32, root: catalog.Verified_Root, authority: [16]u8 }

open_selection_fixture :: proc(t: ^testing.T, f: ^Selection_Fixture) -> bool {
 tmp := os.get_env_alloc("TMPDIR", context.allocator)
 defer delete(tmp)
 template := make([]u8, len(tmp)+32, context.allocator)
 defer delete(template)
 if len(tmp) == 0 { testing.expect(t, false); return false }
 n := copy(template, transmute([]u8)tmp)
 n += copy(template[n:], "/catalog-select.XXXXXX")
 if posix.mkdtemp(raw_data(template)) == nil { testing.expect(t, false); return false }
 f.fd = i32(posix.open(cstring(raw_data(template)), {}))
 if f.fd < 0 { testing.expect(t, false); return false }
 st: posix.stat_t
 if posix.fstat(posix.FD(f.fd), &st) != .OK { testing.expect(t, false); return false }
 f.root = catalog.Verified_Root{store_fd = f.fd, config_fd = f.fd, device = u64(st.st_dev), inode = u64(st.st_ino), config_device = u64(st.st_dev), config_inode = u64(st.st_ino)}
 owner, err := catalog.open(f.root, .Init, context.allocator)
 testing.expect(t, err == .None)
 if err != .None { return false }
 f.authority = owner.root.authority
 id := "demo"
 items := [1]catalog.Change_Item{{id = id, bytes = transmute([]u8)string(SELECTION_SOURCE)}}
 key: catalog.Request_ID
 key[0] = 1
 receipt, ae := catalog.apply(&owner, catalog.Caller{principal = "alice", author = true}, key, catalog.Change{intent = .Import, items = items[:], reason = "import"}, context.allocator)
 testing.expect(t, ae == .None)
 if ae == .None { release_receipt(&receipt) }
 testing.expect(t, catalog.close(&owner) == .None)
 return ae == .None
}

@(private="file")
Issuer :: struct {
 calls: int,
 mode: enum { Release_Then_Succeed, Fail_Without_Release, Succeed_Without_Release },
 seen_source: bool,
 owner_held: bool,
 revalidated: catalog.Error,
 second_release: catalog.Error,
 root: catalog.Verified_Root,
}

@(private="file")
run_issuer :: proc(user: rawptr, view: Catalog_Durable_View, host: Catalog_Durable_Host) -> catalog.Error {
 s := (^Issuer)(user)
 s.calls += 1
 s.seen_source = string(view.source) == SELECTION_SOURCE && view.key.id == "demo" && view.key.sequence == 1
 // The owner must still be held while the issuer runs.
 other, oe := catalog.open(s.root, .Existing, context.allocator)
 s.owner_held = oe == .Busy || oe == .In_Use
 if oe == .None { _ = catalog.close(&other) }
 s.revalidated = host.revalidate(host.ctx)
 switch s.mode {
 case .Release_Then_Succeed:
  if e := host.release(host.ctx); e != .None { return e }
  s.second_release = host.release(host.ctx)
  return .None
 case .Fail_Without_Release:
  return .Conflict
 case .Succeed_Without_Release:
  return .None
 }
 return .Invalid_Input
}

@(private="file")
reopens :: proc(t: ^testing.T, f: ^Selection_Fixture) {
 owner, err := catalog.open(f.root, .Existing, context.allocator)
 testing.expect(t, err == .None)
 if err == .None { _ = catalog.close(&owner) }
}

@(test)
catalog_durable_issue_releases_exactly_once_on_every_exit :: proc(t: ^testing.T) {
 f: Selection_Fixture
 if !open_selection_fixture(t, &f) { return }
 defer _ = posix.close(posix.FD(f.fd))
 key := catalog.Snapshot{authority = f.authority, id = "demo", sequence = 1}
 rights := clispec.rights_of(.Export)
 {
  s := Issuer{mode = .Release_Then_Succeed, root = f.root}
  report: Catalog_Durable_Report
  e := catalog_durable_issue(f.root, rights, key, nil, {}, run_issuer, &s, &report, context.allocator)
  testing.expect(t, e == .None && s.calls == 1 && s.seen_source && s.owner_held)
  testing.expect(t, s.revalidated == .None && s.second_release == .Invalid_Input)
  testing.expect(t, report.selected && report.releases == 1 && report.release_error == .None)
  reopens(t, &f)
 }
 {
  s := Issuer{mode = .Fail_Without_Release, root = f.root}
  report: Catalog_Durable_Report
  e := catalog_durable_issue(f.root, rights, key, nil, {}, run_issuer, &s, &report, context.allocator)
  testing.expect(t, e == .Conflict && s.calls == 1)
  testing.expect(t, report.selected && report.releases == 1)
  reopens(t, &f)
 }
 {
  s := Issuer{mode = .Succeed_Without_Release, root = f.root}
  report: Catalog_Durable_Report
  e := catalog_durable_issue(f.root, rights, key, nil, {}, run_issuer, &s, &report, context.allocator)
  testing.expect(t, e == .None && s.calls == 1)
  testing.expect(t, report.selected && report.releases == 1)
  reopens(t, &f)
 }
 {
  // No report is also fine, and the release still happens.
  s := Issuer{mode = .Succeed_Without_Release, root = f.root}
  e := catalog_durable_issue(f.root, rights, key, nil, {}, run_issuer, &s, nil, context.allocator)
  testing.expect(t, e == .None && s.calls == 1)
  reopens(t, &f)
 }
}

@(test)
catalog_durable_issue_refuses_before_issue :: proc(t: ^testing.T) {
 f: Selection_Fixture
 if !open_selection_fixture(t, &f) { return }
 defer _ = posix.close(posix.FD(f.fd))
 good := catalog.Snapshot{authority = f.authority, id = "demo", sequence = 1}
 export := clispec.rights_of(.Export)
 s := Issuer{mode = .Release_Then_Succeed, root = f.root}
 report: Catalog_Durable_Report

 // Missing Read or Source never reaches the owner or the issuer.
 for rights in ([]clispec.Rights{clispec.rights_of(.Run), {source = true}, {author = true, delete = true}, {}}) {
  e := catalog_durable_issue(f.root, rights, good, nil, {}, run_issuer, &s, &report, context.allocator)
  testing.expect(t, e == .Unauthorized && s.calls == 0 && !report.selected && report.releases == 0)
  reopens(t, &f)
 }
 // A nil issuer is invalid input.
 testing.expect(t, catalog_durable_issue(f.root, export, good, nil, {}, nil, &s, &report, context.allocator) == .Invalid_Input)

 // Stale sequence, absent ID and foreign authority give zero issues.
 stale := good
 stale.sequence = 2
 absent := good
 absent.id = "absent"
 other_authority := good
 other_authority.authority[0] ~= 1
 want := [3]catalog.Error{.Conflict, .Missing, .Invalid_Input}
 for key, i in ([]catalog.Snapshot{stale, absent, other_authority}) {
  e := catalog_durable_issue(f.root, export, key, nil, {}, run_issuer, &s, &report, context.allocator)
  testing.expect(t, e == want[i] && s.calls == 0 && !report.selected && report.releases == 0)
  reopens(t, &f)
 }
 // A wrong digest refuses before issue as a conflict.
 wrong := catalog.Digest_Pair{}
 e := catalog_durable_issue(f.root, export, good, wrong, {}, run_issuer, &s, &report, context.allocator)
 testing.expect(t, e == .Conflict && s.calls == 0 && report.releases == 0)
 reopens(t, &f)
}
