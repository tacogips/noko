package gcsreader

import "core:crypto/hash"
import "core:mem"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:time"
import codec "../../documentocr/codec"
import ocr "../../documentocr/spec"
import "../spec"
import "../../transport"

MAX_OBJECTS :: 1000
MAX_PAGES :: 100

Read_Limits :: struct {
	bucket_bytes, object_bytes, list_bytes: u64,
	pages, objects: int,
}

Scope :: struct {
	input, output: spec.Location,
	generation: u64,
	mime: string,
	protect_until: i64,
	limits: Read_Limits,
}

Object :: struct {
	key: string,
	generation, size: u64,
}

Facts :: struct {
	object: Object,
	retention_until, retention_effective: i64,
	retention_period: u64,
	content: [32]u8,
}

@(private)
valid :: proc(c: ^codec.Connection, scope: Scope) -> bool {
	return c != nil && c.host == spec.HOST && spec.bucket_valid(scope.input.bucket) &&
	       spec.bucket_valid(scope.output.bucket) && spec.key_valid(scope.input.key, false) &&
	       spec.key_valid(scope.output.key, true) && scope.generation > 0 &&
	       ocr.mime_valid(scope.mime) && scope.protect_until > 0 &&
	       scope.limits.pages > 0 && scope.limits.pages <= MAX_PAGES &&
	       scope.limits.objects > 0 && scope.limits.objects <= MAX_OBJECTS &&
	       scope.limits.bucket_bytes > 0 && scope.limits.bucket_bytes <= ocr.MAX_JSON &&
	       scope.limits.object_bytes > 0 && scope.limits.object_bytes <= ocr.MAX_JSON &&
	       scope.limits.list_bytes > 0 && scope.limits.list_bytes <= ocr.MAX_JSON
}

@(private)
object_path :: proc(bucket, key: string, generation: u64, media: bool, a: mem.Allocator) -> (string, bool) {
	b := codec.open(4096, a)
	codec.write(&b, "/storage/v1/b/", bucket, "/o/")
	codec.encoded(&b, key)
	digits: [24]u8
	codec.write(&b, "?ifGenerationMatch=", strconv.write_uint(digits[:], generation, 10))
	if media {codec.write(&b, "&alt=media")}
	return codec.value(&b)
}

@(private)
epoch :: proc(s: string) -> (value: i64, ok: bool) {
	t, n := time.rfc3339_to_time_utc(s)
	if n == 0 || n != len(s) {return 0, false}
	return time.time_to_unix(t), true
}

@(private)
get_json :: proc(c: ^codec.Connection, path: string, limit: u64, a: mem.Allocator) -> (out: codec.Node, size: int, ok: bool) {
	r, fault := codec.send(c, path, "", false, limit, a)
	defer transport.response_destroy(&r)
	if fault.code != .None || r.status != 200 || !codec.live(c) {return {}, 0, false}
	// Numeric tokens and decoded views stay backed by the scratch arena.
	raw, err := strings.clone(string(r.body), a)
	if err != nil {return {}, 0, false}
	root := codec.parse(raw, a) or_return
	return root, len(raw), root.kind == .Object
}

@(private)
media :: proc(c: ^codec.Connection, bucket: string, object: Object, limit: u64, a: mem.Allocator) -> (out: transport.Response, ok: bool) {
	if object.size == 0 || object.size > limit {return {}, false}
	path := object_path(bucket, object.key, object.generation, true, a) or_return
	r, fault := codec.send(c, path, "", false, object.size, a)
	encoding, enc_count := transport.header_counted(&r, "Content-Encoding")
	_, range_count := transport.header_counted(&r, "Content-Range")
	generation, gen_count := transport.header_counted(&r, "X-Goog-Generation")
	got_generation, _ := ocr.decimal(generation)
	if fault.code != .None || r.status != 200 || u64(len(r.body)) != object.size ||
	   range_count != 0 || !(enc_count == 0 || enc_count == 1 && encoding == "identity") ||
	   !(gen_count == 0 || gen_count == 1 && got_generation == object.generation) || !codec.live(c) {
		transport.response_destroy(&r)
		return {}, false
	}
	return r, true
}

