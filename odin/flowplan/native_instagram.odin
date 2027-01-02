package flowplan

import dec "core:strconv"
import ig "../connectors/instagram/spec"

instagram_workflow_lookup :: proc(local: string) -> Social_Row {
 return instagram_workflow_row(ig.resolve(local))
}

instagram_workflow_row :: proc(id: ig.ID) -> Social_Row {
 if !ig.saved(id) {return {}}
 row := ig.get(id)
 return {u16(id), row.name, .Required if row.effect == .Mutation else .None}
}

instagram_workflow_decode :: proc(id: ig.ID, value: Social_Literal) -> (ig.Operands, bool) {
 return instagram_workflow_tape(id, value.tape, value.pool, value.source, value.index)
}

// Reads a checked literal tape supplied by the compiler. Returned strings
// borrow only tape backing bytes and the checked decoded pool.
instagram_workflow_tape :: proc(id: ig.ID, tape: []Token, pool, source: []u8, index: u32) -> (ig.Operands, bool) {
 if !ig.saved(id) || !instagram_token(tape, index, .Object) {return nil, false}
 outer := tape[index]
 selection: ig.Selection
 login: ig.Login
 file: ig.FileRef
 for i := index+1; i < outer.next; {
  if !instagram_token(tape, i, .Key) || i+1 >= outer.next {return nil, false}
  key, ok := instagram_span(pool, tape[i].offset, tape[i].size)
  if !ok {return nil, false}
  v := i+1
  part := tape[v]
  if part.next <= v || part.next > outer.next {return nil, false}
  i = part.next
  if key == "login" {
   if login != .Invalid || part.kind != .Text {return nil, false}
   text, read := instagram_span(pool, part.offset, part.size)
   if !read {return nil, false}
   login = ig.login_mode(text)
   if login == .Invalid {return nil, false}
   continue
  }
  if key == "account-id" || (id == .Media_List && key == "accountId") {
   key = "target-account"
  }
  if key == "cursor" {key = "after"}
  field, found := ig.key_of(key)
  if !found || field in selection.present {return nil, false}
  selection.present += ig.Keys{field}
  if field == .Input {
   file, ok = instagram_file(tape, pool, source, v)
   if !ok {return nil, false}
   selection.values[field] = file.path
  } else if field == .Fields {
   if part.kind != .Array {return nil, false}
   for j := v+1; j < part.next; j += 1 {
    if tape[j].kind != .Text || tape[j].next != j+1 ||
       int(selection.field_count) == len(selection.fields) {return nil, false}
    selection.fields[selection.field_count], ok = instagram_span(pool, tape[j].offset, tape[j].size)
    if !ok {return nil, false}
    selection.field_count += 1
   }
  } else if part.kind == .Text {
   selection.values[field], ok = instagram_span(pool, part.offset, part.size)
   if !ok {return nil, false}
  } else if part.kind == .Number && (field == .Limit || field == .Comments_Limit || field == .Offset || field == .Max_Width) {
   if part.end < part.start {return nil, false}
   selection.values[field], ok = instagram_span(source, part.start, part.end-part.start)
   if !ok {return nil, false}
  } else if part.kind == .True && (field == .Hide_Caption || field == .Omit_Script) {
   selection.values[field] = "true"
  } else {return nil, false}
 }
 operand := ig.operands_for(id, login, selection, file)
 if ig.validate(id, operand) != .Ok {return nil, false}
 return operand, true
}

@(private)
instagram_token :: proc(tape: []Token, index: u32, kind: Token_Kind) -> bool {
 return u64(index) < u64(len(tape)) && tape[index].kind == kind &&
        tape[index].next > index && u64(tape[index].next) <= u64(len(tape))
}

@(private)
instagram_span :: proc(bytes: []u8, offset, size: u32) -> (string, bool) {
 if u64(offset)+u64(size) > u64(len(bytes)) {return "", false}
 return string(bytes[offset:u64(offset)+u64(size)]), true
}

@(private)
instagram_file :: proc(tape: []Token, pool, source: []u8, index: u32) -> (ig.FileRef, bool) {
 if !instagram_token(tape, index, .Object) {return {}, false}
 file: ig.FileRef
 end := tape[index].next
 for i := index+1; i < end; {
  if !instagram_token(tape, i, .Key) || i+1 >= end {return {}, false}
  key, read := instagram_span(pool, tape[i].offset, tape[i].size)
  if !read {return {}, false}
  value := tape[i+1]
  if value.next != i+2 {return {}, false}
  i = value.next
  switch key {
  case "path":
   if file.path != "" || value.kind != .Text {return {}, false}
   file.path, read = instagram_span(pool, value.offset, value.size)
   if !read || !ig.relative_path(file.path) {return {}, false}
  case "length":
   if file.length != 0 || value.kind != .Number || value.end < value.start {return {}, false}
   size, valid := instagram_span(source, value.start, value.end-value.start)
   if !valid {return {}, false}
   file.length, read = ig.decimal(size)
   if !read || file.length == 0 {return {}, false}
  case "sha256":
   if file.sha256 != {} || value.kind != .Text {return {}, false}
   encoded, valid := instagram_span(pool, value.offset, value.size)
   if !valid || !ig.hex_text(encoded, 64) {return {}, false}
   for &byte, j in file.sha256 {
    n, ok := dec.parse_u64(encoded[2*j:2*j+2], 16)
    if !ok || n > 255 {return {}, false}
    byte = u8(n)
   }
   if file.sha256 == {} {return {}, false}
  case: return {}, false
  }
 }
 return file, file.path != "" && file.length != 0 && file.sha256 != {}
}
