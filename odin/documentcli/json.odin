package documentcli

import "core:unicode/utf8"
import anydoc "../anydoc"
import catalog "../connectors/catalog"

// Bounded, escaped, machine-readable result. Fixed key order:
// id, version, result, reason, completed, succeeded, failed, usage, items.
// Converted Markdown is data: it is escaped, marked untrusted and never interpreted.

Json :: Buf_Writer

// Bounded byte writer shared by the JSON result and the plain-text help.
Buf_Writer :: struct {
	buf: []u8,
	n:   int,
	ok:  bool,
}

@(private, rodata)
FORMAT_NAMES := [anydoc.Format]string {
	.Unknown  = "unknown",
	.Csv      = "csv",
	.Text     = "text",
	.Markdown = "markdown",
	.Rtf      = "rtf",
	.Pdf      = "pdf",
	.Epub     = "epub",
	.Doc      = "doc",
	.Docx     = "docx",
	.Ppt      = "ppt",
	.Pptx     = "pptx",
	.Excel    = "excel",
	.Odt      = "odt",
	.Ods      = "ods",
	.Odp      = "odp",
}

@(private, rodata)
FAILURE_NAMES := [anydoc.Failure]string {
	.None        = "none",
	.Denied      = "denied",
	.Invalid     = "invalid",
	.Io          = "io",
	.Unsupported = "unsupported",
	.Malformed   = "malformed",
	.Encrypted   = "encrypted",
	.Missing_Text = "missing_text",
	.Limit       = "limit",
	.Allocation  = "allocation",
}

@(private, rodata)
REASON_NAMES := [anydoc.Reason]string {
	.None      = "none",
	.Complete  = "complete",
	.Stopped   = "stopped",
	.Cancelled = "cancelled",
}

@(private, rodata)
RESULT_NAMES := [catalog.Result_Tag]string {
	.None           = "none",
	.Classification = "classification",
	.Markdown       = "markdown",
}

JSON_SLACK :: 64 * 1024

// The buffer that holds the result of `b`: fixed framing for at most 50 items, plus six
// bytes, what an escaped control byte takes, per published Markdown byte. Only a
// converted item that succeeded publishes any; what a failed one was charged does not
// count. ok is false when the size does not fit an int.
json_size :: proc(plan: catalog.Plan, b: anydoc.Batch) -> (size: int, ok: bool) {
	total := JSON_SLACK
	if plan.op == .Convert {
		for item in anydoc.batch_results(b) {
			if item.failure != .None {continue}
			if len(item.markdown) > (max(int) - total) / 6 {return 0, false}
			total += 6 * len(item.markdown)
		}
	}
	return total, true
}

put :: proc(j: ^Buf_Writer, s: string) {
	if !j.ok {return}
	if len(s) > len(j.buf) - j.n {
		j.ok = false
		return
	}
	copy(j.buf[j.n:], s)
	j.n += len(s)
}

@(private)
put_byte :: proc(j: ^Buf_Writer, c: u8) {
	if !j.ok {return}
	if j.n >= len(j.buf) {
		j.ok = false
		return
	}
	j.buf[j.n] = c
	j.n += 1
}

@(private)
put_u64 :: proc(j: ^Buf_Writer, v: u64) {
	digits: [20]u8
	i := len(digits)
	x := v
	for {
		i -= 1
		digits[i] = u8('0' + x % 10)
		x /= 10
		if x == 0 {break}
	}
	put(j, string(digits[i:]))
}

@(private)
put_bool :: proc(j: ^Buf_Writer, b: bool) {
	put(j, b ? "true" : "false")
}

// Immutable and private: every later render reads it.
@(private)
HEX :: "0123456789abcdef"

// A JSON string of valid UTF-8. Quote, backslash, controls and DEL are escaped;
// everything else, including multibyte text, is preserved. Invalid UTF-8 fails the render.
@(private)
put_string :: proc(j: ^Buf_Writer, s: string) {
	if !utf8.valid_string(s) {
		j.ok = false
		return
	}
	put_byte(j, '"')
	// A constant is indexed by a variable only through a local.
	digits := HEX
	for i in 0 ..< len(s) {
		c := s[i]
		switch {
		case c == '"':
			put(j, `\"`)
		case c == '\\':
			put(j, `\\`)
		case c == '\n':
			put(j, `\n`)
		case c == '\r':
			put(j, `\r`)
		case c == '\t':
			put(j, `\t`)
		case c < 0x20 || c == 0x7f:
			put(j, `\u00`)
			put_byte(j, digits[c >> 4])
			put_byte(j, digits[c & 15])
		case:
			put_byte(j, c)
		}
	}
	put_byte(j, '"')
}

// Serialize a returned batch for its plan. ok is false when the encoded text does not
// fit storage or any string is not valid UTF-8; nothing is then publishable.
render_json :: proc(plan: catalog.Plan, b: anydoc.Batch, storage: []u8) -> (out: []u8, ok: bool) {
	j := Buf_Writer {
		buf = storage,
		ok  = true,
	}
	put(&j, `{"id":`)
	put_string(&j, plan.id)
	put(&j, `,"version":`)
	put_u64(&j, u64(plan.version))
	put(&j, `,"result":`)
	put_string(&j, RESULT_NAMES[plan.result])
	put(&j, `,"reason":`)
	put_string(&j, REASON_NAMES[b.reason])
	put(&j, `,"completed":`)
	put_u64(&j, u64(b.completed))
	put(&j, `,"succeeded":`)
	put_u64(&j, u64(b.succeeded))
	put(&j, `,"failed":`)
	put_u64(&j, u64(b.failed))
	put(&j, `,"usage":{"input":`)
	put_u64(&j, b.budget.input)
	put(&j, `,"output":`)
	put_u64(&j, b.budget.output)
	put(&j, `,"work":`)
	put_u64(&j, b.budget.work)
	put(&j, `,"reads":`)
	put_u64(&j, b.budget.reads)
	put(&j, `,"pages":`)
	put_u64(&j, b.budget.pages)
	put(&j, `},"items":[`)
	for item, i in anydoc.batch_results(b) {
		if i > 0 {put_byte(&j, ',')}
		put(&j, `{"index":`)
		put_u64(&j, u64(i))
		if item.failure != .None {
			put(&j, `,"failure":`)
			put_string(&j, FAILURE_NAMES[item.failure])
		} else {
			put(&j, `,"format":`)
			put_string(&j, FORMAT_NAMES[item.format])
			put(&j, `,"input_bytes":`)
			put_u64(&j, item.input_bytes)
			if plan.op == .Convert {
				put(&j, `,"untrusted":true,"truncated":`)
				put_bool(&j, item.truncated)
				put(&j, `,"markdown":`)
				put_string(&j, string(item.markdown))
			}
		}
		put_byte(&j, '}')
	}
	put(&j, "]}\n")
	if !j.ok {return nil, false}
	return storage[:j.n], true
}
