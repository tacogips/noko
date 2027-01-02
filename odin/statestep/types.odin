// Package statestep holds the pure parts of the records step: the records operation
// ids, their effect class, the closed config shape, the fixed failure words,
// the state allowances and the collection checkpoint
// (docs/migration/noko-state-steps.md). It reads no file, clock or store.
package statestep

import policy "../cachepolicy"
import "core:strings"
import "core:unicode/utf8"

Op :: enum u8 {
	Kv_Set, Kv_Get, Kv_Delete, Kv_List, Page_State, Checkpoint,
	Cache_Configure, Cache_Exchange, Cache_Put, Cache_Get, Cache_Delete, Cache_Prune, Cache_Protect, Cache_Reconcile, Cache_Maintain,
	Memory_Save, Memory_Update, Memory_Load, Memory_Search,
	Routine_Create, Routine_Get, Routine_List, Routine_Update_Status, Routine_Complete, Routine_Delete,
	Durable_Queue, Snapshot_Store, Snapshot_Scan, Snapshot_Rotate, Write_Intent_Store,
}
Input_As :: enum u8 {Json, Text}
Family   :: enum u8 {Kv, Page, Cache, Memory, Routine, Queue, Snapshot, Intent}
Effect   :: enum u8 {Read, Receipt, Write}
// None is success. Every other value is shown to the user as a fixed word.
Reason :: enum u8 {
	None, Config, Input, Template, Denied, Key, Value, Limit, Conflict, Missing, Busy, Unapproved,
	Transition, Unsupported, Unsafe, Corrupt, Storage, Out_Of_Memory,
}

MAX_CONFIG_BYTES :: 262_144
MAX_ALLOW        :: 8
MAX_ALLOW_NAME   :: 512

Allow_Kind :: enum u8 {Kv, Cache, Memory, Maintain, Queue, Snapshot, Intent}
Allowance  :: struct {kind: Allow_Kind, name: string}

op_id :: proc "contextless" (op: Op) -> string {
	switch op {
	case .Kv_Set:                return "noko/kv-set"
	case .Kv_Get:                return "noko/kv-get"
	case .Kv_Delete:             return "noko/kv-delete"
	case .Kv_List:               return "noko/kv-list"
	case .Page_State:            return "noko/page-state"
	case .Checkpoint:            return "noko/collection-checkpoint"
	case .Cache_Configure:       return "noko/cache-configure"
	case .Cache_Exchange:        return "noko/cache-exchange"
	case .Cache_Put:             return "noko/cache-put"
	case .Cache_Get:             return "noko/cache-get"
	case .Cache_Delete:          return "noko/cache-delete"
	case .Cache_Prune:           return "noko/cache-prune"
	case .Cache_Protect:         return "noko/cache-protect"
	case .Cache_Reconcile:       return "noko/cache-reconcile"
	case .Cache_Maintain:        return "noko/cache-maintain"
	case .Memory_Save:           return "noko/memory-save"
	case .Memory_Update:         return "noko/memory-update"
	case .Memory_Load:           return "noko/memory-load"
	case .Memory_Search:         return "noko/memory-search"
	case .Routine_Create:        return "noko/routine-create"
	case .Routine_Get:           return "noko/routine-get"
	case .Routine_List:          return "noko/routine-list"
	case .Routine_Update_Status: return "noko/routine-update-status"
	case .Routine_Complete:      return "noko/routine-complete"
	case .Routine_Delete:        return "noko/routine-delete"
	case .Durable_Queue: return "noko/durable-queue"
	case .Snapshot_Store: return "noko/snapshot-store"
	case .Snapshot_Scan: return "noko/snapshot-scan"
	case .Snapshot_Rotate: return "noko/snapshot-rotate"
	case .Write_Intent_Store: return "noko/write-intent-store"
	}
	return ""
}

op_of :: proc "contextless" (id: string) -> (Op, bool) {
	for op in Op {
		if op_id(op) == id {return op, true}
	}
	return .Kv_Set, false
}

family_of :: proc "contextless" (op: Op) -> Family {
	switch op {
	case .Kv_Set, .Kv_Get, .Kv_Delete, .Kv_List: return .Kv
	case .Page_State, .Checkpoint: return .Page
	case .Cache_Configure, .Cache_Exchange, .Cache_Put, .Cache_Get, .Cache_Delete, .Cache_Prune,
	     .Cache_Protect, .Cache_Reconcile, .Cache_Maintain:
		return .Cache
	case .Memory_Save, .Memory_Update, .Memory_Load, .Memory_Search: return .Memory
	case .Routine_Create, .Routine_Get, .Routine_List, .Routine_Update_Status, .Routine_Complete, .Routine_Delete:
		return .Routine
	case .Durable_Queue: return .Queue
	case .Snapshot_Store, .Snapshot_Scan, .Snapshot_Rotate: return .Snapshot
	case .Write_Intent_Store: return .Intent
	}
	return .Kv
}

