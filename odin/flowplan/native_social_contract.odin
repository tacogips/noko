package flowplan

import "core:unicode/utf8"

// The compiler consumes only the family specs, never their effect executors.
import x "../connectors/x/spec"
import youtube "../connectors/youtube/spec"
import thread "../connectors/thread/spec"
import instagram "../connectors/instagram/spec"
import tiktokbusiness "../connectors/tiktokbusiness/spec"
import googlemarketing "../connectors/googlemarketing/spec"
import googleanalytics "../connectors/googleanalytics/spec"
import metamarketing "../connectors/metamarketing/spec"

SOCIAL_NATIVE_VERSION :: 1

// An executable, saved-capable row from a family spec. Zero ID refuses.
Approval_Mode :: enum u8 {Invalid, None, Required, By_Operands}

Social_Row :: struct {
	id: u16,
	name: string, // exact canonical local spelling, excluding the family
	approval: Approval_Mode,
}

// The compiler supplies checked literals. A decoder may return strings
// borrowing plan storage, but cannot retain this cursor or allocate operands.
Social_Literal :: struct {
	tape: []Token,
	pool, source: []u8,
	index: u32,
}

Social_Literal_Kind :: enum u8 {Invalid, Object, Array, Text, Number, Boolean, Null}

Social_File_Ref :: struct {
	path: string,
	length: u64,
	sha256: [32]u8,
}

X_View :: struct {
	version: u8,
	operation: x.ID,
	account: string,
	operands: x.Operands,
	choices: x.Choices,
	output: string,
	protected_input: x.File_Ref,
	memory: []x.File_Ref,
}

YouTube_View :: struct {
	version: u8,
	operation: youtube.ID,
	account: string,
	operands: youtube.Operands,
}

Thread_View :: struct {
	version: u8,
	operation: thread.ID,
	account: string,
	operands: thread.Operands,
}

Instagram_View :: struct {
	version: u8,
	operation: instagram.ID,
	account: string,
	operands: instagram.Operands,
}

TikTok_Business_View :: struct {
	version: u8,
	operation: tiktokbusiness.ID,
	account: string,
	operands: tiktokbusiness.Operands,
}

Google_Marketing_View :: struct {
	version: u8,
	operation: googlemarketing.ID,
	account: string,
	operands: googlemarketing.Operands,
}

Google_Analytics_View :: struct {
	version: u8,
	operation: googleanalytics.ID,
	account: string,
	operands: googleanalytics.Operands,
}

Meta_Marketing_View :: struct {
	version: u8,
	operation: metamarketing.ID,
	account: string,
	operands: metamarketing.Operands,
}


// The cursor fields are opaque by contract. Family decoders use these
// accessors and return only the plan-backed strings they produce.
social_literal_kind :: proc(v: Social_Literal) -> Social_Literal_Kind {
	if v.tape == nil || int(v.index) >= len(v.tape) {return .Invalid}
	switch v.tape[v.index].kind {
	case .Object: return .Object
	case .Array: return .Array
	case .Text: return .Text
	case .Number: return .Number
	case .True, .False: return .Boolean
	case .Null: return .Null
	case .Key: return .Invalid
	}
	return .Invalid
}

social_literal_text :: proc(v: Social_Literal) -> (string, bool) {
	if social_literal_kind(v) != .Text {return "", false}
	return material(v.pool, token_span(v.tape[v.index])), true
}

social_literal_raw :: proc(v: Social_Literal) -> string {
	if social_literal_kind(v) == .Invalid {return ""}
	t := v.tape[v.index]
	return string(v.source[t.start:t.end])
}

