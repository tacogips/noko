package main

// Pure argv parsing for consolidation. No file, store or socket is touched.

import "core:strings"
import catalog "../../catalog"

CONSOLIDATE_USAGE :: "usage: noko workflow consolidate --source ID --source-origin ID=SNAPSHOT (2 to 7 sources) --replacement FILE --retire deactivate --request KEY [--output text|json]\n"

CONSOLIDATE_SERVE_USAGE :: "usage: noko workflow serve --catalog --once --consolidate --replacement-bundle HANDLE=FILE [--replacement-bundle HANDLE=FILE ...]\n"

CONSOLIDATE_MAX_BUNDLES :: 8

Consolidate_Options :: struct {
 ids, origins: [catalog.CONSOLIDATE_MAX_SOURCES]string,
 count: int,
 replacement: string,
 request: catalog.Request_ID,
 json: bool,
}

// Strings borrow argv.
consolidate_parse :: proc(tail: []string) -> (Consolidate_Options, bool) {
 opts: Consolidate_Options
 if len(tail) == 0 || len(tail) % 2 != 0 || len(tail) > 4*catalog.CONSOLIDATE_MAX_SOURCES+8 { return {}, false }
 mappings: [catalog.CONSOLIDATE_MAX_SOURCES]string
 mapped := 0
 retire, output, has_request := false, false, false
 for i := 0; i < len(tail); i += 2 {
  flag, value := tail[i], tail[i+1]
  if len(value) == 0 { return {}, false }
  switch flag {
  case "--source":
   if opts.count == len(opts.ids) || !catalog.valid_id(value) { return {}, false }
   for previous in opts.ids[:opts.count] { if previous == value { return {}, false } }
   opts.ids[opts.count] = value
   opts.count += 1
  case "--source-origin":
   if mapped == len(mappings) { return {}, false }
   mappings[mapped] = value
   mapped += 1
  case "--replacement":
   if opts.replacement != "" || value == "-" { return {}, false }
   opts.replacement = value
  case "--retire":
   if retire || value != "deactivate" { return {}, false }
   retire = true
  case "--request":
   if has_request { return {}, false }
   key, ok := catalog.cli_key(value)
   if !ok { return {}, false }
   opts.request = key
   has_request = true
  case "--output":
   if output || (value != "text" && value != "json") { return {}, false }
   opts.json = value == "json"
   output = true
  case:
   return {}, false
  }
 }
 if opts.count < catalog.CONSOLIDATE_MIN_SOURCES || mapped != opts.count || opts.replacement == "" || !retire || !has_request { return {}, false }
 for mapping in mappings[:mapped] {
  cut := strings.index_byte(mapping, '=')
  if cut <= 0 || cut+1 == len(mapping) { return {}, false }
  index := -1
  for id, i in opts.ids[:opts.count] { if id == mapping[:cut] { index = i } }
  if index < 0 || opts.origins[index] != "" { return {}, false }
  opts.origins[index] = mapping[cut+1:]
 }
 return opts, true
}

Consolidate_Bundle :: struct { handle, file: string }
Consolidate_Serve_Options :: struct {
 bundles: [CONSOLIDATE_MAX_BUNDLES]Consolidate_Bundle,
 count: int,
}

// True when the catalog serve argv selects the consolidation host.
consolidate_serve_selected :: proc(tail: []string) -> bool {
 for arg in tail { if arg == "--consolidate" || arg == "--replacement-bundle" { return true } }
 return false
}

// Exactly --catalog --once --consolidate and one or more bundle mappings. Every
// other grant or mode is refused.
consolidate_serve_parse :: proc(tail: []string) -> (Consolidate_Serve_Options, bool) {
 opts: Consolidate_Serve_Options
 if len(tail) < 1 || tail[0] != "--catalog" || len(tail) > 3+2*CONSOLIDATE_MAX_BUNDLES { return {}, false }
 once, consolidate := false, false
 for i := 1; i < len(tail); i += 1 {
  switch tail[i] {
  case "--once":
   if once { return {}, false }
   once = true
  case "--consolidate":
   if consolidate { return {}, false }
   consolidate = true
  case "--replacement-bundle":
   if i+1 >= len(tail) || opts.count == len(opts.bundles) { return {}, false }
   i += 1
   cut := strings.index_byte(tail[i], '=')
   if cut <= 0 || cut+1 == len(tail[i]) { return {}, false }
   handle, file := tail[i][:cut], tail[i][cut+1:]
   if !catalog.valid_id(handle) || file == "-" { return {}, false }
   for previous in opts.bundles[:opts.count] { if previous.handle == handle { return {}, false } }
   opts.bundles[opts.count] = {handle, file}
   opts.count += 1
  case:
   return {}, false
  }
 }
 if !once || !consolidate || opts.count == 0 { return {}, false }
 return opts, true
}
