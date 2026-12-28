#+test
package consumer

import catalog ".."
import "core:bytes"
import "core:crypto/sha2"
import "core:encoding/hex"
import "core:mem"
import "core:os"
import "core:sys/posix"
import "core:testing"

foreign import libc "system:c"
foreign libc { getenv :: proc "c" (name: cstring) -> cstring ---; mkdtemp :: proc "c" (template: [^]u8) -> cstring --- }

Store :: struct {
 path: [4096]u8,
 fd: i32,
 root: catalog.Verified_Root,
 owner: catalog.Owner,
 open: bool,
}

store_root :: proc(s: ^Store) -> bool {
 tmp := getenv("TMPDIR")
 if tmp == nil { return false }
 dir := string(tmp)
 suffix := "catalog-consumer.XXXXXX"
 if len(dir)+len(suffix)+2 >= len(s.path) { return false }
 copy(s.path[:], transmute([]u8)dir)
 s.path[len(dir)] = '/'
 copy(s.path[len(dir)+1:], transmute([]u8)suffix)
 if mkdtemp(&s.path[0]) == nil { return false }
 s.fd = i32(posix.open(cstring(&s.path[0]), {}))
 if s.fd < 0 { return false }
 st: posix.stat_t
 if posix.fstat(posix.FD(s.fd), &st) != {} { return false }
 s.root = catalog.Verified_Root{store_fd = s.fd, config_fd = s.fd, device = u64(st.st_dev), inode = u64(st.st_ino), config_device = u64(st.st_dev), config_inode = u64(st.st_ino)}
 return true
}

store_open :: proc(s: ^Store, mode: catalog.Open_Mode, a: mem.Allocator) -> catalog.Error {
 owner, err := catalog.open(s.root, mode, a)
 if err != .None { return err }
 s.owner = owner
 s.open = true
 return .None
}

store_shut :: proc(s: ^Store) -> catalog.Error {
 if !s.open { return .None }
 s.open = false
 return catalog.close(&s.owner)
}

store_drop :: proc(s: ^Store) {
 _ = store_shut(s)
 if s.fd > 0 { _ = posix.close(posix.FD(s.fd)); s.fd = 0 }
 if s.path[0] != 0 { _ = os.remove_all(string(cstring(&s.path[0]))); s.path[0] = 0 }
}

// Source holds the shipped example file, verified against check.py's hash.
Source :: struct { original, one, two: []u8 }

ID_LITERAL :: `"id": "demo"`

load_source :: proc(a: mem.Allocator) -> (src: Source, ok: bool) {
 path := getenv("NOKO_CONSUMER_FANOUT")
 want := getenv("NOKO_CONSUMER_FANOUT_SHA256")
 if path == nil || want == nil { return {}, false }
 fd := posix.open(path, {})
 if fd < 0 { return {}, false }
 defer _ = posix.close(fd)
 st: posix.stat_t
 if posix.fstat(fd, &st) != {} || st.st_size <= 0 || st.st_size > 1<<20 { return {}, false }
 data := make([]u8, int(st.st_size), a)
 if posix.read(fd, raw_data(data), uint(len(data))) != len(data) { return {}, false }
 digest: [32]u8
 ctx: sha2.Context_256
 sha2.init_256(&ctx)
 sha2.update(&ctx, data)
 sha2.final(&ctx, digest[:])
 got := hex.encode(digest[:], a)
 if string(got) != string(want) { return {}, false }
 src.original = data
 src.one = data
 two, _ := bytes.replace(data, transmute([]u8)string(`"text": "go"`), transmute([]u8)string(`"text": "gx"`), 1, a)
 src.two = two
 return src, len(src.two) == len(data) && string(src.two) != string(data)
}

// with_id renames the document so its ID equals the catalog ID.
with_id :: proc(data: []u8, id: string, a: mem.Allocator) -> []u8 {
 idx := bytes.index(data, transmute([]u8)string(ID_LITERAL))
 if idx < 0 { return nil }
 result := make([dynamic]u8, 0, len(data)+len(id), a)
 append(&result, ..data[:idx])
 append(&result, ..transmute([]u8)string(`"id": "`))
 append(&result, ..transmute([]u8)id)
 append(&result, '"')
 append(&result, ..data[idx+len(ID_LITERAL):])
 return result[:]
}

