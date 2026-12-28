package flowplan

import "core:mem"
import "core:unicode/utf8"

// The caller supplies a validated index in path order. All data is borrowed
// for resolution. The returned dynamic array owns the compiler document.
Bundle_Asset :: struct {
 path: string,
 directory, executable: bool,
 bytes: []u8,
}
Bundle_Error :: enum { None, Invalid, Limit, Out_Of_Memory }

@(private)
Bundle_Projection :: struct {
 assets: []Bundle_Asset,
 output: [dynamic]u8,
 allocator: mem.Allocator,
 payload_budget: int,
}

@(private)
BUNDLE_DOCUMENT_LIMIT :: 1024*1024

@(private)
bundle_reserve :: proc(p: ^Bundle_Projection, size: int) -> Bundle_Error {
 if size > BUNDLE_DOCUMENT_LIMIT-len(p.output) { return .Limit }
 needed := len(p.output)+size
 if needed > cap(p.output) {
  if reserve(&p.output,min(BUNDLE_DOCUMENT_LIMIT,max(needed,2*cap(p.output)))) != nil { return .Out_Of_Memory }
 }
 return .None
}

@(private)
bundle_emit :: proc(p: ^Bundle_Projection, bytes: []u8) -> Bundle_Error {
 if e := bundle_reserve(p,len(bytes)); e != .None { return e }
 if _, err := append(&p.output,..bytes); err != nil { return .Out_Of_Memory }
 return .None
}

@(private)
bundle_token :: proc(s: ^Schema, i: u32) -> []u8 {
 return s.source[s.tape[i].start:s.tape[i].end]
}

@(private)
bundle_asset :: proc(p: ^Bundle_Projection, s: ^Schema, token: u32, directory, executable: bool) -> (Bundle_Asset, bool) {
 if s.tape[token].kind != .Text { return {}, false }
 path := decoded(s,token)
 lo, hi := 0, len(p.assets)
 for lo < hi {
  mid := lo+(hi-lo)/2
  if p.assets[mid].path < path { lo = mid+1 } else { hi = mid }
 }
 if lo == len(p.assets) { return {}, false }
 asset := p.assets[lo]
 return asset, asset.path == path && asset.directory == directory && (!executable || asset.executable)
}

@(private)
bundle_prompt :: proc(p: ^Bundle_Projection, bytes: []u8) -> Bundle_Error {
 text := string(bytes)
 if !utf8.valid_string(text) { return .Invalid }
 name := transmute([]u8)string(`"text":`)
 encoded := encode_text(text,nil)
 if e := bundle_reserve(p,len(name)+encoded); e != .None { return e }
 if e := bundle_emit(p,name); e != .None { return e }
 start := len(p.output)
 if resize(&p.output,start+encoded) != nil { return .Out_Of_Memory }
 _ = encode_text(text,p.output[start:])
 return .None
}

@(private)
bundle_scan :: proc(source: []u8, s: ^Schema, a: mem.Allocator) -> Bundle_Error {
 if len(source) < 1 || len(source) > BUNDLE_DOCUMENT_LIMIT { return .Invalid }
 pool, pe := make([]u8,len(source),a)
 if pe != nil { return .Out_Of_Memory }
 tape, te := make([]Token,min(len(source),65536),a)
 if te != nil { delete(pool,a); return .Out_Of_Memory }
 s.source, s.pool, s.tape = source, pool, tape
 parsed := scan(source,pool,tape)
 if parsed.code == .Limit { return .Limit }
 if parsed.code != .None || tape[0].kind != .Object { return .Invalid }
 return .None
}

@(private)
bundle_scan_release :: proc(s: ^Schema, a: mem.Allocator) {
 if s.pool != nil { mem.zero_slice(s.pool); delete(s.pool,a) }
 if s.tape != nil { delete(s.tape,a) }
}

