package x

import "core:mem"
import "core:strconv"
import "core:strings"
import soc "../soceffects"

import auth "../auth"
import "spec"

READER_HELP :: `Usage:
  noko connector x graphql query DOCUMENT --account A --grant RIGHT [--json] [--pretty]
  noko connector x sdk-query --account A --grant RIGHT [--json] [--pretty]
  noko connector x stream sample|filtered --account A --grant RIGHT [--max-events N] [--duration Ns]

Read grants: account_me, posts, search_posts, following_timeline
Stream grants: stream.sample, stream.filtered
Read options: --timeout-ms 1..600000, --retry 0
SDK input: one JSON object on stdin (8 MiB maximum)
Credentials: --origin api.x.com|api.twitter.com, --credential bearer|oauth1
`

Reader_Invocation :: struct {
	command: Command,
	failure_mode: Reader_Failure_Mode,
	json, pretty: bool,
}

@(private)
Reader_Flag :: enum u8 {
	Account, Grant, Timeout, Origin, Credential, Target, JSON, Pretty, Retry,
	Trace, Backoff, Retry_Base, Retry_Max, Media_Root, Events, Duration, Select,
}

@(private)
READER_FLAGS := [Reader_Flag]string{
	.Account = "--account", .Grant = "--grant", .Timeout = "--timeout-ms", .Origin = "--origin",
	.Credential = "--credential", .Target = "--target-account", .JSON = "--json", .Pretty = "--pretty",
	.Retry = "--retry", .Trace = "--trace-id", .Backoff = "--retry-backoff", .Retry_Base = "--retry-base-ms",
	.Retry_Max = "--retry-max-ms", .Media_Root = "--media-root-dir", .Events = "--max-events",
	.Duration = "--duration", .Select = "--select",
}

@(private)
reader_flags :: proc(argv: []string, allowed: bit_set[Reader_Flag]) -> ([Reader_Flag]string, bit_set[Reader_Flag], bool) {
	if len(argv) > 2*len(READER_FLAGS) {return {}, {}, false}
	values: [Reader_Flag]string
	seen: bit_set[Reader_Flag]
	for i := 0; i < len(argv); i += 1 {
		found := false
		for spelling, flag in READER_FLAGS {
			if argv[i] != spelling {continue}
			if flag not_in allowed || flag in seen {return {}, {}, false}
			found = true
			seen += {flag}
			if flag != .JSON && flag != .Pretty {
				i += 1
				if i == len(argv) || argv[i] == "" {return {}, {}, false}
				values[flag] = argv[i]
			}
			break
		}
		if !found {return {}, {}, false}
	}
	return values, seen, .Account in seen && .Grant in seen
}

@(private)
reader_decimal :: proc(text: string, low, high: u64) -> (u64, bool) {
	if !spec.digits(text, 20) {return 0, false}
	n, ok := strconv.parse_u64(text, 10)
	return n, ok && n >= low && n <= high
}