author := catalog.Caller{principal = "consumer", read = true, source = true, author = true, delete = true}
reader := catalog.Caller{principal = "reader", read = true, source = true}

request :: proc(n: u8) -> catalog.Request_ID {
 k: catalog.Request_ID
 k[0] = n
 return k
}

import_two :: proc(o: ^catalog.Owner, a: mem.Allocator, src: Source, key: u8) -> (catalog.Receipt, catalog.Error) {
 items := [2]catalog.Change_Item{{id = "alpha", bytes = with_id(src.one, "alpha", a)}, {id = "beta", bytes = with_id(src.one, "beta", a)}}
 defer { delete(items[0].bytes, a); delete(items[1].bytes, a) }
 return catalog.apply(o, author, request(key), catalog.Change{intent = .Import, items = items[:], reason = "import"}, a)
}

change_one :: proc(o: ^catalog.Owner, a: mem.Allocator, intent: catalog.Intent, id: string, expected, target: catalog.Snapshot, data: []u8, key: u8) -> (catalog.Receipt, catalog.Error) {
 items := [1]catalog.Change_Item{{id = id, expected = expected, target = target, bytes = data}}
 return catalog.apply(o, author, request(key), catalog.Change{intent = intent, items = items[:], reason = "change"}, a)
}

snap :: proc(o: ^catalog.Owner, id: string, seq: i64) -> catalog.Snapshot {
 return catalog.Snapshot{authority = o.root.authority, id = id, sequence = seq}
}

splice :: proc(c: catalog.Comparison, a: mem.Allocator) -> []u8 {
 out := make([dynamic]u8, 0, len(c.left_bytes)+len(c.inserted), a)
 append(&out, ..c.left_bytes[:c.prefix])
 append(&out, ..c.inserted)
 append(&out, ..c.left_bytes[len(c.left_bytes)-c.suffix:])
 return out[:]
}

@(test)
fixture_source_matches_independent_hash :: proc(t: ^testing.T) {
 arena: mem.Dynamic_Arena
 mem.dynamic_arena_init(&arena)
 defer mem.dynamic_arena_destroy(&arena)
 _, ok := load_source(mem.dynamic_arena_allocator(&arena))
 testing.expect(t, ok)
}