@(private)
bundle_concrete_node :: proc(p: ^Bundle_Projection, s: ^Schema, obj: u32, expected: string) -> Bundle_Error {
 id, kind := lookup_member(s,obj,"id"), lookup_member(s,obj,"kind")
 if id == 0 || kind == 0 || !id_field(s,id) || s.tape[kind].kind != .Text ||
    (expected != "" && decoded(s,id) != expected) { return .Invalid }
 node_kind := decoded(s,kind)
 seen_prompt: bool
 seen_assets: [5]bool
 assets := []string{"executable","scriptPath","containerfilePath","workingDirectory","contextPath"}
 rewrite := false
 for key := obj+1; key < s.tape[obj].next; key = s.tape[key+1].next {
  name := decoded(s,key)
  if name == "nodeFile" || name == "nodeRef" || name == "extends" { return .Invalid }
  if name == "promptTemplateFile" { rewrite = true }
  for asset_name in assets {
   if name == asset_name { rewrite = true; break }
  }
 }
 if !rewrite { return bundle_emit(p,bundle_token(s,obj)) }
 if e := bundle_emit(p,transmute([]u8)string("{")); e != .None { return e }
 written := false
 for key := obj+1; key < s.tape[obj].next; key = s.tape[key+1].next {
  name := decoded(s,key)
  value := key+1
  asset := false
  for asset_name, index in assets {
   if name != asset_name { continue }
   if seen_assets[index] || node_kind != "command" { return .Invalid }
   seen_assets[index], asset = true, true
   if _, ok := bundle_asset(p,s,value,index >= 3,index == 0); !ok { return .Invalid }
   break
  }
  if asset { continue }
  if written {
   if e := bundle_emit(p,transmute([]u8)string(",")); e != .None { return e }
  }
  written = true
  if name == "promptTemplateFile" {
   if seen_prompt || node_kind != "literal" || lookup_member(s,obj,"text") != 0 { return .Invalid }
   seen_prompt = true
   prompt, ok := bundle_asset(p,s,value,false,false)
   if !ok { return .Invalid }
   if e := bundle_prompt(p,prompt.bytes); e != .None { return e }
  } else {
   if e := bundle_emit(p,s.source[s.tape[key].start:s.tape[value].end]); e != .None { return e }
  }
 }
 return bundle_emit(p,transmute([]u8)string("}"))
}

@(private)
bundle_node :: proc(p: ^Bundle_Projection, s: ^Schema, obj: u32) -> Bundle_Error {
 if s.tape[obj].kind != .Object { return .Invalid }
 if lookup_member(s,obj,"nodeFile") == 0 { return bundle_concrete_node(p,s,obj,"") }
 f: Fields
 if !fields(s,obj,{"id","nodeFile"},2,&f) || !id_field(s,f.values[0]) { return .Invalid }
 payload, ok := bundle_asset(p,s,f.values[1],false,false)
 if !ok { return .Invalid }
 // Count every referenced payload before allocating its scan buffers.
 if len(payload.bytes) > p.payload_budget { return .Limit }
 p.payload_budget -= len(payload.bytes)
 node: Schema
 err := bundle_scan(payload.bytes,&node,p.allocator)
 defer bundle_scan_release(&node,p.allocator)
 if err != .None { return err }
 return bundle_concrete_node(p,&node,0,decoded(s,f.values[0]))
}

@(private)
bundle_definition :: proc(p: ^Bundle_Projection, s: ^Schema, def: u32, cursor: ^u32) -> Bundle_Error {
 if s.tape[def].kind != .Object { return .Invalid }
 // The ordinary compiler still checks the full closed schema, including
 // repeated nodes/bases fields and the existence of any declared base.
 for key := def+1; key < s.tape[def].next; key = s.tape[key+1].next {
  value := key+1
  switch decoded(s,key) {
  case "nodes":
   if s.tape[value].kind != .Array { return .Invalid }
   for node := value+1; node < s.tape[value].next; node = s.tape[node].next {
    if e := bundle_emit(p,s.source[cursor^:s.tape[node].start]); e != .None { return e }
    if e := bundle_node(p,s,node); e != .None { return e }
    cursor^ = s.tape[node].end
   }
  case "bases":
   if def != 0 || s.tape[value].kind != .Array { return .Invalid }
   for base := value+1; base < s.tape[value].next; base = s.tape[base].next {
    if e := bundle_definition(p,s,base,cursor); e != .None { return e }
   }
  }
 }
 return .None
}

resolve_bundle :: proc(source: []u8, assets: []Bundle_Asset, a: mem.Allocator) -> ([dynamic]u8, Bundle_Error) {
 state: Schema
 err := bundle_scan(source,&state,a)
 defer bundle_scan_release(&state,a)
 if err != .None { return nil, err }
 p := Bundle_Projection{assets = assets, allocator = a, payload_budget = BUNDLE_DOCUMENT_LIMIT}
 p.output.allocator = a
 published := false
 defer if !published { mem.zero_slice(p.output[:]); delete(p.output) }
 cursor: u32
 if e := bundle_definition(&p,&state,0,&cursor); e != .None { return nil, e }
 if e := bundle_emit(&p,source[cursor:]); e != .None { return nil, e }
 published = true
 return p.output, .None
}
