#+test
#+build darwin
package main

import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import catalog "../../catalog"
import dc "../../definitioncli"
import pdfcli "../../pdfcli"

@(test)
definition_cli_dispatch_claims_only_its_words :: proc(t: ^testing.T) {
 for args in ([][]string{{"versions"}, {"versions", "demo"}, {"version", "show"}, {"version", "bogus"}, {"definition", "history"}, {"definition", "show"}, {"definition", "diff"}, {"definition", "update"}, {"definition", "restore"}, {"definition", "import"}, {"definition", "export"}, {"restore"}, {"restore", "demo"}}) {
  testing.expect(t, lifecycle_selected(args))
 }
 for args in ([][]string{{"version"}, {"catalog", "versions"}}) {
  testing.expect(t, !lifecycle_selected(args))
 }
 bare, bare_claimed := workflow_definition_unsupported({"definition"})
 testing.expect(t, bare_claimed && bare == WORKFLOW_UNSUPPORTED)
 unknown, unknown_claimed := workflow_definition_unsupported({"definition", "other"})
 testing.expect(t, unknown_claimed && unknown == "unknown definition action other\n")
 version, version_claimed := workflow_definition_unsupported({"version"})
 testing.expect(t, version_claimed && version == WORKFLOW_UNSUPPORTED)
 _, run_claimed := workflow_definition_unsupported({"run", "definition"})
 testing.expect(t, !run_claimed)
}

@(test)
definition_cli_paths_collapse_and_refuse_parents :: proc(t: ^testing.T) {
 relative, relative_ok := definition_cli_path("/work/dir", "./out//bundle/", context.temp_allocator)
 testing.expect(t, relative_ok && relative == "/work/dir/out/bundle")
 absolute, absolute_ok := definition_cli_path("/work", "/else/x", context.temp_allocator)
 testing.expect(t, absolute_ok && absolute == "/else/x")
 for path in ([]string{"", "..", "a/../b", "/"}) {
  _, ok := definition_cli_path("/work", path, context.temp_allocator)
  testing.expect(t, !ok)
 }
 refused_bundle_publications_keep_foreign_files(t)
 export_refuses_every_lost_allocation(t)
 export_replies_are_whole_or_refused(t)
 export_command_refuses_a_lost_reply(t)
 export_prepares_the_printed_destination(t)
}

// What another writer does while one bundle export runs.
@(private = "file")
Bundle_Fault :: struct {
 collide:     bool,     // takes the document's name before it is created
 substitute:  bool,     // swaps the staged bundle for another directory
 change:      bool,     // replaces the staged document before publication
 unrelated:   bool,     // adds a file to the bundle about to be replaced
 replaced:    bool,     // replaces the document of that bundle
 swap_holder: bool,     // puts another empty directory at the private name
 occupy:      bool,     // and takes the name again before it goes back
 keep, document: string, // paths in the destination, built before the export
 holder:      [64]u8,   // the staging directory, NUL padded
 hits:        int,      // placements whose identity was recorded
 broken:      bool,     // a placement failed
 injected:    Object_ID, // the file the other writer put
 directory:   Object_ID, // the directory the other writer put
}

// The private directory is removed only from a parent others cannot change,
// whatever the umask of the test run.
@(private = "file")
OWNER_ONLY :: os.Permissions{.Read_User, .Write_User, .Execute_User}

@(private = "file")
Object_ID :: struct {
 device, inode: u64,
}

// base/names, joined one checked component at a time.
@(private = "file")
under :: proc(base: string, names: ..string) -> (string, bool) {
 out := base
 for name in names {
  next, ok := child_of(out, name, context.temp_allocator)
  if !ok {return "", false}
  out = next
 }
 return out, true
}

// The object at path itself, not following a link.
@(private = "file")
observed :: proc(path: string) -> (Object_ID, bool) {
 name, ok := c_of(path, context.temp_allocator)
 st: posix.stat_t
 if !ok || posix.lstat(name, &st) != .OK {return {}, false}
 return {u64(st.st_dev), u64(st.st_ino)}, true
}

@(private = "file")
text_of_file :: proc(path: string) -> string {
 content, err := os.read_entire_file(path, context.temp_allocator)
 return string(content) if err == nil else ""
}