// load reports a validated literal load action.
effect_of :: proc "contextless" (op: Op, load: bool) -> Effect {
	switch op {
	case .Kv_Get, .Kv_List, .Cache_Get, .Memory_Load, .Memory_Search, .Routine_Get, .Routine_List:
		return .Read
	case .Page_State, .Checkpoint:
		return .Read if load else .Write
	case .Snapshot_Scan: return .Read
	case .Snapshot_Store, .Write_Intent_Store: return .Read if load else .Receipt
	case .Routine_Create, .Routine_Update_Status, .Routine_Complete, .Routine_Delete, .Durable_Queue, .Snapshot_Rotate:
		return .Receipt
	case .Kv_Set, .Kv_Delete, .Cache_Configure, .Cache_Exchange, .Cache_Put, .Cache_Delete, .Cache_Prune,
	     .Cache_Protect, .Cache_Reconcile, .Cache_Maintain, .Memory_Save, .Memory_Update:
		return .Write
	}
	return .Write
}

reason_name :: proc "contextless" (r: Reason) -> string {
	switch r {
	case .None:          return "none"
	case .Config:        return "config"
	case .Input:         return "input"
	case .Template:      return "template"
	case .Denied:        return "denied"
	case .Key:           return "key"
	case .Value:         return "value"
	case .Limit:         return "limit"
	case .Conflict:      return "conflict"
	case .Missing:       return "missing"
	case .Busy:          return "busy"
	case .Unapproved:    return "unapproved"
	case .Transition:    return "transition"
	case .Unsupported:   return "unsupported"
	case .Unsafe:        return "unsafe"
	case .Corrupt:       return "corrupt"
	case .Storage:       return "storage"
	case .Out_Of_Memory: return "out_of_memory"
	}
	return "config"
}

@(private)
join_into :: proc(dst: []u8, parts: []string) -> int {
	n := 0
	for part in parts {
		if len(part) > len(dst)-n {return 0}
		n += copy(dst[n:], part)
	}
	return n
}

// The failure evidence: fixed words only, never user data. dst must hold 192
// bytes. Returns 0 when it is too short.
render_failure :: proc(dst: []u8, op: Op, r: Reason) -> int {
	parts := [?]string{`{"status":"failed","op":"`, op_id(op), `","reason":"`, reason_name(r), `"}`}
	return join_into(dst, parts[:])
}

// The result of a committed write whose own result does not fit the step.
render_omitted :: proc(dst: []u8, op: Op) -> int {
	parts := [?]string{`{"status":"ok","op":"`, op_id(op), `","resultOmitted":true}`}
	return join_into(dst, parts[:])
}

// The one rule of an allowance name, for the argv form and for typed callers.
allow_name_valid :: proc(kind: Allow_Kind, name: string) -> bool {
	if len(name) < 1 || len(name) > MAX_ALLOW_NAME || !utf8.valid_string(name) {return false}
	for i in 0 ..< len(name) {
		if name[i] < 0x20 || name[i] == 0x7f {return false}
	}
	switch kind {
	case .Kv: return true
	case .Cache: return policy.valid_name(name, MAX_ALLOW_NAME)
	case .Maintain: return policy.valid_id(name, true)
	case .Intent:
		at := strings.index_byte(name, ':')
		return at >= 0 && memory_name(name[:at]) && memory_name(name[at+1:])
	case .Memory, .Queue, .Snapshot: return memory_name(name)
	}
	return false
}

@(private)
memory_name :: proc(name: string) -> bool {
	if len(name) == 0 || len(name) > 128 {return false}
	for c in transmute([]u8)name {
		switch c {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '_', '-':
		case: return false
		}
	}
	return true
}

// `KIND:NAME`. The name borrows text.
parse_allow :: proc(text: string) -> (Allowance, bool) {
	at := strings.index_byte(text, ':')
	if at < 0 {return {}, false}
	kind: Allow_Kind
	switch text[:at] {
	case "kv": kind = .Kv
	case "cache": kind = .Cache
	case "memory": kind = .Memory
	case "maintain": kind = .Maintain
	case "queue": kind = .Queue
	case "snapshot": kind = .Snapshot
	case "intent": kind = .Intent
	case: return {}, false
	}
	name := text[at+1:]
	if !allow_name_valid(kind, name) {return {}, false}
	return {kind, name}, true
}

allowed :: proc(list: []Allowance, kind: Allow_Kind, name: string) -> bool {
	for entry in list {
		if entry.kind == kind && entry.name == name {return true}
	}
	return false
}