// Protects the live object name through the absolute processing deadline.
input_facts :: proc(c: ^codec.Connection, scope: Scope, now: i64, a: mem.Allocator) -> (out: Facts, ok: bool) {
	if !valid(c, scope) || now <= 0 || now >= scope.protect_until {return {}, false}
	path, err := strings.concatenate({"/storage/v1/b/", scope.input.bucket}, a)
	if err != nil {return {}, false}
	bucket, _ := get_json(c, path, scope.limits.bucket_bytes, a) or_return
	if name := codec.text(bucket, "name") or_return; name != scope.input.bucket {return {}, false}
	if versioning, present := codec.member(bucket, "versioning"); present {
		enabled := codec.member(versioning, "enabled") or_return
		if enabled.kind != .Bool || enabled.flag {return {}, false}
	}
	policy := codec.member(bucket, "retentionPolicy") or_return
	locked := codec.member(policy, "isLocked") or_return
	period := codec.natural(policy, "retentionPeriod", true) or_return
	if locked.kind != .Bool || !locked.flag || period == 0 {return {}, false}
	effective := codec.text(policy, "effectiveTime") or_return
	since := epoch(effective) or_return
	if since <= 0 || since > now {return {}, false}
	object_endpoint := object_path(scope.input.bucket, scope.input.key, scope.generation, false, a) or_return
	node, _ := get_json(c, object_endpoint, scope.limits.object_bytes, a) or_return
	gen := codec.natural(node, "generation", true) or_return
	size := codec.natural(node, "size", true) or_return
	name := codec.text(node, "name") or_return
	object_bucket := codec.text(node, "bucket") or_return
	mime := codec.text(node, "contentType") or_return
	retention := codec.text(node, "retentionExpirationTime") or_return
	until := epoch(retention) or_return
	if gen != scope.generation || name != scope.input.key || object_bucket != scope.input.bucket ||
	   mime != scope.mime || until < scope.protect_until || size == 0 || size > ocr.MAX_FILE {return {}, false}
	if encoding, exists := codec.member(node, "contentEncoding"); exists {
		if encoding.kind != .String || encoding.text != "identity" {return {}, false}
	}
	object := Object{name, gen, size}
	raw := media(c, object_bucket, object, scope.limits.object_bytes, a) or_return
	defer transport.response_destroy(&raw)
	out = {object = object, retention_until = until, retention_effective = since, retention_period = period}
	hash.hash_string_to_buffer(.SHA256, string(raw.body), out.content[:])
	return out, true
}

@(private)
object_less :: proc(a, b: Object) -> bool {return a.key < b.key}

// Lists the complete authorized prefix. Output strings use the caller's arena.
list :: proc(c: ^codec.Connection, scope: Scope, directory: string, empty: bool, allocator: mem.Allocator) -> (out: []Object, ok: bool) {
	if !valid(c, scope) || !strings.has_prefix(directory, scope.output.key) ||
	   !spec.key_valid(directory, true) {return nil, false}
	items, err := make([dynamic]Object, 0, scope.limits.objects, allocator)
	if err != nil {return nil, false}
	defer delete(items)
	pager: transport.Pager
	transport.pager_open(&pager, scope.limits.pages, scope.limits.list_bytes)
	defer transport.pager_close(&pager)
	token := ""
	total: u64
	for {
		work: codec.Scratch
		if !codec.scratch_open(&work, 64*mem.Megabyte) {return nil, false}
		defer codec.scratch_close(&work)
		a := codec.scratch_allocator(&work)
		path := codec.open(16 * 1024, a)
		codec.write(&path, "/storage/v1/b/", scope.output.bucket, "/o?prefix=")
		codec.encoded(&path, scope.output.key)
		if token != "" {
			codec.write(&path, "&pageToken=")
			codec.encoded(&path, token)
		}
		target := codec.value(&path) or_return
		page, count := get_json(c, target, scope.limits.list_bytes, a) or_return
		if _, present := codec.member(page, "prefixes"); present {return nil, false}
		if entries, present := codec.member(page, "items"); present {
			if entries.kind != .Array || empty && len(entries.items) != 0 {return nil, false}
			for entry in entries.items {
				name := codec.text(entry, "name") or_return
				bucket := codec.text(entry, "bucket") or_return
				mime := codec.text(entry, "contentType") or_return
				gen := codec.natural(entry, "generation", true) or_return
				size := codec.natural(entry, "size", true) or_return
				if len(items) >= scope.limits.objects || bucket != scope.output.bucket ||
				   !strings.has_prefix(name, directory) || !spec.key_valid(name, false) ||
				   !strings.has_suffix(name, ".json") || mime != "application/json" ||
				   gen == 0 || size == 0 || size > min(scope.limits.object_bytes, ocr.MAX_JSON - total) {return nil, false}
				for known in items {if known.key == name {return nil, false}}
				key, copied := strings.clone(name, allocator)
				if copied != nil {return nil, false}
				if _, append_err := append(&items, Object{key, gen, size}); append_err != nil {return nil, false}
				total += size
			}
		}
		next := codec.cursor(page) or_return
		switch transport.pager_advance(&pager, next, u64(count)) {
		case .Done:
			if !codec.live(c) {return nil, false}
			slice.sort_by(items[:], object_less)
			objects, copy_err := slice.clone(items[:], allocator)
			if copy_err != nil || len(objects) != len(items) {return nil, false}
			return objects, true
		case .More:
			token = strings.clone(next, allocator) or_else ""
			if token == "" {return nil, false}
		case .Cycle, .Limit, .Memory:
			return nil, false
		}
	}
}

shard :: proc(c: ^codec.Connection, scope: Scope, object: Object, a: mem.Allocator) -> (out: transport.Response, ok: bool) {
	if !valid(c, scope) || !strings.has_prefix(object.key, scope.output.key) ||
	   !spec.key_valid(object.key, false) || object.generation == 0 {return {}, false}
	return media(c, scope.output.bucket, object, scope.limits.object_bytes, a)
}
