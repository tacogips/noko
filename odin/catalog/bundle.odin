package catalog

import "core:crypto/sha2"
import "core:mem"
import "core:strings"

Bundle_Kind :: enum u8 { File = 1, Directory = 2 }
Bundle_Entry :: struct {
 path: string,
 kind: Bundle_Kind,
 executable: bool,
 length: int,
 digest: Digest,
 bytes: []u8,
}

@(private)
BUNDLE_MAGIC :: "noko-bundle-1"
@(private)
BUNDLE_MAX_ENTRIES :: 512
@(private)
BUNDLE_ROOT :: "workflow.json"

@(private)
bundle_hash :: proc(bytes: []u8) -> (digest: Digest) {
 ctx: sha2.Context_256
 sha2.init_256(&ctx)
 sha2.update(&ctx, bytes)
 sha2.final(&ctx, digest[:])
 return
}

@(private)
bundle_instance :: proc(revision, ordinary: Digest) -> (digest: Digest) {
 r, i := revision, ordinary
 ctx: sha2.Context_256
 sha2.init_256(&ctx)
 sha2.update(&ctx, transmute([]u8)string("noko-bundle-instance-1"))
 sha2.update(&ctx, r[:])
 sha2.update(&ctx, i[:])
 sha2.final(&ctx, digest[:])
 return
}

@(private)
bundle_component :: proc(part: string) -> bool {
 if len(part) < 1 || len(part) > 255 || part == "." || part == ".." { return false }
 for c in transmute([]u8)part {
  if c < 32 || c > 126 || c == '\\' || c == '/' { return false }
 }
 return true
}

@(private)
bundle_path :: proc(path: string) -> bool {
 if len(path) > 4096 { return false }
 start, depth := 0, 0
 for i in 0..=len(path) {
  if i < len(path) && path[i] != '/' { continue }
  depth += 1
  if depth > 32 || !bundle_component(path[start:i]) { return false }
  start = i+1
 }
 return true
}

@(private)
bundle_header_size :: proc(id: string) -> int { return 100 + len(id) }

@(private)
bundle_cost :: proc(id: string, bytes, body: []u8) -> int {
 return len(bytes) if body == nil else bundle_header_size(id) + len(body)
}

// The stored contribution of a submitted file or a directory frame.
change_item_size :: proc(item: Change_Item) -> int {
 return bundle_cost(item.id,item.bytes,item.bundle_body)
}

@(private)
Bundle_Reader :: struct { rest: []u8, failed: bool }

@(private)
bundle_take :: proc(r: ^Bundle_Reader, n: int) -> []u8 {
 if n < 0 || n > len(r.rest) { r.failed = true; return nil }
 bytes := r.rest[:n]
 r.rest = r.rest[n:]
 return bytes
}

@(private)
bundle_uint :: proc(r: ^Bundle_Reader, n: int) -> (value: u64) {
 for b in bundle_take(r,n) { value = (value << 8) | u64(b) }
 return
}

@(private)
bundle_put :: proc(out: ^[]u8, bytes: []u8) {
 copy(out^, bytes)
 out^ = (out^)[len(bytes):]
}

@(private)
bundle_put_uint :: proc(out: ^[]u8, n: int, value: u64) {
 for i in 0..<n { (out^)[i] = u8((value >> uint(8*(n-i-1))) & 255) }
 out^ = (out^)[n:]
}

// Entries borrow from the canonical body. Callers publish only after success.
@(private)
parse_bundle :: proc(body: []u8, entries: ^[BUNDLE_MAX_ENTRIES]Bundle_Entry) -> (count, root: int, ok: bool) {
 if len(body) > MAX_ITEM_BYTES { return 0, 0, false }
 reader := Bundle_Reader{rest = body}
 if string(bundle_take(&reader,len(BUNDLE_MAGIC))) != BUNDLE_MAGIC { return 0, 0, false }
 n := int(bundle_uint(&reader,4))
 if n < 1 || n > len(entries) { return 0, 0, false }
 root_index := -1
 for i in 0..<n {
  path := string(bundle_take(&reader,int(bundle_uint(&reader,4))))
  kind := Bundle_Kind(bundle_uint(&reader,1))
  execute := bundle_uint(&reader,1)
  length := int(bundle_uint(&reader,4))
  if reader.failed || !bundle_path(path) || (i > 0 && entries[i-1].path >= path) || execute > 1 { return 0, 0, false }
  slash := strings.last_index_byte(path,'/')
  parent_found := slash < 0
  for previous in entries[:i] {
   if strings.equal_fold(previous.path,path) { return 0, 0, false }
   if slash >= 0 && previous.path == path[:slash] && previous.kind == .Directory { parent_found = true }
  }
  if !parent_found { return 0, 0, false }
  entry := Bundle_Entry{path = path, kind = kind, executable = execute == 1, length = length}
  switch kind {
  case .Directory:
   if execute != 0 || length != 0 { return 0, 0, false }
  case .File:
   copy(entry.digest[:],bundle_take(&reader,32))
   entry.bytes = bundle_take(&reader,length)
   if reader.failed || bundle_hash(entry.bytes) != entry.digest { return 0, 0, false }
  case: return 0, 0, false
  }
  if path == BUNDLE_ROOT && kind == .File { root_index = i }
  entries[i] = entry
 }
 if reader.failed || root_index < 0 || len(reader.rest) != 0 { return 0, 0, false }
 return n, root_index, true
}

