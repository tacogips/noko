package worker

import "core:mem"
import "core:strings"
import "core:unicode/utf8"
import policy ".."
import "../../../vendor/miko/wire"

// validate_result stages only validated output. The returned text remains borrowed
// from the Miko outcome; ownership transfer belongs to the eventual worker.
@(private)
Result_Check :: struct {
 valid, approved, approved_present, out_of_memory: bool,
}

@(private)
validate_result :: proc(mode: policy.Output_Mode, text: string, limit: u64, a: mem.Allocator) -> Result_Check {
 if u64(len(text)) > limit || len(text) == 0 || !utf8.valid_string(text) || strings.contains(text, "\x00") || len(strings.trim_space(text)) == 0 { return {} }
 if mode == .Text { return {valid = true} }
 if mode != .Approved { return {} }
 arena: wire.Wipe_Arena
 wire.wipe_arena_init(&arena, a)
 defer wire.wipe_arena_destroy(&arena)
 value, failure := wire.json_parse(text, wire.wipe_arena_allocator(&arena))
 if failure == .Memory { return {out_of_memory = true} }
 if failure != .None || value.kind != .Object || len(value.keys) != 1 || value.keys[0] != "approved" || value.items[0].kind != .Bool { return {} }
 return {valid = true, approved = value.items[0].boolean, approved_present = true}
}

// Terminal evidence is explicit; neither output text nor process success is
// sufficient to infer a completed turn.
@(private)
stop_class :: proc(reason: string) -> policy.Stop_Class {
 switch reason {
 case "end_turn": return .End_Turn
 case "max_tokens": return .Max_Tokens
 case "refusal": return .Refusal
 case "tool_use": return .Tool_Use
 case: return .Unknown
 }
}
