#+build darwin
package connector_host

// Closed dispatch switch. Each private handler tag is bound to one fixed call site over
// an owned input snapshot. No handler reopens a path, reads the environment or accepts a
// function pointer, executable or digest from a caller.

import "base:runtime"
import anydoc "../../anydoc"
import pdfcli "../../pdfcli"
import catalog "../catalog"

Handler_Result :: struct {
	status: Dispatch_Status,
	body:   []u8, // owned canonical result JSON object, nil unless status is .Ok
}

// Calls per handler tag since process start. Tests assert actual counts.
@(private)
handler_calls: [catalog.Handler]u32

@(private)
handler_call_count :: proc(tag: catalog.Handler) -> u32 {
	return handler_calls[tag]
}

@(private)
handler_calls_reset :: proc() {
	handler_calls = {}
}

@(private)
result_release :: proc(r: ^Handler_Result, a: runtime.Allocator) {
	if r.body != nil {delete(r.body, a)}
	r^ = {}
}

// The only entry into a handler. Both release adapters reach it.
@(private)
run_handler :: proc(tag: catalog.Handler, name: string, input: []u8, out_cap: u64, a: runtime.Allocator) -> Handler_Result {
	handler_calls[tag] += 1
	switch tag {
	case .Anydoc_Detect:
		return handle_detect(name, input, a)
	case .Anydoc_Convert:
		return handle_convert(name, input, out_cap, a)
	case .Pdf_Info:
		return handle_pdf(input, a)
	case .None:
	}
	return {status = .Handler_Failed}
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

@(private)
host_format :: proc(name: string, input: []u8, convert: bool) -> (anydoc.Format, bool) {
	head := input[:min(len(input), anydoc.DETECT_HEAD_BYTES)]
	f, fail := anydoc.detect(name, head)
	if fail != .None {return .Unknown, false}
	switch f {
	case .Csv, .Text, .Markdown, .Rtf:
		return f, true
	case .Pdf:
		return f, !convert
	case .Epub, .Unknown, .Doc, .Docx, .Ppt, .Pptx, .Excel, .Odt, .Ods, .Odp:
	}
	return .Unknown, false
}

@(private)
finish :: proc(o: ^Out, buf: []u8, a: runtime.Allocator) -> Handler_Result {
	if !o.ok {
		delete(buf, a)
		return {status = .Handler_Failed}
	}
	return {status = .Ok, body = buf[:o.n]}
}

@(private)
handle_detect :: proc(name: string, input: []u8, a: runtime.Allocator) -> Handler_Result {
	f, ok := host_format(name, input, false)
	if !ok {return {status = .Handler_Failed}}
	buf, err := make([]u8, int(catalog.DETECT_OUTPUT_BYTES), a)
	if err != nil {return {status = .Allocation}}
	o := out_make(buf)
	out_put(&o, `{"format":"`)
	out_put(&o, FORMAT_NAMES[f])
	out_put(&o, `"}`)
	return finish(&o, buf, a)
}

@(private)
handle_convert :: proc(name: string, input: []u8, out_cap: u64, a: runtime.Allocator) -> Handler_Result {
	f, ok := host_format(name, input, true)
	if !ok {return {status = .Handler_Failed}}
	if !anydoc.magic_matches(f, input) {return {status = .Handler_Failed}}
	if out_cap == 0 || out_cap > catalog.MARKDOWN_OUTPUT_BYTES {return {status = .Limit}}
	md, merr := make([]u8, int(out_cap), a)
	if merr != nil {return {status = .Allocation}}
	defer delete(md, a)
	limits := anydoc.DEFAULT_LIMITS
	limits.input_bytes = u64(len(input))
	limits.markdown_bytes = out_cap
	budget: anydoc.Budget
	res := anydoc.convert_textual(f, input, md, &budget, limits)
	if res.failure == .Limit || res.truncated {return {status = .Limit}}
	if res.failure == .Allocation {return {status = .Allocation}}
	if res.failure != .None || res.length < 0 || res.length > len(md) {return {status = .Handler_Failed}}
	text := md[:res.length]
	// Complete encoded length is checked before allocation.
	name_text := FORMAT_NAMES[f]
	total := u64(len(`{"format":"`)) + u64(len(name_text)) + u64(len(`","markdown":"`)) + escaped_len(text) + u64(len(`"}`))
	if total > catalog.ENCODED_OUTPUT_BYTES {return {status = .Limit}}
	buf, err := make([]u8, int(total), a)
	if err != nil {return {status = .Allocation}}
	o := out_make(buf)
	out_put(&o, `{"format":"`)
	out_put(&o, name_text)
	out_put(&o, `","markdown":"`)
	out_escaped(&o, text)
	out_put(&o, `"}`)
	if o.n != int(total) {o.ok = false}
	return finish(&o, buf, a)
}

@(private)
handle_pdf :: proc(input: []u8, a: runtime.Allocator) -> Handler_Result {
	info := pdfcli.info_of_bytes(input)
	#partial switch info.stop {
	case .None:
	case .No_Memory:
		return {status = .Allocation}
	case:
		return {status = .Handler_Failed}
	}
	buf, err := make([]u8, int(catalog.INFO_OUTPUT_BYTES), a)
	if err != nil {return {status = .Allocation}}
	o := out_make(buf)
	out_put(&o, `{"pageCount":`)
	out_u64(&o, u64(info.pages))
	out_put(&o, `,"version":"`)
	out_u64(&o, u64(info.major))
	out_byte(&o, '.')
	out_u64(&o, u64(info.minor))
	out_put(&o, `"}`)
	return finish(&o, buf, a)
}
