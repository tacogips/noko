package instagram_reader

import "core:mem"
import ig ".."
import spec "../spec"
import soc "../../soceffects"
import secret "../../secret"

// The host authorizes and revalidates the bindings at each shared effect
// boundary. The credential and callback state are borrowed synchronously.
Request :: struct {
 view: spec.Read,
 credential: soc.Credential,
 out: []u8,
 written: int,
 upstream: ^soc.Context,
 target_store: [soc.MAX_TARGET]u8,
}

execute :: proc(ctx: ^soc.Context, access: soc.Access, view: spec.Read,
                credential: soc.Credential, out: []u8, allocator: mem.Allocator) -> (int, soc.Outcome) {
 if ctx == nil || access.family != .Instagram || access.operation != u16(view.id) ||
    spec.validate(view.id, view) != .Ok {return 0, {category = .Invalid}}
 host := ig.graph_host(view.login)
 if view.id == .OEmbed {host = "graph.facebook.com"}
 if credential.host != host || credential.header != "Authorization" ||
    credential.prefix != "Bearer " || credential.value == nil {return 0, {category = .Denied}}
 state := Request{view = view, credential = credential, out = out, upstream = ctx}
 exchange := ctx^
 exchange.user = &state
 exchange.live = read_live
 exchange.authorize = read_authorize
 result, _ := soc.read_pages(&exchange, access, view.selection.values[.After],
  {pages = 1, bytes = spec.REPLY_LIMIT, cursor_bytes = 4096}, build, decode, allocator)
 if result.category != .Complete {return 0, result}
 result.written = state.written
 return state.written, result
}

@(private)
read_live :: proc(user: rawptr) -> bool {
 state := (^Request)(user)
 return state.upstream.live != nil && state.upstream.live(state.upstream.user)
}

@(private)
read_authorize :: proc(user: rawptr, request: soc.Authorization) -> bool {
 state := (^Request)(user)
 return state.upstream.authorize != nil && state.upstream.authorize(state.upstream.user, request)
}

@(private)
build :: proc(user: rawptr, cursor: string, allocator: mem.Allocator) -> (soc.Wire, bool) {
 state := (^Request)(user)
 if cursor != state.view.selection.values[.After] {return {}, false}
 path, ok := target(state.view, state.target_store[:])
 if !ok {return {}, false}
 return soc.Wire{method = .GET, authority = state.credential.host, target = path,
  credential = state.credential}, true
}

@(private)
decode :: proc(user: rawptr, response: ^soc.Response, allocator: mem.Allocator) -> (soc.Page, bool) {
 state := (^Request)(user)
 root, result := soc.decode_json(string(response.body), soc.json_bounds(spec.REPLY_LIMIT), allocator)
 if result != .Valid || root.kind != .Object {return {}, false}
 if _, failed := soc.json_member(root, "error"); failed {return {}, false}
 selected := root
 data, wrapped := soc.json_member(root, "data")
 paging, _ := soc.json_member(root, "paging")
 if !wrapped {data = root}
 #partial switch state.view.id {
 case .Business_Discovery:
  data, wrapped = soc.json_member(data, "business_discovery")
  if !wrapped || data.kind != .Object {return {}, false}
 case .Messages_List:
  selected, wrapped = soc.json_member(data, "messages")
  if !wrapped {return {}, false}
  data, wrapped = soc.json_member(selected, "data")
  if !wrapped || data.kind != .Array {return {}, false}
  paging, _ = soc.json_member(selected, "paging")
 case .Accounts_Instagram, .Accounts_Pages:
  if data.kind != .Array {return {}, false}
 }
 out := ig.Buffer{bytes = state.out}
 ig.put(&out, `{"data":`)
 credential := secret.expose(state.credential.value)
 items: u64
 if state.view.id == .Accounts_Instagram {
  ig.byte(&out, '[')
  for page in data.items {
   account, has_account := soc.json_member(page, "instagram_business_account")
   if !has_account || account.kind == .Null {continue}
   if account.kind != .Object || !ig.safe_value(account, credential) {return {}, false}
   if items > 0 {ig.byte(&out, ',')}
   ig.json_value(&out, account)
   items += 1
  }
  ig.byte(&out, ']')
 } else {
  if !ig.safe_value(data, credential) {return {}, false}
  ig.json_value(&out, data)
  items = u64(len(data.items)) if data.kind == .Array else 1
 }
 ig.put(&out, `,"paging":`)
 if !emit_paging(&out, paging, state.view.selection.values[.After], credential) {return {}, false}
 ig.put(&out, "}\n")
 if out.failed {return {}, false}
 state.written = out.used
 // A CLI request selects one page. Provider URLs are never followed.
 return {items = items}, true
}

@(private)
emit_paging :: proc(out: ^ig.Buffer, paging: soc.JSON_Node, after, credential: string) -> bool {
 if paging.kind == .Null {ig.put(out, "null"); return true}
 if paging.kind != .Object {return false}
 cursors, found := soc.json_member(paging, "cursors")
 if !found {ig.put(out, "{}"); return true}
 if cursors.kind != .Object {return false}
 ig.put(out, `{"cursors":{`)
 emitted := false
 keys := [2]string{"before", "after"}
 for key in keys {
  cursor, present := soc.json_member(cursors, key)
  if !present {continue}
  if cursor.kind != .String || !spec.cursor(cursor.text) ||
     (key == "after" && cursor.text == after) || !ig.safe_value(cursor, credential) {return false}
  if emitted {ig.byte(out, ',')}
  ig.quote(out, key)
  ig.byte(out, ':')
  ig.json_value(out, cursor)
  emitted = true
 }
 ig.put(out, "}}")
 return true
}
