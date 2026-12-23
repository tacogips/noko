package agentusage

import agent "../../vendor/miko/agent"

// Per-turn provider accounting ledger (design.md, R4). One package, no IO,
// no allocation, no retained strings. Zero is invalid for every public
// input enum. Fixed storage: host supplies zeroed Ledger by pointer.

MAX_SLOTS :: 256
MAX_STEPS :: 128
MAX_ITEMS :: 8
MAX_OBS :: 16777216
MAX_TERMINAL_SEQ :: MAX_OBS + 1
NANO_SCALE :: 1000000000

Provider :: enum u8 {
	Invalid,
	Claude_Code,
	Codex,
	// Appended: no earlier ordinal is renumbered.
	Antigravity,
	Pi_Rpc,
	Cursor_Acp,
	Kiro_Acp,
	Open_Code_Acp,
	Muse_Acp,
	Cursor,
	Cursor_Api,
	Open_Ai,
	Anthropic,
	Gemini,
	Open_Router,
}

Transport :: enum u8 {
	Invalid,
	Claude_Stream,
	Codex_App_Server,
	Acp,
	Pi_Rpc,
	Cursor_Cli,
	Http,
}

Disposition :: enum u8 {
	Invalid,
	Success,
	Failed,
	Cancelled,
	Timed_Out,
	Unknown,
}

Event_Kind :: enum u8 {
	Invalid,
	Patch,
	Replace,
	Reset,
}

Final_Mode :: enum u8 {
	Invalid,
	None,
	Patch,
	Replace,
	Discard,
}

Filter :: enum u8 {
	Invalid,
	All,
	Claude_Code,
	Codex,
	// Appended: no earlier ordinal is renumbered.
	Antigravity,
	Pi_Rpc,
	Cursor_Acp,
	Kiro_Acp,
	Open_Code_Acp,
	Muse_Acp,
	Cursor,
	Cursor_Api,
	Open_Ai,
	Anthropic,
	Gemini,
	Open_Router,
}

Status :: enum u8 {
	Invalid,
	Applied,
	Invalid_Argument,
	Wrong_Run,
	Invalid_Key,
	Empty,
	Wrong_Owner,
	Pending,
	Closed,
	Stale,
	Duplicate,
	Conflict,
	Gap,
	Limit,
	Invalid_Event,
	Bad_Epoch,
	Invalid_Usage,
	Range,
	Overflow,
	Unpublished,
	Short_Buffer,
}

Completeness :: enum u8 {
	Invalid,
	Absent,
	Partial,
	Complete,
}

Add_Field :: enum u8 {
	Input,
	Output,
	Cached_Input,
	Total,
	Reasoning_Output,
	Cost,
}

ADD_COUNT :: 6

Key :: struct {
	run:        u64,
	generation: u64,
	route_id:   u64,
	serial:     u32,
	step:       u32,
	wave:       u32,
	item:       u32,
	provider:   Provider,
	transport:  Transport,
}

// Normalized usage sample: absent storage is canonicalized to zero, an
// explicit zero is present. cost_nano is reported USD converted once to
// u64 nanodollars; no floating point is retained.
Sample :: struct {
	present:                   bit_set[agent.Usage_Field],
	input_tokens:              u64,
	output_tokens:             u64,
	cached_input_tokens:       u64,
	total_tokens:              u64,
	reasoning_output_tokens:    u64,
	context_used:              u64,
	context_window:            u64,
	cost_nano:                 u64,
}

Event :: struct {
	sequence: u32,
	epoch:    u32,
	kind:     Event_Kind,
	usage:    agent.Usage,
}

Receipt :: struct {
	sequence:    u32,
	epoch:       u32,
	disposition: Disposition,
	mode:        Final_Mode,
	usage:       agent.Usage,
}

// Canonical last event retained per slot for exact replay comparison.
Last_Event :: struct {
	present:     bool,
	is_finish:   bool,
	sequence:    u32,
	epoch:       u32,
	kind:        Event_Kind,
	disposition: Disposition,
	mode:        Final_Mode,
	sample:      Sample,
}

Phase :: enum u8 {
	Empty,
	Open,
	Sealed,
}

Slot :: struct {
	banked_sum:   [ADD_COUNT]u128,
	key:          Key,
	cur:          Sample,
	last:         Last_Event,
	banked_known: [ADD_COUNT]u32,
	epoch:        u32,
	sequence:     u32,
	phase:        Phase,
	disposition:  Disposition,
}

Ledger :: struct {
	slots:       [MAX_SLOTS]Slot,
	run:         u64,
	initialized: bool,
}

// Sealed row copy returned by read. sums/known cover banked intervals plus
// the current (last) interval; epoch is the interval denominator. Gauges
// carry only the last interval.
Row :: struct {
	sums:             [ADD_COUNT]u128,
	key:              Key,
	known:            [ADD_COUNT]u32,
	epoch:            u32,
	disposition:      Disposition,
	gauge_present:    bit_set[agent.Usage_Field],
	context_used:     u64,
	context_window:   u64,
}

// Read-only snapshot of any slot (pending included) for ITF replay.
// Never rendered; render only accepts sealed successful rows via read path.
Snapshot :: struct {
	key:          Key,
	cur:          Sample,
	last:         Last_Event,
	banked_sum:   [ADD_COUNT]u128,
	banked_known: [ADD_COUNT]u32,
	epoch:        u32,
	sequence:     u32,
	phase:        Phase,
	disposition:  Disposition,
}

Field_Summary :: struct {
	sum:             u128,
	known_intervals: u64,
	total_intervals: u64,
	full_rows:       u32,
}

Summary :: struct {
	fields:      [ADD_COUNT]Field_Summary,
	pending:     u32,
	sealed:      u32,
	disp_counts: [6]u32,
}

route_pair_valid :: proc(p: Provider, t: Transport) -> bool {
	d, ok := describe(p)
	return ok && d.transport == t
}

key_dims_valid :: proc(k: Key) -> bool {
	if k.step >= MAX_STEPS || k.generation == 0 || k.route_id == 0 {
		return false
	}
	if !route_pair_valid(k.provider, k.transport) {
		return false
	}
	if k.wave == 0 {
		return k.item == 0
	}
	return k.wave < k.serial && k.item < MAX_ITEMS
}

filter_valid :: proc(f: Filter) -> bool {
	return f != .Invalid && u8(f) <= u8(max(Filter))
}

// All matches every described provider. A provider filter matches only the
// provider of the same name. Invalid and out of range values match nothing.
filter_matches :: proc(f: Filter, p: Provider) -> bool {
	if _, ok := describe(p); !ok {
		return false
	}
	switch f {
	case .Invalid:       return false
	case .All:           return true
	case .Claude_Code:   return p == .Claude_Code
	case .Codex:         return p == .Codex
	case .Antigravity:   return p == .Antigravity
	case .Pi_Rpc:        return p == .Pi_Rpc
	case .Cursor_Acp:    return p == .Cursor_Acp
	case .Kiro_Acp:      return p == .Kiro_Acp
	case .Open_Code_Acp: return p == .Open_Code_Acp
	case .Muse_Acp:      return p == .Muse_Acp
	case .Cursor:        return p == .Cursor
	case .Cursor_Api:    return p == .Cursor_Api
	case .Open_Ai:       return p == .Open_Ai
	case .Anthropic:     return p == .Anthropic
	case .Gemini:        return p == .Gemini
	case .Open_Router:   return p == .Open_Router
	}
	return false
}
