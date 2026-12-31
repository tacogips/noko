package x

import "core:encoding/json"
import "core:math"
import "core:mem"
import "core:strconv"
import soc "../soceffects"
import clock "../../taskreconcile"
import "spec"

DIGEST_HELP :: "Local JSON input, --select payload, --grant digest and exact --related-grant digest.<action>@ACCOUNT. Reads require an approved private backing grant. A nonempty cursor requires read/create grants and --plan, then --apply ID --confirm DIGEST."
DIGEST_HELP_INPUT :: `Input.operation: read-state, normalize-fetched-posts, validate-summary-output, persist-state, or no-digest-output. Prior results are ordered upstream[].output.payload objects.`
DIGEST_HELP_EXAMPLE :: `noko connector x digest --account xr --grant digest --related-grant digest.no-digest-output@xr --select payload --arguments '{"input":{"operation":"no-digest-output"}}'`

// The tree is owned by the caller arena. Number spellings borrow raw.
Digest_Input :: struct {
	action: spec.Digest_Action,
	config: soc.JSON_Node,
	now: Maybe(clock.Instant),
}

digest_input :: proc(raw: string, a: mem.Allocator) -> (input: Digest_Input, ok: bool) {
	envelope := decode_local_input(.digest, raw, a) or_return
	config := digest_tree(raw, a) or_return
	result := Digest_Input{action = envelope.mode.(spec.Digest_Action), config = config}
	if value, exists := soc.json_member(config, "nowIso"); exists {
		at := clock.parse_rfc3339(value.text) or_return
		if !digest_clock_valid(at) {return {}, false}
		result.now = at
	}
	return result, true
}

// Called after strict preflight. Use checked appends and retain the original
// numeric token, including IDs and counts beyond the exact f64 range.
@(private)
digest_tree :: proc(raw: string, a: mem.Allocator) -> (node: soc.JSON_Node, ok: bool) {
	tokens := json.make_tokenizer(raw, .JSON, true)
	first, err := json.get_token(&tokens)
	if err != nil {return {}, false}
	return digest_node(&tokens, first, a)
}

@(private)
digest_node :: proc(tokens: ^json.Tokenizer, first: json.Token, a: mem.Allocator) -> (node: soc.JSON_Node, ok: bool) {
	#partial switch first.kind {
	case .String:
		value, err := json.unquote_string(first, .JSON, a)
		return {kind = .String, text = value}, err == nil
	case .Integer, .Float: return {kind = .Number, text = first.text}, true
	case .True, .False: return {kind = .Bool, flag = first.kind == .True}, true
	case .Null: return {}, true
	case .Open_Brace, .Open_Bracket:
		object := first.kind == .Open_Brace
		end := json.Token_Kind.Close_Brace if object else .Close_Bracket
		keys := make([dynamic]string, a)
		items := make([dynamic]soc.JSON_Node, a)
		current, err := json.get_token(tokens)
		if err != nil {return {}, false}
		for current.kind != end {
			if object {
				key, key_err := json.unquote_string(current, .JSON, a)
				if key_err != nil {return {}, false}
				if _, failure := append(&keys, key); failure != nil {return {}, false}
				colon, colon_err := json.get_token(tokens)
				if colon_err != nil || colon.kind != .Colon {return {}, false}
				current, err = json.get_token(tokens)
				if err != nil {return {}, false}
			}
			item := digest_node(tokens, current, a) or_return
			if _, failure := append(&items, item); failure != nil {return {}, false}
			current, err = json.get_token(tokens)
			if err != nil {return {}, false}
			if current.kind == end {break}
			if current.kind != .Comma {return {}, false}
			current, err = json.get_token(tokens)
			if err != nil {return {}, false}
		}
		return {kind = .Object if object else .Array, keys = keys[:], items = items[:]}, true
	case: return {}, false
	}
}

@(private)
digest_field :: proc(n: soc.JSON_Node, key: string) -> soc.JSON_Node {
	value, _ := soc.json_member(n, key)
	return value
}

