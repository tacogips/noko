package documentocr_result

import "core:math"
import "core:mem"
import "core:strconv"
import "core:unicode/utf8"
import "../codec"
import "../spec"

MAX_SHARDS :: 1000

Shard :: struct {
	index, count, text_offset, page_offset: u64,
	text: string,
	pages: []codec.Node,
}

parse_document :: proc(doc: codec.Node, shard: bool) -> (out: Shard, ok: bool) {
	if doc.kind != .Object {return {}, false}
	if text, found := codec.member(doc, "text"); found {
		if text.kind != .String || !utf8.valid_string(text.text) {return {}, false}
		out.text = text.text
	}
	if pages, found := codec.member(doc, "pages"); found {
		if pages.kind != .Array {return {}, false}
		out.pages = pages.items
	}
	info, has_info := codec.member(doc, "shardInfo")
	if !shard {
		if has_info {return {}, false}
		out.count = 1
		return out, true
	}
	if !has_info {
		out.count = 1
		return out, true
	}
	if info.kind != .Object {return {}, false}
	out.count = codec.natural(info, "shardCount", true) or_return
	if out.count == 0 || out.count > MAX_SHARDS {return {}, false}
	if _, present := codec.member(info, "shardIndex"); present {
		out.index = codec.natural(info, "shardIndex", true) or_return
	}
	if _, present := codec.member(info, "textOffset"); present {
		out.text_offset = codec.natural(info, "textOffset", true) or_return
	}
	if _, present := codec.member(info, "pageOffset"); present {
		out.page_offset = codec.natural(info, "pageOffset") or_return
	}
	return out, out.index < out.count && out.text_offset <= spec.MAX_JSON && out.page_offset <= spec.MAX_JSON
}

@(private)
number :: proc(b: ^codec.Buffer, n: u64) {
	digits: [24]u8
	codec.write(b, strconv.write_int(digits[:], i64(n), 10))
}

@(private)
page :: proc(b: ^codec.Buffer, node: codec.Node, expected, local_number, start_offset, end_offset: u64) -> bool {
	if node.kind != .Object {return false}
	page_number := codec.natural(node, "pageNumber") or_return
	if page_number != local_number {return false}
	layout := codec.member(node, "layout") or_return
	if layout.kind != .Object {return false}
	codec.write(b, "{\"pageNumber\":")
	number(b, expected)
	if conf, exists := codec.member(layout, "confidence"); exists {
		if conf.kind != .Number {return false}
		n := strconv.parse_f64(conf.text) or_return
		if math.is_nan(n) || math.is_inf(n, 0) || n < 0 || n > 1 {return false}
		codec.write(b, ",\"confidence\":", conf.text)
	}
	codec.write(b, ",\"spans\":[")
	if anchor, has_anchor := codec.member(layout, "textAnchor"); has_anchor {
		if anchor.kind != .Object {return false}
		if segments, has_segments := codec.member(anchor, "textSegments"); has_segments {
			if segments.kind != .Array {return false}
			prior := start_offset
			for span, index in segments.items {
				start: u64
				if _, exists := codec.member(span, "startIndex"); exists {
					start = codec.natural(span, "startIndex", true) or_return
				}
				end := codec.natural(span, "endIndex", true) or_return
				// Document AI anchors within each shard index its own text.
				if start > end || end > end_offset - start_offset {return false}
				start += start_offset
				end += start_offset
				if start < prior {return false}
				prior = end
				if index != 0 {codec.write(b, ",")}
				codec.write(b, "{\"start\":")
				number(b, start)
				codec.write(b, ",\"end\":")
				number(b, end)
				codec.write(b, "}")
			}
		}
	}
	codec.write(b, "]}")
	return !b.failed
}

// Shards must be complete in numeric index order. Text offsets count Unicode
// code points. Page numbers and half-open spans are global in the output.
render :: proc(shards: []Shard, cap: int, a: mem.Allocator) -> (string, bool) {
	if len(shards) == 0 || len(shards) > MAX_SHARDS || cap <= 0 || cap > spec.MAX_JSON {return "", false}
	text, pages := codec.open(cap, a), codec.open(cap, a)
	var_offset, page_count := u64(0), u64(0)
	for doc, i in shards {
		if doc.index != u64(i) || doc.count != u64(len(shards)) || doc.text_offset != var_offset ||
		   doc.page_offset != 0 && doc.page_offset != page_count {return "", false}
		start := var_offset
		for _ in doc.text {var_offset += 1}
		if var_offset > spec.MAX_JSON {return "", false}
		codec.write(&text, doc.text)
		local_base := page_count
		if len(doc.pages) > 0 {
			first, known := codec.natural(doc.pages[0], "pageNumber")
			if !known || first != 1 && first != page_count+1 {return "", false}
			if first == 1 {local_base = 0}
		}
		for node, j in doc.pages {
			if page_count > 0 {codec.write(&pages, ",")}
			page_count += 1
			if !page(&pages, node, page_count, local_base+u64(j)+1, start, var_offset) {return "", false}
		}
	}
	if page_count == 0 || text.failed || pages.failed {return "", false}
	b := codec.open(cap, a)
	t, _ := codec.value(&text)
	p, _ := codec.value(&pages)
	codec.write(&b, "{\"text\":")
	codec.quote(&b, t)
	codec.write(&b, ",\"pages\":[", p, "]}\n")
	return codec.value(&b)
}

process_response :: proc(data: string, cap: int, a: mem.Allocator) -> (out: string, ok: bool) {
	root := codec.parse(data, a) or_return
	doc := codec.member(root, "document") or_return
	item := parse_document(doc, false) or_return
	return render({item}, cap, a)
}
