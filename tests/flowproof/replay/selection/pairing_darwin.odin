package selection

import "core:encoding/hex"
import "core:encoding/json"
import "core:fmt"
import "core:io"
import "core:mem"
import "core:reflect"
import "core:strings"
import "core:unicode/utf8"

@(private)
MAX_PAIR_LINE :: 8 * 1024
@(private)
MAX_PAIR_BLOCK :: (MAX_STATES + 1) * MAX_PAIR_LINE

Pair_Receipt :: struct {
	path: string, // borrows the supplied absolute ITF path
	trace_digest: [64]byte,
	count: int,
}

@(private)
Paired_Trace :: struct {
	run_id: string,
	remaining: string,
	count: int,
	receipt: Pair_Receipt,
}

is_pair_digest :: proc(text: string) -> bool {
	if len(text) != 64 {return false}
	for ch in transmute([]byte)text {
		if !(ch >= '0' && ch <= '9' || ch >= 'a' && ch <= 'f') {return false}
	}
	return true
}

// The caller owns input and path. The returned path borrows just the supplied
// path. The receipt is published only after comparison, exhaustion and close.
check_paired_trace :: proc(path, run_id, block_digest: string, input: io.Reader, a: mem.Allocator) -> (Pair_Receipt, bool) {
	c := Trace_Context{path, -1, a}
	if !is_pair_digest(run_id) || !is_pair_digest(block_digest) {
		return {}, failure(c, "pair.identity", "expected lowercase SHA-256 identities")
	}
	relative, count := pair_profile(path)
	if count == 0 {
		return {}, failure(c, "pair.path", "expected an absolute selection inventory path")
	}
	data, alloc_err := make([]byte, MAX_PAIR_BLOCK + 1, a)
	if alloc_err != nil {return {}, failure(c, "pair", "allocation failed: %v", alloc_err)}
	defer delete(data, a)
	n, err := io.read_full(input, data)
	if err != .Unexpected_EOF || n <= 0 || n > MAX_PAIR_BLOCK {
		return {}, failure(c, "pair", "expected a complete 1..%d byte stdin block, read %d: %v", MAX_PAIR_BLOCK, n, err)
	}
	hash := source_hash(data[:n])
	if !matches_pair_digest(block_digest, hash) {
		return {}, failure(c, "pair.blockDigest", "stdin block digest mismatch")
	}
	pair := Paired_Trace{run_id = run_id, remaining = string(data[:n]), count = count, receipt = {path = relative}}
	if !check_trace_file(c, &pair) {return {}, false}
	return pair.receipt, true
}

// Derive the manifest-relative name from the file operand, never from the
// block. The coordinator owns the snapshot root and checks the full inventory.
@(private)
pair_profile :: proc(path: string) -> (string, int) {
	if !strings.has_prefix(path, "/") || strings.index_byte(path, 0) >= 0 {return "", 0}
	last := strings.last_index_byte(path, '/')
	parent := strings.last_index_byte(path[:last], '/')
	if parent < 0 {return "", 0}
	relative := path[parent+1:]
	switch relative {
	case "named/scope_run.itf.json", "named/ticket_run.itf.json", "named/storage_run.itf.json": return relative, 4
	case "named/secondary_run.itf.json": return relative, 6
	}
	prefix :: "random/"
	suffix :: ".itf.json"
	if !strings.has_prefix(relative, prefix) || !strings.has_suffix(relative, suffix) {return "", 0}
	stem := relative[len(prefix):len(relative)-len(suffix)]
	if len(stem) < 1 || len(stem) > 2 || len(stem) == 2 && stem[0] == '0' {return "", 0}
	for ch in transmute([]byte)stem {
		if ch < '0' || ch > '9' {return "", 0}
	}
	return relative, MAX_STATES
}

@(private)
matches_pair_digest :: proc(text: string, hash: [32]byte) -> bool {
	if !is_pair_digest(text) {return false}
	decoded: [32]byte
	_, ok := hex.decode_into_buffer(transmute([]byte)text, decoded[:])
	return ok && decoded == hash
}

@(private)
pair_header :: proc(c: Trace_Context, pair: ^Paired_Trace, trace: []byte, a: mem.Allocator) -> bool {
	header, ok := pair_line(c, pair, a)
	if !ok {return false}
	if len(header) != 7 || !json_index_is(header["version"], 1) {
		return failure(c, "pair.header", "expected exactly the seven version 1 fields")
	}
	if !json_text_is(header["runId"], pair.run_id) {
		return failure(c, "pair.runId", "invocation identity mismatch")
	}
	if !json_text_is(header["source"], SOURCE) {
		return failure(c, "pair.source", "expected %q", SOURCE)
	}
	if !json_text_is(header["path"], pair.receipt.path) {
		return failure(c, "pair.path", "expected %q", pair.receipt.path)
	}
	if !json_index_is(header["bytes"], len(trace)) {
		return failure(c, "pair.bytes", "expected %d original trace bytes", len(trace))
	}
	digest, typed := header["traceDigest"].(json.String)
	if !typed || !matches_pair_digest(string(digest), source_hash(trace)) {
		return failure(c, "pair.traceDigest", "ITF digest mismatch")
	}
	if !json_index_is(header["count"], pair.count) {
		return failure(c, "pair.count", "expected %d states for %s", pair.count, pair.receipt.path)
	}
	copy(pair.receipt.trace_digest[:], digest)
	return true
}