// Fixture A through the public API against a durable store, with restart.
@(test)
fixture_a_public_consumer :: proc(t: ^testing.T) {
 arena: mem.Dynamic_Arena
 mem.dynamic_arena_init(&arena)
 defer mem.dynamic_arena_destroy(&arena)
 sa := mem.dynamic_arena_allocator(&arena)
 src, ok := load_source(sa)
 if !testing.expect(t, ok) { return }

 track: mem.Tracking_Allocator
 mem.tracking_allocator_init(&track, context.allocator)
 defer mem.tracking_allocator_destroy(&track)
 a := mem.tracking_allocator(&track)

 s: Store
 defer store_drop(&s)
 if !testing.expect(t, store_root(&s)) { return }
 if !testing.expect(t, store_open(&s, .Init, a) == .None) { return }
 o := &s.owner

 receipt, e := import_two(o, a, src, 1)
 if !testing.expect(t, e == .None) { return }
 testing.expect(t, receipt.commit == 1 && len(receipt.items) == 2 && receipt.items[0].key.sequence == 1 && receipt.items[1].key.sequence == 1)
 catalog.release_receipt(&receipt)

 alpha1 := snap(o, "alpha", 1)
 d, de := catalog.detail(o, reader, "alpha", alpha1, true, a)
 if !testing.expect(t, de == .None) { return }
 want := with_id(src.one, "alpha", sa)
 testing.expect(t, string(d.bytes) == string(want))
 testing.expect(t, d.sequence == 1 && d.commit == 1 && d.kind == .Import)
 testing.expect(t, d.revision != catalog.Digest{} && d.instance != catalog.Digest{})
 catalog.release_detail(&d)

 // Source needs its own grant, and denial precedes input validation.
 _, de = catalog.detail(o, catalog.Caller{principal = "x", read = true}, "alpha", alpha1, true, a)
 testing.expect(t, de == .Unauthorized)
 _, de = catalog.detail(o, catalog.Caller{principal = "x"}, "bad id!", {}, false, a)
 testing.expect(t, de == .Unauthorized)

 receipt, e = change_one(o, a, .Update, "alpha", alpha1, {}, with_id(src.two, "alpha", sa), 2)
 if !testing.expect(t, e == .None) { return }
 testing.expect(t, receipt.commit == 2 && receipt.items[0].key.sequence == 2)
 catalog.release_receipt(&receipt)
 alpha2 := snap(o, "alpha", 2)

 // Diff both ways, each side reconstructable from the other.
 forward, fe := catalog.compare_snapshots(o, reader, alpha1, alpha2, a)
 if !testing.expect(t, fe == .None) { return }
 backward, be := catalog.compare_snapshots(o, reader, alpha2, alpha1, a)
 if !testing.expect(t, be == .None) { catalog.release_comparison(&forward); return }
 testing.expect(t, forward.prefix == backward.prefix && forward.suffix == backward.suffix)
 testing.expect(t, string(forward.removed) == string(backward.inserted) && string(forward.inserted) == string(backward.removed))
 testing.expect(t, len(forward.removed) == 1 && len(forward.inserted) == 1)
 right := splice(forward, a)
 testing.expect(t, string(right) == string(forward.right_bytes))
 left := splice(backward, a)
 testing.expect(t, string(left) == string(forward.left_bytes))
 delete(right, a)
 delete(left, a)
 catalog.release_comparison(&forward)
 catalog.release_comparison(&backward)

 // Restore wins first; the competing update with the same expected head conflicts.
 receipt, e = change_one(o, a, .Restore, "alpha", alpha2, alpha1, nil, 3)
 if !testing.expect(t, e == .None) { return }
 testing.expect(t, receipt.commit == 3 && receipt.items[0].key.sequence == 3)
 catalog.release_receipt(&receipt)
 _, e = change_one(o, a, .Update, "alpha", alpha2, {}, with_id(src.two, "alpha", sa), 4)
 testing.expect(t, e == .Conflict)
 alpha3 := snap(o, "alpha", 3)
 d, de = catalog.detail(o, reader, "alpha", alpha3, true, a)
 if testing.expect(t, de == .None) {
  testing.expect(t, string(d.bytes) == string(want) && d.kind == .Restore && d.restore == 1)
  catalog.release_detail(&d)
 }

 // Stale expected is rejected even though its digest matches the head.
 _, e = change_one(o, a, .Update, "alpha", alpha1, {}, with_id(src.two, "alpha", sa), 5)
 testing.expect(t, e == .Conflict)

 // Versions walk newest first with limit one through every revision.
 page, pe := catalog.read(o, reader, catalog.Query{kind = .Versions, id = "alpha", limit = 1}, a)
 if !testing.expect(t, pe == .None && page.count == 1) { return }
 testing.expect(t, page.entries[0].sequence == 3)
 cursor := page.next
 catalog.release_reply(&page)
 minted := cursor
 for expected in ([2]i64{2, 1}) {
  page, pe = catalog.read(o, reader, catalog.Query{kind = .Versions, id = "alpha", limit = 1, cursor = cursor}, a)
  if !testing.expect(t, pe == .None && page.count == 1) { return }
  testing.expect(t, page.entries[0].sequence == expected)
  cursor = page.next
  catalog.release_reply(&page)
 }
 _, pe = catalog.read(o, reader, catalog.Query{kind = .Versions, id = "beta", limit = 1, cursor = minted}, a)
 testing.expect(t, pe != .None)
 minted.authority[0] ~= 0xff
 _, pe = catalog.read(o, reader, catalog.Query{kind = .Versions, id = "alpha", limit = 1, cursor = minted}, a)
 testing.expect(t, pe != .None)

 // Delete at 3, deny stale recreation, restore at 4 to 5.
 receipt, e = change_one(o, a, .Delete, "alpha", alpha3, {}, nil, 6)
 if !testing.expect(t, e == .None) { return }
 testing.expect(t, receipt.commit == 4 && !receipt.items[0].live)
 catalog.release_receipt(&receipt)
 _, e = change_one(o, a, .Update, "alpha", alpha3, {}, with_id(src.two, "alpha", sa), 7)
 testing.expect(t, e != .None)
 alpha4 := snap(o, "alpha", 4)
 receipt, e = change_one(o, a, .Restore, "alpha", alpha4, alpha1, nil, 8)
 if !testing.expect(t, e == .None) { return }
 testing.expect(t, receipt.commit == 5 && receipt.items[0].key.sequence == 5 && receipt.items[0].live)
 catalog.release_receipt(&receipt)

 // Exact receipt replay after later commits; a changed request conflicts.
 receipt, e = change_one(o, a, .Delete, "alpha", alpha3, {}, nil, 6)
 if testing.expect(t, e == .None) {
  testing.expect(t, receipt.commit == 4 && receipt.items[0].key.sequence == 4)
  catalog.release_receipt(&receipt)
 }
 _, e = change_one(o, a, .Delete, "beta", snap(o, "beta", 1), {}, nil, 6)
 testing.expect(t, e == .Request_Conflict)
 page, pe = catalog.read(o, author, catalog.Query{kind = .Lookup, request = request(6)}, a)
 if testing.expect(t, pe == .None) { testing.expect(t, page.receipt.commit == 4); catalog.release_reply(&page) }
 // Wrong authority in the expected snapshot is invalid.
 _, e = change_one(o, a, .Update, "beta", catalog.Snapshot{id = "beta", sequence = 1}, {}, with_id(src.two, "beta", sa), 9)
 testing.expect(t, e == .Invalid_Input)

 // Denial comes before invalid input.
 garbage := [1]catalog.Change_Item{{id = "../x"}}
 _, e = catalog.apply(o, reader, request(10), catalog.Change{intent = .Import, items = garbage[:], reason = "r"}, a)
 testing.expect(t, e == .Unauthorized)
 _, e = catalog.apply(o, author, request(10), catalog.Change{intent = .Import, items = garbage[:], reason = "r"}, a)
 testing.expect(t, e == .Invalid_Input)

 // Restart on the committed storage.
 testing.expect(t, store_shut(&s) == .None)
 if !testing.expect(t, store_open(&s, .Existing, a) == .None) { return }
 o = &s.owner
 d, de = catalog.detail(o, reader, "alpha", snap(o, "alpha", 5), true, a)
 if testing.expect(t, de == .None) {
  testing.expect(t, string(d.bytes) == string(want) && d.commit == 5 && d.kind == .Restore)
  catalog.release_detail(&d)
 }
 page, pe = catalog.read(o, reader, catalog.Query{kind = .List, limit = 10}, a)
 if testing.expect(t, pe == .None) { testing.expect(t, page.count == 2); catalog.release_reply(&page) }
 _, e = change_one(o, a, .Update, "alpha", alpha3, {}, with_id(src.two, "alpha", sa), 11)
 testing.expect(t, e != .None)
 receipt, e = change_one(o, a, .Delete, "alpha", alpha3, {}, nil, 6)
 if testing.expect(t, e == .None) { testing.expect(t, receipt.commit == 4); catalog.release_receipt(&receipt) }

 testing.expect(t, store_shut(&s) == .None)
 testing.expect(t, len(track.bad_free_array) == 0)
 testing.expect(t, len(track.allocation_map) == 0)
}