// This is the lane parser for the historical reader entry points. The caller
// owns bounded stdin acquisition and display formatting. Existing canonical
// flat commands continue through parse. No path or credential is opened here.
reader_parse :: proc(argv: []string, stdin: []u8, a: mem.Allocator) -> (Reader_Invocation, bool) {
	if len(argv) == 0 {return {}, false}
	start := 1
	id := spec.ID.Invalid
	allowed: bit_set[Reader_Flag] = {.Account, .Grant, .Origin, .Credential, .Target}
	switch argv[0] {
	case "graphql":
		if len(argv) < 3 || argv[1] != "query" || stdin != nil {return {}, false}
		start = 3
		allowed += {.Trace, .Backoff, .Retry_Base, .Retry_Max, .Media_Root, .JSON, .Pretty, .Retry, .Timeout}
	case "sdk-query":
		if len(stdin) == 0 || len(stdin) > READER_SDK_BYTES {return {}, false}
		allowed += {.JSON, .Pretty, .Retry, .Timeout}
	case "stream":
		if len(argv) < 2 || stdin != nil {return {}, false}
		start = 2
		switch argv[1] {
		case "sample": id = .stream_sample
		case "filtered": id = .stream_filtered
		case: return {}, false
		}
		allowed += {.Events, .Duration, .Select}
	case: return {}, false
	}
	values, seen, flags := reader_flags(argv[start:], allowed)
	if !flags || !auth.valid_name(values[.Account]) ||
	   (.Target in seen && !spec.digits(values[.Target], 19)) {return {}, false}
	if .Retry in seen {
		if _, ok := reader_decimal(values[.Retry], 0, 0); !ok {return {}, false}
	}
	for flag in ([?]Reader_Flag{.Retry_Base, .Retry_Max}) {
		if flag in seen {
			if _, ok := reader_decimal(values[flag], 0, u64(max(u32))); !ok {return {}, false}
		}
	}
	for flag in ([?]Reader_Flag{.Trace, .Backoff, .Media_Root}) {
		if flag in seen && !spec.clean(values[flag], spec.MAX_PATH_BYTES) {return {}, false}
	}
	timeout: u64 = 30000
	if .Timeout in seen {
		n, ok := reader_decimal(values[.Timeout], 1, 600000)
		if !ok {return {}, false}
		timeout = n
	}
	out := Reader_Invocation{json = .JSON in seen, pretty = .Pretty in seen}
	o: spec.Operands
	parsed := false
	switch argv[0] {
	case "graphql": o, parsed = lower_read(argv[2], a)
	case "sdk-query":
		o, out.failure_mode, parsed = lower_sdk_read(string(stdin), a)
		timeout = min(timeout, 30000)
	case "stream":
		args: [spec.MAX_ARGS]spec.Value
		if .Events in seen {
			n, ok := reader_decimal(values[.Events], 1, 1000)
			if !ok {return {}, false}
			args[spec.parameter_index(id, "maxEvents")] = n
		}
		if .Duration in seen {
			text := values[.Duration]
			if !strings.has_suffix(text, "s") {return {}, false}
			n, ok := reader_decimal(text[:len(text)-1], 1, 86400)
			if !ok {return {}, false}
			args[spec.parameter_index(id, "durationSeconds")] = n
		}
		selection := "id,text"
		if .Select in seen {selection = values[.Select]}
		selected, ok := decode_selection(selection)
		if !ok {return {}, false}
		o = {id = id, args = spec.arguments(id, args), select_fields = selected, timeout_ms = u32(timeout)}
		parsed = spec.validate(id, o) == .Valid
	}
	if !parsed {return {}, false}
	o.timeout_ms = u32(timeout)
	primary := spec.operation_right(o.id)
	if values[.Grant] != primary.name {return {}, false}
	cmd := Command{verb = .Read, id = o.id, operands = o, account = values[.Account], target = values[.Target],
		origin = .X, credential = .Bearer, primary = primary}
	origin, credential: Maybe(string)
	if .Origin in seen {origin = values[.Origin]}
	if .Credential in seen {credential = values[.Credential]}
	choices, valid := spec.decode_choices(o.id, origin, credential)
	if !valid {return {}, false}
	if choices.origin == .Twitter {cmd.origin = .Twitter}
	if choices.credential == .OAuth1 {cmd.credential = .OAuth1}
	out.command = cmd
	return out, true
}

// The renderer works on the checked output bytes owned by this call. Only
// whitespace is inserted; JSON strings and numeric spellings stay exact.
@(private)
reader_render :: proc(input: ^Buffer, pretty: bool, limit: int, a: mem.Allocator) -> (string, bool) {
	if input.failed {return "", false}
	text := buffer_text(input)
	if !pretty {return text, true}
	raw := transmute([]u8)text
	buf := buffer_start(limit, a)
	indent := 0
	in_string, escaped_byte := false, false
	for c, i in raw {
		if in_string {
			byte(&buf, c)
			if escaped_byte {escaped_byte = false}
			else if c == '\\' {escaped_byte = true}
			else if c == '"' {in_string = false}
			continue
		}
		switch c {
		case '"': in_string = true; byte(&buf, c)
		case '{', '[':
			byte(&buf, c)
			indent += 1
			if i+1 < len(raw) && raw[i+1] != '}' && raw[i+1] != ']' {
				put(&buf, "\n")
				for _ in 0 ..< indent {put(&buf, "  ")}
			}
		case '}', ']':
			indent -= 1
			if i > 0 && raw[i-1] != '{' && raw[i-1] != '[' {
				put(&buf, "\n")
				for _ in 0 ..< indent {put(&buf, "  ")}
			}
			byte(&buf, c)
		case ',':
			put(&buf, ",\n")
			for _ in 0 ..< indent {put(&buf, "  ")}
		case ':': put(&buf, ": ")
		case: byte(&buf, c)
		}
		if buf.failed {return "", false}
	}
	if in_string || indent != 0 || buf.failed {return "", false}
	return buffer_text(&buf), true
}

reader_execute_invocation :: proc(env: ^Environment, parsed: Reader_Invocation, out: []u8,
                                   a: mem.Allocator) -> (int, soc.Outcome) {
	return reader_execute(env, parsed.command, parsed.failure_mode, out, a, parsed.pretty)
}
