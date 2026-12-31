package documentocr_deleter

import "core:mem"
import "../codec"
import "../operands"
import "../intent"
import "../spec"
import "../../transport"

body :: operands.delete_body

// Correlates a terminal answer with the complete requested revision set.
completed :: proc(metadata, response: codec.Node, expected: intent.Digest, count: int, a: mem.Allocator) -> intent.State {
	mt, mk := codec.text(metadata, "@type")
	rt, rk := codec.text(response, "@type")
	base :: "type.googleapis.com/google.cloud.documentai.v1beta3."
	if !mk || !rk || mt != base + "BatchDeleteDocumentsMetadata" || rt != base + "BatchDeleteDocumentsResponse" {return .Unknown}
	items, found := codec.member(metadata, "individualBatchDeleteStatuses")
	if !found || items.kind != .Array || len(items.items) != count {return .Unknown}
	if total, present := codec.member(metadata, "totalDocumentCount"); present {
		n, valid := spec.decimal(total.text)
		if total.kind != .Number || !valid || n != u64(count) {return .Unknown}
	}
	failed: u64
	b := codec.open(spec.MAX_JSON, a)
	codec.write(&b, "[")
	for row, i in items.items {
		doc, known := codec.member(row, "documentId")
		if !known || doc.kind != .Object {return .Unknown}
		if status, present := codec.member(row, "status"); present {
			if status.kind != .Object {return .Unknown}
			if _, has_code := codec.member(status, "code"); has_code {
				n, valid := codec.natural(status, "code")
				if !valid || n > 16 {return .Unknown}
				if n != 0 {failed += 1}
			}
		}
		if i > 0 {codec.write(&b, ",")}
		codec.emit(&b, doc, a)
	}
	if errors, present := codec.member(metadata, "errorDocumentCount"); present {
		n, valid := spec.decimal(errors.text)
		if errors.kind != .Number || !valid || n != failed {return .Unknown}
	}
	codec.write(&b, "]")
	value, valid := codec.value(&b)
	if !valid {return .Unknown}
	request, n, canonical := body(value, u64(count), a)
	if !canonical || n != count || !intent.equal(intent.sha(request), expected) {return .Unknown}
	return .Succeeded if failed == 0 else .Failed
}

// Sends the canonical body prepared and approved for the family operation.
// The transport still rechecks the revocable admission at the send boundary.
execute :: proc(c: ^codec.Connection, s: spec.Selection, body: string, cap: u64, a: mem.Allocator) -> (transport.Response, transport.Failure) {
	if (s.id != .Documents_Delete || s.version != .V1beta3) || s.mode != .Apply ||
	   !codec.host_matches(c, s.location) || len(body) == 0 || len(body) > spec.MAX_JSON {
		return {}, {code = .Invalid_Request}
	}
	path, valid := codec.path(s, a)
	if !valid {return {}, {code = .Invalid_Request}}
	return codec.send(c, path, body, true, cap, a)
}