// The very object recorded, with its text. An equal copy is not it.
@(private = "file")
is_file :: proc(path: string, id: Object_ID, text: string) -> bool {
 now, ok := observed(path)
 return ok && id != (Object_ID{}) && now == id && text_of_file(path) == text
}

@(private = "file")
entry_count :: proc(path: string) -> int {
 entries, err := os.read_all_directory_by_path(path, context.temp_allocator)
 return len(entries) if err == nil else -1
}

// Records what was just placed at name below dir.
@(private = "file")
record :: proc(f: ^Bundle_Fault, dir: i32, name: cstring, into: ^Object_ID) {
 st: posix.stat_t
 if posix.fstatat(posix.FD(dir), name, &st, {.SYMLINK_NOFOLLOW}) != .OK {
  f.broken = true
  return
 }
 into^ = {u64(st.st_dev), u64(st.st_ino)}
 f.hits += 1
}

@(private = "file")
put_at :: proc(dir: i32, name: cstring, text: string) -> bool {
 fd := posix.openat(posix.FD(dir), name, {.CREAT, .EXCL, .WRONLY, .CLOEXEC}, {.IRUSR, .IWUSR})
 if fd < 0 {return false}
 written := posix.write(fd, raw_data(text), uint(len(text))) == len(text)
 return posix.close(fd) == .OK && written
}

// Writes "rival" at a path of the destination and records the file.
@(private = "file")
place_at :: proc(f: ^Bundle_Fault, path: string) {
 id: Object_ID
 ok := os.write_entire_file(path, "rival") == nil
 if ok {id, ok = observed(path)}
 if !ok {
  f.broken = true
  return
 }
 f.injected = id
 f.hits += 1
}

@(private = "file")
bundle_host :: proc(f: ^Bundle_Fault) -> File_Write {
 return {
  data = f,
  staged = proc(data: rawptr, parent: i32, holder: cstring) {
   f := (^Bundle_Fault)(data)
   copy(f.holder[:len(f.holder) - 1], string(holder))
  },
  open = proc(data: rawptr, dir: i32, name: cstring) {
   f := (^Bundle_Fault)(data)
   if !f.collide {return}
   if put_at(dir, name, "rival") {record(f, dir, name, &f.injected)} else {f.broken = true}
  },
  publish = proc(data: rawptr, dir: i32, name: cstring) {
   f := (^Bundle_Fault)(data)
   if f.substitute {
    other := i32(-1)
    if dc_renameatx(dir, name, dir, "moved", RENAME_EXCL_FLAG) == 0 && posix.mkdirat(posix.FD(dir), name, {.IRUSR, .IWUSR, .IXUSR}) == .OK {
     other = i32(posix.openat(posix.FD(dir), name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {}))
    }
    st: posix.stat_t
    if other >= 0 && put_at(other, "workflow.json", "rival") && posix.fstatat(posix.FD(dir), name, &st, {.SYMLINK_NOFOLLOW}) == .OK {
     f.directory = {u64(st.st_dev), u64(st.st_ino)}
     record(f, other, "workflow.json", &f.injected)
    } else {
     f.broken = true
    }
    if other >= 0 {_ = posix.close(posix.FD(other))}
   }
   if f.change {
    bundle := i32(posix.openat(posix.FD(dir), name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {}))
    if bundle >= 0 && posix.unlinkat(posix.FD(bundle), "workflow.json", {}) == .OK && put_at(bundle, "workflow.json", "rival") {
     record(f, bundle, "workflow.json", &f.injected)
    } else {
     f.broken = true
    }
    if bundle >= 0 {_ = posix.close(posix.FD(bundle))}
   }
   if f.unrelated {place_at(f, f.keep)}
   if f.replaced {
    if os.remove(f.document) == nil {place_at(f, f.document)} else {f.broken = true}
   }
  },
  remove_holder = proc(data: rawptr, dir: i32, name: cstring) {
   f := (^Bundle_Fault)(data)
   if !f.swap_holder {return}
   if posix.renameat(posix.FD(dir), name, posix.FD(dir), "held") == .OK && posix.mkdirat(posix.FD(dir), name, {.IRUSR, .IWUSR, .IXUSR}) == .OK {
    record(f, dir, name, &f.directory)
   } else {
    f.broken = true
   }
  },
  restore_holder = proc(data: rawptr, dir: i32, name: cstring) {
   f := (^Bundle_Fault)(data)
   if f.occupy && posix.mkdirat(posix.FD(dir), name, {.IRUSR, .IWUSR, .IXUSR}) != .OK {f.broken = true}
  },
 }
}