@(private)
digest_text :: proc(n: soc.JSON_Node, key: string) -> string {
	value := digest_field(n, key)
	return value.text if value.kind == .String else ""
}

@(private)
digest_array :: proc(n: soc.JSON_Node, key: string) -> []soc.JSON_Node {
	value := digest_field(n, key)
	return value.items if value.kind == .Array else nil
}

@(private)
digest_flag :: proc(n: soc.JSON_Node, key: string) -> bool {
	value := digest_field(n, key)
	return value.kind == .Bool && value.flag
}

@(private)
digest_payload :: proc(upstream: soc.JSON_Node) -> soc.JSON_Node {
	return digest_field(digest_field(upstream, "output"), "payload")
}

@(private)
digest_last :: proc(config: soc.JSON_Node) -> soc.JSON_Node {
	rows := digest_array(config, "upstream")
	for i := len(rows) - 1; i >= 0; i -= 1 {
		payload := digest_payload(rows[i])
		if payload.kind == .Object {return payload}
	}
	return {}
}

@(private)
digest_id_rank :: proc(id: string, ceiling: u128) -> (number: u128, ok: bool) {
	if id == "" {return 0, false}
	for c in transmute([]u8)id {
		if c < '0' || c > '9' {return 0, false}
		digit := u128(c - '0')
		if number > ceiling / 10 || number == ceiling / 10 && digit > ceiling % 10 {return 0, false}
		number = number * 10 + digit
	}
	return number, true
}

@(private)
digest_cursor_valid :: proc(id: string) -> bool {
	_, ok := digest_id_rank(id, max(u128))
	return len(id) <= 32 && ok
}

@(private)
digest_number :: proc(n: soc.JSON_Node) -> (f64, bool) {
	if n.kind != .Number {return 0, false}
	count: int
	number, ok := strconv.parse_f64(n.text, &count)
	return number, ok && count == len(n.text) && !math.is_nan(number) && !math.is_inf(number)
}

@(private)
digest_clock_valid :: proc(t: clock.Instant) -> bool {
	return t.seconds >= -62167219200 && t.seconds <= 253402300799 && t.nanos < 1_000_000_000
}

@(private)
digest_date :: proc(s: string) -> (instant: clock.Instant, ok: bool) {
	if len(s) > 64 {return {}, false}
	t := clock.parse_rfc3339(s) or_return
	t.nanos -= t.nanos % 1_000_000
	return t, true
}

@(private)
digest_string :: proc(b: ^Buffer, key, value: string) {
	quoted(b, key)
	put(b, ":")
	quoted(b, value)
}

@(private)
digest_int :: proc(b: ^Buffer, key: string, value: i64) {
	buf: [32]u8
	quoted(b, key)
	put(b, ":")
	put(b, strconv.write_int(buf[:], value, 10))
}

@(private)
digest_bool :: proc(b: ^Buffer, key: string, value: bool) {
	quoted(b, key)
	put(b, ":true" if value else ":false")
}

@(private)
digest_begin :: proc(b: ^Buffer, input: Digest_Input, status: string) {
	put(b, "{")
	digest_string(b, "addon", "noko/x-digest")
	if step := digest_text(input.config, "stepId"); step != "" {
		put(b, ",")
		digest_string(b, "stepId", step)
	}
	put(b, ",")
	digest_string(b, "status", status)
	put(b, ",")
}

@(private)
digest_no_output :: proc(input: Digest_Input, b: ^Buffer) {
	last := digest_last(input.config)
	digest_begin(b, input, "no_digest")
	digest_string(b, "maxFetchedPostId", digest_text(last, "maxFetchedPostId"))
	put(b, ",")
	digest_string(b, "stateFile", digest_text(last, "stateFile"))
	put(b, ",")
	digest_bool(b, "persisted", digest_flag(last, "persisted"))
	put(b, `,"replyText":"","shouldSendTelegram":false,"when":{"always":true}}`)
}
