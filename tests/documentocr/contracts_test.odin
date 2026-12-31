package documentocr_tests

import "core:mem"
import "core:testing"
import codec "../../odin/connectors/documentocr/codec"
import result "../../odin/connectors/documentocr/result"
import spec "../../odin/connectors/documentocr/spec"
import writer "../../odin/connectors/documentocr/writer"
import gcs "../../odin/connectors/gcsreader/spec"
import registry "../../odin/connectors/registry"

@(test)
documentocr_closed_routes :: proc(t: ^testing.T) {
	testing.expect_value(t, registry.validate(), registry.Registry_Error.None)
	family, found := registry.find(spec.FAMILY)
	if !testing.expect(t, found) {return}
	testing.expect_value(t, len(family.operations), spec.COUNT)
	testing.expect(t, spec.resolve(.V1, "documentai.projects.locations.processors.list").id == .Processors_List)
	testing.expect(t, spec.resolve(.V1, "projects.locations.processors.dataset.listDocuments").id == .Invalid)
	testing.expect(t, spec.resolve(.V1beta3, "projects.locations.processors.dataset.batchDeleteDocuments").role == .Deleter)
	testing.expect(t, spec.resolve(.V1beta3, "projects.locations.processors.delete").id == .Invalid)
	for invalid in ([]string{"gs://bucket/prefix//", "gs://bucket/../", "gs://bucket/a%2Fb/", "gs://bucket/a?b/"}) {
		_, accepted := gcs.parse(invalid, true)
		testing.expect(t, !accepted)
	}
}

@(test)
documentocr_span_and_body_boundaries :: proc(t: ^testing.T) {
	work: codec.Scratch
	if !testing.expect(t, codec.scratch_open(&work, 2 * mem.Megabyte)) {return}
	defer codec.scratch_close(&work)
	a := codec.scratch_allocator(&work)
	_, injected := writer.process_body(`{"inlineDocument":null}`, {0x61}, "application/pdf", a)
	testing.expect(t, !injected)
	body, built := writer.process_body(`{ "skipHumanReview" : true }`, {0x61}, "application/pdf", a)
	testing.expect(t, built)
	testing.expect_value(t, body, `{ "skipHumanReview" : true ,"rawDocument":{"content":"YQ==","mimeType":"application/pdf"}}`)
	_, memory_refused := writer.process_body("{}", {0x61}, "application/pdf", mem.nil_allocator())
	testing.expect(t, !memory_refused)
	_, repeated := codec.parse(`{"text":"a","te\u0078t":"b"}`, a)
	testing.expect(t, !repeated)
	first, first_ok := codec.parse(`{"text":"é","shardInfo":{"shardCount":"2"},"pages":[{"pageNumber":1,"layout":{"textAnchor":{"textSegments":[{"endIndex":"1"}]}}}]}`, a)
	second, second_ok := codec.parse(`{"text":"寿","shardInfo":{"shardCount":"2","shardIndex":"1","textOffset":"1","pageOffset":1},"pages":[{"pageNumber":1,"layout":{"confidence":0,"textAnchor":{"textSegments":[{"endIndex":"1"}]}}}]}`, a)
	if !testing.expect(t, first_ok && second_ok) {return}
	one, parsed_one := result.parse_document(first, true)
	two, parsed_two := result.parse_document(second, true)
	if !testing.expect(t, parsed_one && parsed_two) {return}
	out, rendered := result.render({one, two}, 4096, a)
	testing.expect(t, rendered)
	testing.expect_value(t, out, `{"text":"é寿","pages":[{"pageNumber":1,"spans":[{"start":0,"end":1}]},{"pageNumber":2,"confidence":0,"spans":[{"start":1,"end":2}]}]}` + "\n")
	two.text_offset = 2
	_, rendered = result.render({one, two}, 4096, a)
	testing.expect(t, !rendered)
}