// A new resolved directory below TMPDIR, removed by the caller.
@(private = "file")
private_tree :: proc(t: ^testing.T) -> (made, directory: string) {
 base, have_base := os.lookup_env("TMPDIR", context.temp_allocator)
 if !have_base || base == "" {base = "/tmp"}
 created, made_error := os.make_directory_temp(base, "noko-bundle-test-*", context.temp_allocator)
 if !testing.expect(t, made_error == nil) {return}
 made = created
 resolved: [1024]u8 // PATH_MAX on Darwin
 given, copied := c_of(made, context.temp_allocator)
 if !testing.expect(t, copied && posix.realpath(given, raw_data(resolved[:])) != nil) {return}
 name := strings.clone_from_cstring(cstring(raw_data(resolved[:])), context.temp_allocator) or_else ""
 if !testing.expect(t, private_base(name)) {return}
 return made, name
}

// A failed publication keeps the destination and every file another writer put
// in the staging directory. An exchange removes only the bundle and document
// that were checked, and only the verified private directory is removed. The
// healthy rows leave nothing behind.
@(private = "file")
refused_bundle_publications_keep_foreign_files :: proc(t: ^testing.T) {
 made, directory := private_tree(t)
 defer if made != "" {os.remove_all(made)}
 if directory == "" {return}

 // The identity predicate refuses an equal copy.
 first, first_made := under(directory, "first")
 second, second_made := under(directory, "second")
 if !testing.expect(t, first_made && second_made) {return}
 if !testing.expect(t, os.write_entire_file(first, "rival") == nil && os.write_entire_file(second, "rival") == nil) {return}
 original, seen := observed(first)
 testing.expect(t, seen && is_file(first, original, "rival") && !is_file(second, original, "rival"))

 root: catalog.Verified_Root
 Row :: struct {
  fault:     Bundle_Fault,
  published: bool,
  // Entries beside the destination, counting it.
  entries:   int,
 }
 rows := []Row{
  {published = true, entries = 1},
  {fault = {collide = true}, entries = 2},
  {fault = {substitute = true}, entries = 2},
  {fault = {change = true}, entries = 2},
  {fault = {unrelated = true}, published = true, entries = 2},
  {fault = {replaced = true}, published = true, entries = 2},
  {fault = {swap_holder = true}, published = true, entries = 3},
  {fault = {swap_holder = true, occupy = true}, published = true, entries = 4},
 }
 names := [?]string{"row-0", "row-1", "row-2", "row-3", "row-4", "row-5", "row-6", "row-7"}
 for row, index in rows {
  work, work_made := under(directory, names[index])
  destination, destination_made := under(work, "out")
  document, document_made := under(destination, "workflow.json")
  keep, keep_made := under(destination, "keep.txt")
  if !testing.expect(t, work_made && destination_made && document_made && keep_made) {return}
  if !testing.expect(t, os.make_directory(work, OWNER_ONLY) == nil) {return}
  // A new destination, then the exchange over it.
  if !testing.expect_value(t, publish_export(root, destination, "old", false, false, context.temp_allocator), "") {return}
  testing.expect(t, entry_count(work) == 1 && text_of_file(document) == "old")
  old_directory, directory_seen := observed(destination)
  old_document, document_seen := observed(document)
  if !testing.expect(t, directory_seen && document_seen) {return}

  fault := row.fault
  fault.keep, fault.document = keep, document
  diagnostic := publish_export(root, destination, "new", true, false, context.temp_allocator, bundle_host(&fault))
  injected := row.fault.collide || row.fault.substitute || row.fault.change || row.fault.unrelated || row.fault.replaced || row.fault.swap_holder
  testing.expectf(t, !fault.broken && fault.hits == (1 if injected else 0), "row %d: %d injections", index, fault.hits)
  testing.expectf(t, diagnostic == ("" if row.published else "export filesystem error: publication failed"), "row %d: %q", index, diagnostic)
  testing.expectf(t, text_of_file(document) == ("new" if row.published else "old"), "row %d: destination", index)
  now_directory, _ := observed(destination)
  now_document, _ := observed(document)
  testing.expectf(t, (now_directory == old_directory) != row.published && (now_document == old_document) != row.published, "row %d: destination identity", index)
  testing.expectf(t, entry_count(work) == row.entries, "row %d: %d entries", index, entry_count(work))
  if row.entries == 1 {
   testing.expectf(t, entry_count(destination) == 1, "row %d: residue", index)
   continue
  }
  holder := string(cstring(raw_data(fault.holder[:])))
  staging, staging_made := under(work, holder)
  if !testing.expectf(t, staging_made, "row %d: no staging directory", index) {return}
  if row.fault.swap_holder {
   // The substitute survives, at its name or where the capture left it.
   at := staging
   if row.fault.occupy {
    at = strings.concatenate({staging, ASIDE_NAME}, context.temp_allocator) or_else ""
   }
   now, found := observed(at)
   testing.expectf(t, found && now == fault.directory && entry_count(at) == 0, "row %d: the substitute", index)
   moved, moved_made := under(work, "held")
   testing.expectf(t, moved_made && entry_count(moved) == 0, "row %d: the moved directory", index)
   continue
  }
  left, left_made := under(staging, "bundle", "keep.txt" if row.fault.unrelated else "workflow.json")
  if !testing.expect(t, left_made) {return}
  testing.expectf(t, is_file(left, fault.injected, "rival"), "row %d: the foreign file changed", index)
  if row.fault.substitute {
   bundle, bundle_made := under(staging, "bundle")
   now, found := observed(bundle)
   testing.expectf(t, bundle_made && found && now == fault.directory, "row %d: the substitute directory", index)
  }
  if row.fault.unrelated {
   // The checked document is gone, only the unrelated file stays.
   bundle, bundle_made := under(staging, "bundle")
   testing.expectf(t, bundle_made && entry_count(bundle) == 1, "row %d: document left", index)
  }
 }

 // Where others may change names, the private directory is left in place.
 shared, shared_made := under(directory, "shared")
 destination, destination_made := under(shared, "out")
 if !testing.expect(t, shared_made && destination_made && os.make_directory(shared, OWNER_ONLY) == nil) {return}
 cshared, copied := c_of(shared, context.temp_allocator)
 if !testing.expect(t, copied && posix.chmod(cshared, {.IRUSR, .IWUSR, .IXUSR, .IRGRP, .IWGRP, .IXGRP}) == .OK) {return}
 testing.expect_value(t, publish_export(root, destination, "new", false, false, context.temp_allocator), "")
 testing.expect_value(t, entry_count(shared), 2)
}