// The other order: update first, so the restore loses with no extra commit.
@(test)
fixture_a_update_first_order :: proc(t: ^testing.T) {
 arena: mem.Dynamic_Arena
 mem.dynamic_arena_init(&arena)
 defer mem.dynamic_arena_destroy(&arena)
 sa := mem.dynamic_arena_allocator(&arena)
 src, ok := load_source(sa)
 if !testing.expect(t, ok) { return }
 s: Store
 defer store_drop(&s)
 if !testing.expect(t, store_root(&s)) { return }
 if !testing.expect(t, store_open(&s, .Init, context.allocator) == .None) { return }
 o := &s.owner
 receipt, e := import_two(o, context.allocator, src, 1)
 if !testing.expect(t, e == .None) { return }
 catalog.release_receipt(&receipt)
 alpha1 := snap(o, "alpha", 1)
 receipt, e = change_one(o, context.allocator, .Update, "alpha", alpha1, {}, with_id(src.two, "alpha", sa), 2)
 if !testing.expect(t, e == .None) { return }
 catalog.release_receipt(&receipt)
 _, e = change_one(o, context.allocator, .Restore, "alpha", alpha1, alpha1, nil, 3)
 testing.expect(t, e == .Conflict)
 page, pe := catalog.read(o, reader, catalog.Query{kind = .Versions, id = "alpha", limit = 10}, context.allocator)
 if testing.expect(t, pe == .None) { testing.expect(t, page.count == 2); catalog.release_reply(&page) }
 testing.expect(t, store_shut(&s) == .None)
}