@(private)
bundle_entry_size :: proc(e: Bundle_Entry) -> int {
 return 10 + len(e.path) + (32 + len(e.bytes) if e.kind == .File else 0)
}

@(private)
encode_bundle :: proc(entries: []Bundle_Entry, body_limit: int, a: mem.Allocator) -> ([]u8, Error) {
 size := len(BUNDLE_MAGIC)+4
 for e in entries {
  if len(e.bytes) > body_limit { return nil, .Invalid_Input }
  charge := bundle_entry_size(e)
  if charge > body_limit-size { return nil, .Invalid_Input }
  size += charge
 }
 body, err := make([]u8,size,a)
 if err != nil { return nil, .Out_Of_Memory }
 cursor := body
 bundle_put(&cursor,transmute([]u8)string(BUNDLE_MAGIC))
 bundle_put_uint(&cursor,4,u64(len(entries)))
 for e in entries {
  bundle_put_uint(&cursor,4,u64(len(e.path)))
  bundle_put(&cursor,transmute([]u8)e.path)
  bundle_put_uint(&cursor,1,u64(e.kind))
  bundle_put_uint(&cursor,1,u64(int(e.executable)))
  bundle_put_uint(&cursor,4,u64(len(e.bytes)))
  if e.kind == .File {
   digest := bundle_hash(e.bytes)
   bundle_put(&cursor,digest[:])
   bundle_put(&cursor,e.bytes)
  }
 }
 return body, .None
}

@(private)
wipe_bundle_bytes :: proc(bytes: []u8, a: mem.Allocator) {
 if bytes != nil { mem.zero_slice(bytes); delete(bytes,a) }
}

// Re-encode the full body with a new document, retaining every other entry.
replace_bundle_root :: proc(id: string, body, source: []u8, a: mem.Allocator) -> ([]u8, Error) {
 entries: [BUNDLE_MAX_ENTRIES]Bundle_Entry
 n, root, ok := parse_bundle(body,&entries)
 if !valid_id(id) || !ok { return nil, .Invalid_Input }
 entries[root].bytes = source
 return encode_bundle(entries[:n], MAX_ITEM_BYTES-bundle_header_size(id), a)
}

bundle_revision :: proc(body: []u8) -> Digest { return bundle_hash(body) }

@(private)
frame_bundle :: proc(key: Snapshot, commit: i64, revision, instance: Digest, root, body: []u8, a: mem.Allocator) -> ([]u8, Error) {
 entries: [BUNDLE_MAX_ENTRIES]Bundle_Entry
 size := bundle_cost(key.id,root,body)
 if size > MAX_ITEM_BYTES || !valid_id(key.id) || key.sequence <= 0 || commit <= 0 { return nil, .Invalid_Input }
 _, index, ok := parse_bundle(body,&entries)
 if !ok || string(entries[index].bytes) != string(root) || bundle_hash(body) != revision { return nil, .Invalid_Input }
 frame, err := make([]u8,size,a)
 if err != nil { return nil, .Out_Of_Memory }
 cursor := frame
 authority, r, i := key.authority, revision, instance
 bundle_put(&cursor,authority[:])
 bundle_put_uint(&cursor,4,u64(len(key.id)))
 bundle_put(&cursor,transmute([]u8)key.id)
 bundle_put_uint(&cursor,8,u64(key.sequence))
 bundle_put_uint(&cursor,8,u64(commit))
 bundle_put(&cursor,r[:])
 bundle_put(&cursor,i[:])
 bundle_put(&cursor,body)
 return frame, .None
}

@(private)
unframe_bundle :: proc(frame: []u8, key: Snapshot, commit: i64, revision, instance: Digest) -> (body, root: []u8, ok: bool) {
 reader := Bundle_Reader{rest = frame}
 authority, r, i := key.authority, revision, instance
 if string(bundle_take(&reader,16)) != string(authority[:]) ||
    bundle_uint(&reader,4) != u64(len(key.id)) ||
    string(bundle_take(&reader,len(key.id))) != key.id ||
    bundle_uint(&reader,8) != u64(key.sequence) || bundle_uint(&reader,8) != u64(commit) ||
    string(bundle_take(&reader,32)) != string(r[:]) || string(bundle_take(&reader,32)) != string(i[:]) ||
    reader.failed || bundle_hash(reader.rest) != revision { return nil, nil, false }
 entries: [BUNDLE_MAX_ENTRIES]Bundle_Entry
 _, index, valid := parse_bundle(reader.rest,&entries)
 if !valid { return nil, nil, false }
 return reader.rest, entries[index].bytes, true
}