// How many open descriptors are this object.
@(private = "file")
descriptors_on :: proc(id: Object_ID) -> (count: int) {
 for fd in 0 ..< 1024 {
  st: posix.stat_t
  if posix.fstat(posix.FD(fd), &st) == .OK && u64(st.st_dev) == id.device && u64(st.st_ino) == id.inode {count += 1}
 }
 return
}

// Each allocation of one exchange fails in turn, as does a destination that was
// lost. Every refusal keeps the old bundle and leaves no stage or descriptor.
@(private = "file")
export_refuses_every_lost_allocation :: proc(t: ^testing.T) {
 made, directory := private_tree(t)
 defer if made != "" {os.remove_all(made)}
 if directory == "" {return}
 work, work_made := under(directory, "work")
 destination, destination_made := under(work, "out")
 document, document_made := under(destination, "workflow.json")
 if !testing.expect(t, work_made && destination_made && document_made && os.make_directory(work, OWNER_ONLY) == nil) {return}
 root: catalog.Verified_Root
 if !testing.expect_value(t, publish_export(root, destination, "old", false, false, context.temp_allocator), "") {return}
 old_document, seen := observed(document)
 work_id, work_seen := observed(work)
 if !testing.expect(t, seen && work_seen) {return}

 for lost in ([]string{"", "out", destination[1:], "/"}) {
  testing.expectf(t, publish_export(root, lost, "new", true, false, context.temp_allocator) == "invalid export destination", "%q", lost)
 }
 _, rebased := definition_cli_path("", "relative", context.temp_allocator)
 testing.expect(t, !rebased)

 // Live and preview: the reply is built before either of them does anything.
 for dry_run in ([]bool{true, false}) {
  command := dc.Command{action = .Export, output = .Json, given = {.Dry_Run} if dry_run else {}}
  faulted := 0
  swept := false
  for fail_at in 0 ..< 4096 {
   arena: virtual.Arena
   if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) {return}
   defer virtual.arena_destroy(&arena)
   fail := Typed_Fail{backing = virtual.arena_allocator(&arena), fail_at = fail_at}
   a := mem.Allocator{procedure = typed_fail_proc, data = &fail}
   reply, diagnostic := export_definition(root, work, "./out", "new", true, command, a)
   testing.expectf(t, (reply == "") == (diagnostic != ""), "allocation %d: %q and %q", fail_at, reply, diagnostic)
   testing.expectf(t, descriptors_on(work_id) == 0, "allocation %d: a descriptor was left open", fail_at)
   testing.expectf(t, entry_count(work) == 1, "allocation %d: residue", fail_at)
   if fail.seen <= fail_at {
    testing.expect_value(t, diagnostic, "")
    testing.expect_value(t, text_of_file(document), "old" if dry_run else "new")
    testing.expect(t, faulted > 0)
    swept = true
    break
   }
   faulted += 1
   if !testing.expectf(t, diagnostic != "" && is_file(document, old_document, "old"), "allocation %d: %q", fail_at, diagnostic) {return}
  }
  testing.expect(t, swept, "the sweep did not reach a clean run")
 }
}