// Fixture E: fail each allocation in turn; nothing leaks and no partial output.
Fail_Allocator :: struct { inner: mem.Allocator, remaining: int, failed: bool }

fail_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
 f := cast(^Fail_Allocator)data
 if mode == .Alloc || mode == .Alloc_Non_Zeroed || mode == .Resize || mode == .Resize_Non_Zeroed {
  if f.remaining == 0 { f.failed = true; return nil, .Out_Of_Memory }
  f.remaining -= 1
 }
 return f.inner.procedure(f.inner.data, mode, size, alignment, old, old_size, loc)
}

@(test)
fixture_e_allocation_failures :: proc(t: ^testing.T) {
 arena: mem.Dynamic_Arena
 mem.dynamic_arena_init(&arena)
 defer mem.dynamic_arena_destroy(&arena)
 sa := mem.dynamic_arena_allocator(&arena)
 src, ok := load_source(sa)
 if !testing.expect(t, ok) { return }
 s: Store
 defer store_drop(&s)
 if !testing.expect(t, store_root(&s)) { return }
 if !testing.expect(t, store_open(&s, .Init, context.allocator) == .None) { return }
 receipt, e := import_two(&s.owner, context.allocator, src, 1)
 if !testing.expect(t, e == .None) { return }
 catalog.release_receipt(&receipt)
 alpha1 := snap(&s.owner, "alpha", 1)
 want := with_id(src.one, "alpha", sa)

 completed := false
 for n in 0..<4096 {
  track: mem.Tracking_Allocator
  mem.tracking_allocator_init(&track, context.allocator)
  f := Fail_Allocator{inner = mem.tracking_allocator(&track), remaining = n}
  a := mem.Allocator{procedure = fail_proc, data = &f}
  d, err := catalog.detail(&s.owner, reader, "alpha", alpha1, true, a)
  if err == .None {
   testing.expect(t, !f.failed && string(d.bytes) == string(want))
   catalog.release_detail(&d)
   completed = true
  } else {
   testing.expect(t, f.failed && err == .Out_Of_Memory && d.bytes == nil)
  }
  testing.expect(t, len(track.allocation_map) == 0)
  mem.tracking_allocator_destroy(&track)
  if completed { break }
 }
 testing.expect(t, completed)

 // A failing write leaves the head unchanged; the same request can then commit.
 committed := false
 for n in 0..<4096 {
  track: mem.Tracking_Allocator
  mem.tracking_allocator_init(&track, context.allocator)
  f := Fail_Allocator{inner = mem.tracking_allocator(&track), remaining = n}
  a := mem.Allocator{procedure = fail_proc, data = &f}
  r, err := change_one(&s.owner, a, .Update, "alpha", alpha1, {}, with_id(src.two, "alpha", sa), 20)
  testing.expect(t, len(track.bad_free_array) == 0)
  if err == .None {
   catalog.release_receipt(&r)
   committed = true
  } else {
   testing.expect(t, err == .Out_Of_Memory)
  }
  testing.expect(t, len(track.allocation_map) == 0)
  mem.tracking_allocator_destroy(&track)
  if committed { break }
 }
 testing.expect(t, committed)
 page, pe := catalog.read(&s.owner, reader, catalog.Query{kind = .Versions, id = "alpha", limit = 10}, context.allocator)
 if testing.expect(t, pe == .None) { testing.expect(t, page.count == 2); catalog.release_reply(&page) }
 testing.expect(t, store_shut(&s) == .None)
}

