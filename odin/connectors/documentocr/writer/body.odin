package documentocr_writer

import "core:encoding/base64"
import "core:mem"
import "core:strings"
import "../codec"
import "../operands"
import "../spec"
import "../../transport"
import gcs "../../gcsreader/spec"

process_options :: operands.process_options

// The base64 and request text borrow the caller's scratch allocator.
process_body :: proc(body: string, raw: []u8, mime: string, a: mem.Allocator) -> (out: string, ok: bool) {
	if len(raw) == 0 || len(raw) > spec.MAX_FILE || !spec.mime_valid(mime) {return "", false}
	obj := process_options(body, a) or_return
	options := "{}" if body == "" else body
	close := strings.last_index_byte(options, '}')
	size := ((len(raw)+2)/3)*4
	if close < 0 || len(options) > spec.MAX_JSON - size - 128 {return "", false}
	encoded, err := make([]u8, size, a)
	if err != nil {return "", false}
	n, encode_err := base64.encode_into_buf(encoded, raw)
	if encode_err != nil || len(n) != size {return "", false}
	b := codec.open(spec.MAX_JSON, a)
	codec.write(&b, options[:close])
	if len(obj.keys) != 0 {codec.write(&b, ",")}
	codec.write(&b, "\"rawDocument\":{\"content\":\"", string(encoded), "\",\"mimeType\":")
	codec.quote(&b, mime)
	codec.write(&b, "}", options[close:])
	return codec.value(&b)
}

batch_body :: proc(input, output, mime: string, a: mem.Allocator) -> (string, bool) {
	if _, ok := gcs.parse(input, false); !ok {return "", false}
	if _, ok := gcs.parse(output, true); !ok {return "", false}
	if !spec.mime_valid(mime) {return "", false}
	b := codec.open(8192, a)
	codec.write(&b, "{\"inputDocuments\":{\"gcsDocuments\":{\"documents\":[{\"gcsUri\":")
	codec.quote(&b, input)
	codec.write(&b, ",\"mimeType\":")
	codec.quote(&b, mime)
	codec.write(&b, "}]}},\"documentOutputConfig\":{\"gcsOutputConfig\":{\"gcsUri\":")
	codec.quote(&b, output)
	codec.write(&b, "}}}")
	return codec.value(&b)
}

// Sends the canonical body prepared and approved for the family operation.
// The transport still rechecks the revocable admission at the send boundary.
execute :: proc(c: ^codec.Connection, s: spec.Selection, body: string, cap: u64, a: mem.Allocator) -> (transport.Response, transport.Failure) {
	if (!spec.is_batch(s.id) && !spec.is_process(s.id)) || s.mode != .Apply ||
	   !codec.host_matches(c, s.location) || len(body) == 0 || len(body) > spec.MAX_JSON {
		return {}, {code = .Invalid_Request}
	}
	path, valid := codec.path(s, a)
	if !valid {return {}, {code = .Invalid_Request}}
	return codec.send(c, path, body, true, cap, a)
}