// Every allocation of the reply itself, from the insertion into "files" to the
// last growth of the rendered text, refuses the whole reply; a healthy one names
// exactly workflow.json in all three formats.
@(private = "file")
export_replies_are_whole_or_refused :: proc(t: ^testing.T) {
 Row :: struct {
  command: dc.Command,
  text:    string,
 }
 rows := []Row{
  {{action = .Export, output = .Json}, `{"destination":"/w/out","files":["workflow.json"]}` + "\n"},
  {{action = .Export, output = .Json, given = {.Dry_Run}}, `{"destination":"/w/out","dryRun":true,"files":["workflow.json"]}` + "\n"},
  {{action = .Export, output = .Text}, "{\n  \"destination\": \"/w/out\",\n  \"files\": [\n    \"workflow.json\"\n  ]\n}\n"},
  {{action = .Export, output = .Table}, "FIELD\tVALUE\ndestination\t\"/w/out\"\nfiles\t[\"workflow.json\"]\n"},
  {{action = .Export, output = .Text, given = {.Dry_Run}}, "{\n  \"destination\": \"/w/out\",\n  \"dryRun\": true,\n  \"files\": [\n    \"workflow.json\"\n  ]\n}\n"},
  {{action = .Export, output = .Table, given = {.Dry_Run}}, "FIELD\tVALUE\ndestination\t\"/w/out\"\ndryRun\ttrue\nfiles\t[\"workflow.json\"]\n"},
 }
 for row in rows {
  refused := 0
  clean := false
  for fail_at in 0 ..< 256 {
   arena: virtual.Arena
   if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) {return}
   defer virtual.arena_destroy(&arena)
   fail := Typed_Fail{backing = virtual.arena_allocator(&arena), fail_at = fail_at}
   text, prepared := export_text(row.command, "/w/out", mem.Allocator{procedure = typed_fail_proc, data = &fail})
   if fail.seen <= fail_at {
    testing.expectf(t, prepared && text == row.text, "%v: %q", row.command.output, text)
    clean = true
    break
   }
   refused += 1
   testing.expectf(t, !prepared && text == "", "%v allocation %d: %q", row.command.output, fail_at, text)
  }
  testing.expectf(t, refused > 0 && clean, "%v %v: %d refusals", row.command.output, row.command.given, refused)
 }
}

@(private = "file")
Written :: struct {
 out, err:   strings.Builder,
 out_writes: int,
}

@(private = "file")
record_write :: proc(data: rawptr, stream: pdfcli.Stream, text: string) -> bool {
 w := (^Written)(data)
 if stream == .Out {
  w.out_writes += 1
  strings.write_string(&w.out, text)
 } else {
  strings.write_string(&w.err, text)
 }
 return true
}