// Return the next immediate child in literal order. Start with a zero
// cursor. Object children have a key, while array children have an empty key.
social_literal_next :: proc(parent, previous: Social_Literal) -> (key: string, value: Social_Literal, found: bool) {
	kind := social_literal_kind(parent)
	if kind != .Object && kind != .Array {return "", {}, false}
	i := parent.index + 1
	if previous.tape != nil {
		if raw_data(previous.tape) != raw_data(parent.tape) || previous.index < i ||
		   previous.index >= parent.tape[parent.index].next {return "", {}, false}
		i = parent.tape[previous.index].next
	}
	if i >= parent.tape[parent.index].next {return "", {}, false}
	if kind == .Object {
		if parent.tape[i].kind != .Key {return "", {}, false}
		key = material(parent.pool, token_span(parent.tape[i]))
		i += 1
	}
	value = parent
	value.index = i
	return key, value, true
}

social_literal_member :: proc(parent: Social_Literal, name: string) -> (Social_Literal, bool) {
	if social_literal_kind(parent) != .Object {return {}, false}
	value: Social_Literal
	for {
		key, next, found := social_literal_next(parent, value)
		if !found {return {}, false}
		if key == name {return next, true}
		value = next
	}
}

social_literal_bool :: proc(v: Social_Literal) -> (bool, bool) {
	if social_literal_kind(v) != .Boolean {return false, false}
	return v.tape[v.index].kind == .True, true
}

social_literal_uint :: proc(v: Social_Literal, limit: u64) -> (u64, bool) {
	if social_literal_kind(v) != .Number {return 0, false}
	n: u64
	for c in transmute([]u8)social_literal_raw(v) {
		if c < '0' || c > '9' {return 0, false}
		digit := u64(c-'0')
		if digit > limit || n > (limit-digit)/10 {return 0, false}
		n = 10*n + digit
	}
	return n, true
}

social_file_path :: proc(path: string) -> bool {
	if len(path) < 2 || len(path) > 4096 || path[0] != '/' || !utf8.valid_string(path) {return false}
	start := 1
	for i in 1..=len(path) {
		if i != len(path) && path[i] != '/' {
			if path[i] < 0x20 || path[i] == 0x7f {return false}
			continue
		}
		part := path[start:i]
		if part == "" || part == "." || part == ".." || len(part) > 255 {return false}
		start = i+1
	}
	return true
}

// Exact file reference grammar shared with family decoders.
social_literal_file :: proc(value: Social_Literal, limit: u64) -> (Social_File_Ref, bool) {
	return social_literal_file_checked(value, limit, social_file_path)
}

@(private)
social_literal_file_checked :: proc(value: Social_Literal, limit: u64, path_valid: proc(string) -> bool) -> (Social_File_Ref, bool) {
	if social_literal_kind(value) != .Object {return {}, false}
	out: Social_File_Ref
	seen: bit_set[enum {Path, Length, Digest}]
	member: Social_Literal
	for {
		key, v, found := social_literal_next(value, member)
		if !found {break}
		member = v
		ok: bool
		switch key {
		case "path":
			out.path, ok = social_literal_text(v)
			if !ok || !path_valid(out.path) {return {}, false}
			seen += {.Path}
		case "length":
			out.length, ok = social_literal_uint(v, limit)
			if !ok {return {}, false}
			seen += {.Length}
		case "sha256":
			text, decoded := social_literal_text(v)
			if !decoded || len(text) != 2*len(out.sha256) {return {}, false}
			for i in 0..<len(out.sha256) {
				hi, high_ok := social_hex(text[2*i])
				lo, low_ok := social_hex(text[2*i+1])
				if !high_ok || !low_ok {return {}, false}
				out.sha256[i] = hi<<4 | lo
			}
			seen += {.Digest}
		case: return {}, false
		}
	}
	if seen != {.Path, .Length, .Digest} {return {}, false}
	return out, true
}

@(private)
social_hex :: proc(c: u8) -> (u8, bool) {
	if c >= '0' && c <= '9' {return c-'0', true}
	if c >= 'a' && c <= 'f' {return c-'a'+10, true}
	return 0, false
}

// Count immediate children of a checked object or array.
social_literal_len :: proc(parent: Social_Literal) -> int {
	count := 0
	value: Social_Literal
	for {
		_, next, found := social_literal_next(parent, value)
		if !found {return count}
		count += 1
		value = next
	}
}
