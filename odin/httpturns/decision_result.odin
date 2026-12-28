package httpturns

import "core:mem"
import "core:strconv"
import "core:strings"
import policy "../agentpolicy"
import wire "../../vendor/miko/wire"

Decision_Result :: struct {
 line: []u8,
 allocator: mem.Allocator,
}

decision_result_destroy :: proc(result: ^Decision_Result) {
 if len(result.line) > 0 {
  _ = mem.zero_explicit(raw_data(result.line), len(result.line))
  delete(result.line, result.allocator)
 }
 result^ = {}
}

@(private)
Decision_Writer :: struct {
 buf: []u8,
 used: int,
 failed: bool,
 public: bool,
}

@(private)
put_decision :: proc(out: ^Decision_Writer, text: string) {
 if out.failed { return }
 if len(text) > len(out.buf) - out.used { out.failed = true; return }
 out.used += copy(out.buf[out.used:], text)
}

@(private)
quote_decision :: proc(out: ^Decision_Writer, text: string) {
 if out.public && strings.contains(text, LOOPBACK_TOKEN) { out.failed = true; return }
 put_decision(out, "\"")
 start := 0
 for i in 0 ..< len(text) {
  if out.failed { return }
  ch := text[i]
  if ch >= 0x20 && ch != '"' && ch != '\\' { continue }
  put_decision(out, text[start:i])
  if ch == '"' || ch == '\\' {
   put_decision(out, "\\")
   put_decision(out, text[i:i+1])
  } else {
   hex: string = "0123456789abcdef"
   escaped := [6]u8{'\\', 'u', '0', '0', hex[ch >> 4], hex[ch & 15]}
   put_decision(out, string(escaped[:]))
  }
  start = i + 1
 }
 put_decision(out, text[start:])
 put_decision(out, "\"")
}

@(private)
decision_key_out :: proc(out: ^Decision_Writer, key: string) {
 quote_decision(out, key)
 put_decision(out, ":")
}

@(private)
decision_uint :: proc(out: ^Decision_Writer, n: u64) {
 digits: [20]u8
 value := n
 i := len(digits)
 for {
  i -= 1
  digits[i] = '0' + u8(value % 10)
  value /= 10
  if value == 0 { break }
 }
 put_decision(out, string(digits[i:]))
}

@(private)
decision_float :: proc(out: ^Decision_Writer, n: f64) {
 buf: [64]u8
 data, ok := strconv.generic_ftoa(buf[:], n, 'g', -1, 64, {})
 if !ok || n - n != 0 { out.failed = true; return }
 put_decision(out, string(data))
}

// All object keys are unique (wire.json_parse). Iterate in bytewise order
// without taking ownership or allocating an index array.
@(private)
next_decision_key :: proc(keys: []string, after: int) -> int {
 best := -1
 for key, i in keys {
  if after >= 0 && key <= keys[after] { continue }
  if best < 0 || key < keys[best] { best = i }
 }
 return best
}

@(private)
encode_decision_json :: proc(out: ^Decision_Writer, v: wire.Json) {
 switch v.kind {
 case .Null: put_decision(out, "null")
 case .Bool: put_decision(out, "true" if v.boolean else "false")
 case .Number: put_decision(out, v.text)
 case .String: quote_decision(out, v.text)
 case .Array:
  put_decision(out, "[")
  for item, i in v.items {
   if i != 0 { put_decision(out, ",") }
   encode_decision_json(out, item)
  }
  put_decision(out, "]")
 case .Object:
  put_decision(out, "{")
  previous := -1
  for _ in v.keys {
   i := next_decision_key(v.keys, previous)
   if previous >= 0 { put_decision(out, ",") }
   decision_key_out(out, v.keys[i])
   encode_decision_json(out, v.items[i])
   previous = i
  }
  put_decision(out, "}")
 }
}

@(private)
usage_out :: proc(out: ^Decision_Writer, u: policy.Decision_Usage) {
 put_decision(out, ",\"usage\":{\"input_tokens\":")
 decision_uint(out, u.input_tokens)
 put_decision(out, ",\"output_tokens\":")
 decision_uint(out, u.output_tokens)
 if u.has_cost {
  put_decision(out, ",\"cost\":")
  decision_float(out, u.cost)
 }
 if u.has_is_byok { put_decision(out, ",\"is_byok\":true" if u.is_byok else ",\"is_byok\":false") }
 put_decision(out, "}")
}

@(private)
decision_usage :: proc(root: wire.Json, required: bool) -> (policy.Decision_Usage, bool) {
 value, present := wire.json_get(root, "usage")
 if !present { return {}, !required }
 if value.kind != .Object { return {}, false }
 input, output := member(value, "input_tokens"), member(value, "output_tokens")
 if !input.is_uint || !output.is_uint || input.uint_val > max(u64) - output.uint_val { return {}, false }
 usage := policy.Decision_Usage{present = true, input_tokens = input.uint_val, output_tokens = output.uint_val}
 if cost, found := wire.json_get(value, "cost"); found && cost.kind != .Null {
  v, ok := wire.json_float(cost)
  if !ok || v < 0 { return {}, false }
  usage.cost, usage.has_cost = v, true
 }
 if byok, found := wire.json_get(value, "is_byok"); found && byok.kind != .Null {
  if byok.kind != .Bool { return {}, false }
  usage.is_byok, usage.has_is_byok = byok.boolean, true
 }
 return usage, true
}
