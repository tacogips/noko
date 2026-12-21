package main

import catalog ".."
import "core:mem"
import "core:os"
import "core:sys/posix"

foreign import libc "system:c"
foreign libc { getenv :: proc "c" (name: cstring) -> cstring ---; mkdtemp :: proc "c" (template: [^]u8) -> cstring --- }

Fixture :: struct {
 path: [4096]u8,
 fd: i32,
 root: catalog.Verified_Root,
 owner: catalog.Owner,
 opened: bool,
 selections: [2]catalog.Selection,
 selected: [2]bool,
}

fixture_open :: proc(f: ^Fixture, parent: string, a: mem.Allocator) -> bool {
 f^ = Fixture{fd = -1}
 suffix := "catalog-replay.XXXXXX"
 if len(parent) == 0 || len(parent)+len(suffix)+2 > len(f.path) { return false }
 copy(f.path[:], transmute([]u8)parent)
 f.path[len(parent)] = '/'
 copy(f.path[len(parent)+1:], transmute([]u8)suffix)
 if mkdtemp(&f.path[0]) == nil { f.path[0] = 0; return false }
 f.fd = i32(posix.open(cstring(&f.path[0]), {}))
 if f.fd < 0 { fixture_close(f); return false }
 st: posix.stat_t
 if posix.fstat(posix.FD(f.fd), &st) != {} { fixture_close(f); return false }
 f.root = catalog.Verified_Root{store_fd = f.fd, config_fd = f.fd, device = u64(st.st_dev), inode = u64(st.st_ino), config_device = u64(st.st_dev), config_inode = u64(st.st_ino)}
 owner, err := catalog.open(f.root, .Init, a)
 if err != .None { fixture_close(f); return false }
 f.owner = owner
 f.opened = true
 return true
}

fixture_close :: proc(f: ^Fixture) {
 for i in 0..<len(f.selections) {
  if f.selected[i] { _ = catalog.finish(&f.selections[i]); f.selected[i] = false }
 }
 if f.opened { _ = catalog.close(&f.owner); f.opened = false }
 if f.fd >= 0 { _ = posix.close(posix.FD(f.fd)); f.fd = -1 }
 if f.path[0] != 0 { _ = os.remove_all(string(cstring(&f.path[0]))); f.path[0] = 0 }
}

fixture_document :: proc(id, value: i64) -> (name, document: string, ok: bool) {
 names := [2]string{"alpha", "beta"}
 documents := [2][3]string{
  {`{"format":"noko-local-v1","id":"alpha","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"alpha-0"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`, `{"format":"noko-local-v1","id":"alpha","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"alpha-1"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`, `{"format":"noko-local-v1","id":"alpha","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"alpha-2"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`},
  {`{"format":"noko-local-v1","id":"beta","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"beta-0"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`, `{"format":"noko-local-v1","id":"beta","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"beta-1"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`, `{"format":"noko-local-v1","id":"beta","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"beta-2"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`},
 }
 if id < 0 || id >= 2 || value < 0 || value >= 3 { return "", "", false }
 return names[id], documents[id][value], true
}