// Fixture E: min, max and max+1 of the page, item count and item size bounds.
@(test)
fixture_e_bounds :: proc(t: ^testing.T) {
 arena: mem.Dynamic_Arena
 mem.dynamic_arena_init(&arena)
 defer mem.dynamic_arena_destroy(&arena)
 sa := mem.dynamic_arena_allocator(&arena)
 src, ok := load_source(sa)
 if !testing.expect(t, ok) { return }
 s: Store
 defer store_drop(&s)
 if !testing.expect(t, store_root(&s)) { return }
 if !testing.expect(t, store_open(&s, .Init, context.allocator) == .None) { return }
 o := &s.owner
 receipt, e := import_two(o, context.allocator, src, 1)
 if !testing.expect(t, e == .None) { return }
 catalog.release_receipt(&receipt)
 limits := catalog.default_limits()
 for limit in ([3]int{0, limits.max_page, limits.max_page + 1}) {
  page, pe := catalog.read(o, reader, catalog.Query{kind = .List, limit = limit}, context.allocator)
  if limit == limits.max_page {
   testing.expect(t, pe == .None && page.count == 2)
   catalog.release_reply(&page)
  } else {
   testing.expect(t, pe == .Invalid_Input)
  }
 }
 page, pe := catalog.read(o, reader, catalog.Query{kind = .List, limit = 1}, context.allocator)
 testing.expect(t, pe == .None && page.count == 1 && len(page.entries) <= 1)
 catalog.release_reply(&page)

 names := [9]string{"i0", "i1", "i2", "i3", "i4", "i5", "i6", "i7", "i8"}
 for count in ([3]int{1, limits.max_items, limits.max_items + 1}) {
  items: [9]catalog.Change_Item
  for i in 0..<count { items[i].id = names[i] }
  err := catalog.validate_change(catalog.Change{intent = .Import, items = items[:count], reason = "r"})
  testing.expect(t, (count <= limits.max_items) == (err == .None))
 }
 huge := make([]u8, limits.max_item_bytes + 1, context.allocator)
 defer delete(huge)
 items := [1]catalog.Change_Item{{id = "huge", bytes = huge}}
 _, e = catalog.apply(o, author, request(30), catalog.Change{intent = .Import, items = items[:], reason = "r"}, context.allocator)
 testing.expect(t, e == .Invalid_Input)
 testing.expect(t, store_shut(&s) == .None)
}

BUNDLE_CONSUMER_DOC :: `{"format":"noko-local-v1","id":"tree","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"hi"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`

consumer_bundle_sha :: proc(source: []u8) -> (digest: catalog.Digest) {
 ctx: sha2.Context_256
 sha2.init_256(&ctx)
 sha2.update(&ctx,source)
 sha2.final(&ctx,digest[:])
 return
}

consumer_bundle_file :: proc(dir: posix.FD, name: cstring, bytes: []u8, mode: u16) -> bool {
 fd := posix.openat(dir,name,{.CREAT,.EXCL,.WRONLY,.NOFOLLOW},transmute(posix.mode_t)mode)
 if fd < 0 { return false }
 n := posix.write(fd,raw_data(bytes),uint(len(bytes)))
 closed := posix.close(fd)
 return n == len(bytes) && closed == {}
}