@(private)
pair_row :: proc(c: Trace_Context, pair: ^Paired_Trace, input: Input, actual: ^State, a: mem.Allocator) -> bool {
	row, ok := pair_line(c, pair, a)
	if !ok {return false}
	if len(row) != 2 || !json_index_is(row["index"], c.step) {
		return failure(c, "pair.index", "expected row index %d and actual", c.step)
	}
	if !decode_actual(c, "actual", row["actual"], any{actual, typeid_of(State)}) {return false}
	if actual.inp != input {
		return failure(c, "inp", "ITF input %v differs from private input %v", input, actual.inp)
	}
	return true
}

@(private)
pair_line :: proc(c: Trace_Context, pair: ^Paired_Trace, a: mem.Allocator) -> (json.Object, bool) {
	end := strings.index_byte(pair.remaining[:min(len(pair.remaining), MAX_PAIR_LINE)], '\n')
	if end <= 0 {
		return nil, failure(c, "pair.line", "expected a nonempty LF-terminated line of at most %d bytes", MAX_PAIR_LINE)
	}
	line := pair.remaining[:end]
	pair.remaining = pair.remaining[end+1:]
	if !valid_pair_tokens(line) {
		return nil, failure(c, "pair.JSON", "invalid encoding, token or integer")
	}
	value, err := json.parse(line, .JSON, true, a)
	if err != nil {return nil, failure(c, "pair.JSON", "%v", err)}
	object, ok := value.(json.Object)
	if !ok {return nil, failure(c, "pair.JSON", "expected an object")}
	return object, true
}

// Check integer lexemes before conversion. Core json.parse may lose overflow
// information when it produces json.Integer. The observation schema has only
// nonnegative machine integers and at most four nested object levels.
@(private)
valid_pair_tokens :: proc(line: string) -> bool {
	if !utf8.valid_string(line) || strings.index_byte(line, 0) >= 0 || strings.has_prefix(line, "\xef\xbb\xbf") {
		return false
	}
	tokens := json.make_tokenizer(line, .JSON, true)
	depth := 0
	for {
		token, err := json.get_token(&tokens)
		if err == .EOF {return depth == 0}
		if err != nil {return false}
		#partial switch token.kind {
		case .Open_Brace:
			depth += 1
			if depth > 4 {return false}
		case .Close_Brace:
			depth -= 1
			if depth < 0 {return false}
		case .Open_Bracket, .Close_Bracket, .Float:
			return false
		case .Integer:
			if _, ok := nonnegative_integer(token.text); !ok {return false}
		case .String:
			if !valid_pair_string(token.text) {return false}
		}
	}
}

// The tokenizer already checks the escape grammar. Refuse escaped NUL and
// unpaired UTF-16 surrogates before the decoder can replace them with a rune.
@(private)
valid_pair_string :: proc(text: string) -> bool {
	for i := 1; i + 1 < len(text); i += 1 {
		if text[i] != '\\' {continue}
		i += 1
		if text[i] != 'u' {continue}
		unit: [2]byte
		if len(text) - i < 6 {return false}
		_, ok := hex.decode_into_buffer(transmute([]byte)text[i+1:i+5], unit[:])
		if !ok || unit == {} || unit[0] >= 0xdc && unit[0] <= 0xdf {return false}
		i += 4
		if unit[0] < 0xd8 || unit[0] > 0xdb {continue}
		if len(text) - i < 8 || text[i+1:i+3] != "\\u" {return false}
		_, ok = hex.decode_into_buffer(transmute([]byte)text[i+3:i+7], unit[:])
		if !ok || unit[0] < 0xdc || unit[0] > 0xdf {return false}
		i += 6
	}
	return true
}

// Native observation decoding uses JSON integers. The expectation decoder
// still uses ITF bigint objects and never writes observations.
@(private)
decode_actual :: proc(c: Trace_Context, path: string, value: json.Value, dst: any) -> bool {
	switch _ in dst {
	case string:
		s, ok := value.(json.String)
		if !ok {return failure(c, path, "expected a native JSON string")}
		(^string)(dst.data)^ = string(s)
	case bool:
		b, ok := value.(json.Boolean)
		if !ok {return failure(c, path, "expected a native JSON boolean")}
		(^bool)(dst.data)^ = bool(b)
	case int:
		n, ok := value.(json.Integer)
		if !ok || n < 0 || n > json.Integer(max(int)) {return failure(c, path, "expected a native JSON integer")}
		(^int)(dst.data)^ = int(n)
	case:
		object, ok := value.(json.Object)
		count := reflect.struct_field_count(dst.id)
		if !ok {return failure(c, path, "expected a native JSON record")}
		for i in 0..<count {
			field := reflect.struct_field_at(dst.id, i)
			child, exists := object[field.name]
			buf: [256]byte
			name := fmt.bprintf(buf[:], "%s.%s", path, field.name)
			if !exists {return failure(c, name, "missing field")}
			if !decode_actual(c, name, child, reflect.struct_field_value(dst, field)) {return false}
		}
		if len(object) != count {return failure(c, path, "unexpected fields")}
	}
	return true
}