// Every allocation up to the finished reply fails in turn, in every format, live
// and preview, through the command's own output branch. A lost one exits 1 with
// no stdout, before anything is staged; the healthy run writes the reply once.
@(private = "file")
export_command_refuses_a_lost_reply :: proc(t: ^testing.T) {
 made, directory := private_tree(t)
 defer if made != "" {os.remove_all(made)}
 if directory == "" {return}
 work, work_made := under(directory, "command")
 destination, destination_made := under(work, "out")
 document, document_made := under(destination, "workflow.json")
 if !testing.expect(t, work_made && destination_made && document_made && os.make_directory(work, OWNER_ONLY) == nil) {return}
 spelled, spell_error := strings.concatenate({work, "/./out"}, context.temp_allocator)
 if !testing.expect(t, spell_error == nil) {return}
 root: catalog.Verified_Root
 if !testing.expect_value(t, publish_export(root, destination, "old", false, false, context.temp_allocator), "") {return}
 old_document, seen := observed(document)
 work_id, work_seen := observed(work)
 if !testing.expect(t, seen && work_seen) {return}

 for output in ([]dc.Output{.Json, .Text, .Table}) {
  for dry_run in ([]bool{true, false}) {
   command := dc.Command{action = .Export, output = output, given = {.Dry_Run} if dry_run else {}}

   // How many allocations build the destination and the reply.
   counting_arena: virtual.Arena
   if !testing.expect(t, virtual.arena_init_growing(&counting_arena) == nil) {return}
   defer virtual.arena_destroy(&counting_arena)
   counting := Typed_Fail{backing = virtual.arena_allocator(&counting_arena), fail_at = -1}
   counted := mem.Allocator{procedure = typed_fail_proc, data = &counting}
   counted_spelled, _, valid := definition_cli_paths(work, "./out", counted)
   if !testing.expect(t, valid) {return}
   text, prepared := export_text(command, counted_spelled, counted)
   if !testing.expect(t, prepared && text == command_reply(output, spelled, dry_run) && counting.seen > 0) {return}

   for fail_at in 0 ..< counting.seen {
    arena: virtual.Arena
    if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) {return}
    defer virtual.arena_destroy(&arena)
    fail := Typed_Fail{backing = virtual.arena_allocator(&arena), fail_at = fail_at}
    written := Written{out = strings.builder_make(context.temp_allocator), err = strings.builder_make(context.temp_allocator)}
    staged := 0
    code := export_command(
     root, work, "./out", "new", true, command, mem.Allocator{procedure = typed_fail_proc, data = &fail},
     File_Write{data = &staged, staged = count_staged}, {data = &written, write = record_write},
    )
    testing.expectf(t, fail.seen > fail_at, "%v dry_run=%v allocation %d was never made", output, dry_run, fail_at)
    testing.expectf(t, code == 1 && written.out_writes == 0 && strings.to_string(written.err) != "", "%v dry_run=%v allocation %d: %d %q", output, dry_run, fail_at, code, strings.to_string(written.out))
    testing.expectf(t, staged == 0 && entry_count(work) == 1, "%v dry_run=%v allocation %d: staged %d", output, dry_run, fail_at, staged)
    testing.expect(t, is_file(document, old_document, "old"))
    testing.expect_value(t, descriptors_on(work_id), 0)
   }

   // Preview runs first, so the bundle is still the old one there.
   written := Written{out = strings.builder_make(context.temp_allocator), err = strings.builder_make(context.temp_allocator)}
   staged := 0
   code := export_command(
    root, work, "./out", "old", true, command, context.temp_allocator,
    File_Write{data = &staged, staged = count_staged}, {data = &written, write = record_write},
   )
   testing.expect_value(t, code, 0)
   testing.expect_value(t, written.out_writes, 1)
   testing.expect_value(t, strings.to_string(written.out), command_reply(output, spelled, dry_run))
   testing.expect_value(t, strings.to_string(written.err), "")
   testing.expect_value(t, staged, 0 if dry_run else 1)
   testing.expect_value(t, text_of_file(document), "old")
   testing.expect_value(t, descriptors_on(work_id), 0)
   seen_again: bool
   old_document, seen_again = observed(document)
   if !testing.expect(t, seen_again) {return}
  }
 }
}

// The expected stdout of one export, spelled out here rather than rendered.
@(private = "file")
command_reply :: proc(output: dc.Output, destination: string, dry_run: bool) -> string {
 marker: string
 switch output {
 case .Json:
  return json_reply(destination, dry_run)
 case .Text:
  marker = "  \"dryRun\": true,\n" if dry_run else ""
  return strings.concatenate({"{\n  \"destination\": \"", destination, "\",\n", marker, "  \"files\": [\n    \"workflow.json\"\n  ]\n}\n"}, context.temp_allocator)
 case .Table:
  marker = "dryRun\ttrue\n" if dry_run else ""
  return strings.concatenate({"FIELD\tVALUE\ndestination\t\"", destination, "\"\n", marker, "files\t[\"workflow.json\"]\n"}, context.temp_allocator)
 }
 return ""
}