@(test)
bundle_inventory_outlives_source_and_catalog :: proc(t: ^testing.T) {
 store: Store
 defer store_drop(&store)
 if !testing.expect(t,store_root(&store)) { return }
 a := context.allocator
 if !testing.expect_value(t,store_open(&store,.Init,a),catalog.Error.None) { return }
 root := posix.FD(store.fd)
 if !testing.expect(t,posix.mkdirat(root,"bundle",transmute(posix.mode_t)u16(0o700)) == {}) { return }
 dir := posix.openat(root,"bundle",{.DIRECTORY,.NOFOLLOW},{})
 if !testing.expect(t,dir >= 0) { return }
 document := transmute([]u8)string(BUNDLE_CONSUMER_DOC)
 payload := [4]u8{0,255,1,0}
 good := consumer_bundle_file(dir,"workflow.json",document,0o600) &&
         consumer_bundle_file(dir,".program",payload[:],0o700) &&
         posix.mkdirat(dir,"empty",transmute(posix.mode_t)u16(0o700)) == {}
 closed := posix.close(dir)
 if !testing.expect(t,good && closed == {}) { return }
 captured, failure := catalog.read_change_source(store.fd,"bundle",nil,a)
 defer catalog.release_change_source(&captured)
 if !testing.expect_value(t,failure,catalog.Error.None) { return }
 items := [?]catalog.Change_Item{{id = "tree", bytes = captured.bytes, bundle_body = captured.bundle_body}}
 receipt, applied := catalog.apply(&store.owner,author,request(91),{intent = .Import, items = items[:], reason = "capture"},a)
 defer catalog.release_receipt(&receipt)
 if !testing.expect_value(t,applied,catalog.Error.None) { return }
 catalog.release_change_source(&captured)
 if !testing.expect_value(t,store_shut(&store),catalog.Error.None) { return }
 if !testing.expect(t,posix.unlinkat(root,"bundle/.program",{}) == {} &&
                      posix.unlinkat(root,"bundle/workflow.json",{}) == {} &&
                      posix.unlinkat(root,"bundle/empty",{.REMOVEDIR}) == {} &&
                      posix.unlinkat(root,"bundle",{.REMOVEDIR}) == {}) { return }
 if !testing.expect_value(t,store_open(&store,.Existing,a),catalog.Error.None) { return }
 key := receipt.items[0].key
 detail, read := catalog.detail(&store.owner,reader,"tree",key,false,a)
 defer catalog.release_detail(&detail)
 if !testing.expect_value(t,read,catalog.Error.None) { return }
 pair := catalog.Digest_Pair{detail.revision,detail.instance}
 catalog.release_detail(&detail)
 inventory, got := catalog.inventory_inputs(&store.owner,reader,key,pair,{},a)
 defer catalog.release_inventory(&inventory)
 if !testing.expect_value(t,got,catalog.Error.None) { return }
 if !testing.expect_value(t,store_shut(&store),catalog.Error.None) { return }
 catalog.release_receipt(&receipt)
 testing.expect(t,string(inventory.id[:inventory.id_len]) == "tree" && inventory.sequence == 1 && inventory.commit == 1)
 testing.expect(t,inventory.authority == key.authority && inventory.revision == pair.revision && inventory.instance == pair.instance)
 if !testing.expect_value(t,len(inventory.entries),3) { return }
 files := [?][]u8{payload[:],nil,document}
 paths := [?]string{".program","empty","workflow.json"}
 for entry,i in inventory.entries {
  testing.expect(t,entry.path == paths[i] && entry.length == len(files[i]) && string(entry.bytes) == string(files[i]))
  testing.expect(t,entry.kind == (.Directory if i == 1 else .File) && entry.executable == (i == 0))
  testing.expect(t,entry.digest == ((catalog.Digest{}) if i == 1 else consumer_bundle_sha(files[i])))
 }
 catalog.release_inventory(&inventory)
 testing.expect(t,inventory.entries == nil && inventory.id_len == 0)
}
