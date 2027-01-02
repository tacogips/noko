package publiccatalog

import "core:strings"

Bundle_Kind :: enum u8 { Local_Path, Managed_Reference }

// One launch registered handle. A client value is only ever compared with it.
Managed_Bundle :: struct { handle, file: string }

@(private)
bundle_value_ok :: proc(value: string) -> bool {
 return len(strings.trim_space(value)) != 0 && strings.index_byte(value, 0) < 0
}

// The registered file of a handle. The client value is never used as a path.
managed_bundle :: proc(table: []Managed_Bundle, value: string) -> (file: string, code: Code) {
 if !bundle_value_ok(value) { return "", .Unsupported_Bundle_Reference }
 for entry in table {
  if entry.handle == value { return entry.file, .None }
 }
 return "", .Unsupported_Bundle_Reference
}

// The path below the granted root, borrowed from value. This is the lexical
// admission only. The adapter that opens it must also refuse symlinks.
local_bundle_path :: proc(root, value: string, locally_trusted: bool) -> (relative: string, code: Code) {
 if !locally_trusted || len(root) == 0 || root[len(root)-1] == '/' || !bundle_value_ok(value) {
  return "", .Unsupported_Bundle_Reference
 }
 if len(value) <= len(root)+1 || !strings.has_prefix(value, root) || value[len(root)] != '/' {
  return "", .Unsupported_Bundle_Reference
 }
 relative = value[len(root)+1:]
 rest := relative
 for {
  end := strings.index_byte(rest, '/')
  component := rest if end < 0 else rest[:end]
  if component == "" || component == "." || component == ".." { return "", .Unsupported_Bundle_Reference }
  if end < 0 { break }
  rest = rest[end+1:]
 }
 return relative, .None
}