@(private = "file")
count_staged :: proc(data: rawptr, parent: i32, holder: cstring) {
 (^int)(data)^ += 1
}

// A lost join of the printed destination refuses before anything is staged, in a
// preview too. The printed form keeps the caller's spelling and only a preview
// is marked as one.
@(private = "file")
export_prepares_the_printed_destination :: proc(t: ^testing.T) {
 made, directory := private_tree(t)
 defer if made != "" {os.remove_all(made)}
 if directory == "" {return}
 work, work_made := under(directory, "prepared")
 destination, destination_made := under(work, "out")
 document, document_made := under(destination, "workflow.json")
 if !testing.expect(t, work_made && destination_made && document_made && os.make_directory(work, OWNER_ONLY) == nil) {return}
 spelled, spell_error := strings.concatenate({work, "/./out"}, context.temp_allocator)
 verbatim, verbatim_error := strings.concatenate({destination, "/."}, context.temp_allocator)
 if !testing.expect(t, spell_error == nil && verbatim_error == nil) {return}
 root: catalog.Verified_Root
 staged := 0
 host := File_Write{data = &staged, staged = count_staged}

 live_command := dc.Command{action = .Export, output = .Json}
 preview_command := dc.Command{action = .Export, output = .Json, given = {.Dry_Run}}
 // Nothing exists yet, then a bundle does.
 old_directory, old_document: Object_ID
 for exists in ([]bool{false, true}) {
  for dry_run in ([]bool{true, false}) {
   arena: virtual.Arena
   if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) {return}
   defer virtual.arena_destroy(&arena)
   // The join of a relative target is the first allocation.
   fail := Typed_Fail{backing = virtual.arena_allocator(&arena), fail_at = 0}
   before := staged
   printed, diagnostic := export_definition(root, work, "./out", "lost", true, preview_command if dry_run else live_command, mem.Allocator{procedure = typed_fail_proc, data = &fail}, host)
   testing.expect(t, fail.seen > 0)
   testing.expectf(t, printed == "" && diagnostic == "invalid export destination", "exists=%v dry_run=%v: %q %q", exists, dry_run, printed, diagnostic)
   testing.expect_value(t, staged, before)
   if !exists {
    testing.expect_value(t, entry_count(work), 0)
    continue
   }
   testing.expect_value(t, entry_count(work), 1)
   now, found := observed(destination)
   testing.expect(t, found && now == old_directory && is_file(document, old_document, "one"))
  }
  if exists {break}

  printed, diagnostic := export_definition(root, work, "./out", "one", false, live_command, context.temp_allocator, host)
  testing.expect_value(t, diagnostic, "")
  testing.expect_value(t, printed, json_reply(spelled, false))
  testing.expect_value(t, staged, 1)
  testing.expect_value(t, text_of_file(document), "one")
  seen_directory, seen_document: bool
  old_directory, seen_directory = observed(destination)
  old_document, seen_document = observed(document)
  if !testing.expect(t, seen_directory && seen_document) {return}
 }

 preview, preview_diagnostic := export_definition(root, work, "./out", "two", true, preview_command, context.temp_allocator, host)
 testing.expect_value(t, preview_diagnostic, "")
 testing.expect_value(t, preview, json_reply(spelled, true))
 testing.expect_value(t, staged, 1)
 testing.expect(t, is_file(document, old_document, "one"))

 absolute, absolute_diagnostic := export_definition(root, work, verbatim, "two", true, preview_command, context.temp_allocator, host)
 testing.expect_value(t, absolute_diagnostic, "")
 testing.expect_value(t, absolute, json_reply(verbatim, true))
}

@(private = "file")
json_reply :: proc(destination: string, dry_run: bool) -> string {
 marker := `"dryRun":true,` if dry_run else ""
 return strings.concatenate({`{"destination":"`, destination, `",`, marker, `"files":["workflow.json"]}`, "\n"}, context.temp_allocator)
}
