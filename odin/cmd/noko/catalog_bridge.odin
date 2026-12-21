package main

import "core:mem"
import catalog "../../catalog"

// Source bytes are owned by the caller until catalog_bridge_release.
Catalog_Source :: struct { bytes: []u8, allocator: mem.Allocator }

catalog_decimal :: proc(s: string) -> (i64, bool) {
 if len(s) == 0 || (len(s) > 1 && s[0] == '0') { return 0, false }
 n: i64
 for c in s {
  if c < '0' || c > '9' || n > (max(i64) - i64(c-'0'))/10 { return 0, false }
  n = n*10+i64(c-'0')
 }
 return n, true
}

catalog_base64_digit :: proc(c: u8) -> (u8, bool) {
 if c >= 'A' && c <= 'Z' { return c-'A', true }
 if c >= 'a' && c <= 'z' { return c-'a'+26, true }
 if c >= '0' && c <= '9' { return c-'0'+52, true }
 if c == '+' { return 62, true }; if c == '/' { return 63, true }
 return 0, false
}

catalog_decode_base64 :: proc(s: string, allocator: mem.Allocator) -> (Catalog_Source, bool) {
 if len(s)%4 != 0 || len(s)/4 > (catalog.default_limits().max_item_bytes+2)/3 { return {}, false }
 padding := 0
 if len(s) > 0 && s[len(s)-1] == '=' { padding += 1 }
 if len(s) > 1 && s[len(s)-2] == '=' { padding += 1 }
 size := len(s)/4*3-padding
 if size > catalog.default_limits().max_item_bytes { return {}, false }
 out, err := make([]u8, size, allocator); if err != nil { return {}, false }
 for i := 0; i < len(s); i += 4 {
  a, ok1 := catalog_base64_digit(s[i]); b, ok2 := catalog_base64_digit(s[i+1])
  c, ok3 := catalog_base64_digit(s[i+2]); d, ok4 := catalog_base64_digit(s[i+3])
  last := i+4 == len(s)
  if last && padding >= 1 { ok4 = s[i+3] == '='; d = 0 }
  if last && padding == 2 { ok3 = s[i+2] == '='; c = 0 }
  if !ok1 || !ok2 || !ok3 || !ok4 || (last && padding == 2 && b%16 != 0) || (last && padding == 1 && c%4 != 0) { delete(out, allocator); return {}, false }
  j := i/4*3
  if j < size { out[j] = a<<2 | b>>4 }
  if j+1 < size { out[j+1] = b<<4 | c>>2 }
  if j+2 < size { out[j+2] = c<<6 | d }
 }
 return {out, allocator}, true
}

catalog_bridge_release :: proc(source: ^Catalog_Source) {
 delete(source.bytes, source.allocator)
 source^ = {}
}

catalog_decode_request_id :: proc(s: string) -> (catalog.Request_ID, bool) {
 return catalog.cli_key(s)
}
