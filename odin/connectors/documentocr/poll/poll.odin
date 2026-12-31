package documentocr_poll

import "core:mem"
import "core:strings"
import "core:strconv"
import "core:time"
import "../codec"
import "../intent"
import "../result"
import "../spec"
import gcs "../../gcsreader/spec"
import storage "../../gcsreader/reader"
import "../../transport"

Operation :: struct {
	name, id: string,
	state: intent.State,
	metadata, response: codec.Node,
}

decode :: proc(data: string, version: spec.Version, project, location, expected: string, a: mem.Allocator) -> (out: Operation, ok: bool) {
	node := codec.parse(data, a) or_return
	if node.kind != .Object {return {}, false}
	out.name = codec.text(node, "name") or_return
	if expected != "" && out.name != expected {return {}, false}
	pinned := spec.Selection{id = .Operation_Get, version = version, project = project, location = location, operation_id = "sentinel"}
	path := codec.path(pinned, a) or_return
	prefix := path[len(spec.version_text(version))+2:len(path)-len("sentinel")]
	if !strings.has_prefix(out.name, prefix) {return {}, false}
	out.id = out.name[len(prefix):]
	if !spec.segment(out.id) {return {}, false}
	done, has_done := codec.member(node, "done")
	failed, has_error := codec.member(node, "error")
	succeeded, has_response := codec.member(node, "response")
	meta, has_metadata := codec.member(node, "metadata")
	if has_done && done.kind != .Bool || has_metadata && meta.kind != .Object ||
	   !done.flag && (has_error || has_response) || done.flag && has_error == has_response {return {}, false}
	out.state, out.metadata, out.response = .Pending, meta, succeeded
	if done.flag {
		if has_error {
			code := codec.natural(failed, "code") or_return
			if failed.kind != .Object || code == 0 || code > 16 {return {}, false}
			out.state = .Failed
		} else {
			if succeeded.kind != .Object {return {}, false}
			out.state = .Succeeded
		}
	}
	return out, true
}

@(private)
batch_directory :: proc(op: Operation, s: spec.Selection) -> (out: gcs.Location, ok: bool) {
	v := "v1" if s.version == .V1 else "v1beta3"
	meta_type := codec.text(op.metadata, "@type") or_return
	resp_type := codec.text(op.response, "@type") or_return
	base :: "type.googleapis.com/google.cloud.documentai."
	if !strings.has_prefix(meta_type, base) || !strings.has_prefix(resp_type, base) {return {}, false}
	m, r := meta_type[len(base):], resp_type[len(base):]
	if !strings.has_prefix(m, v) || !strings.has_prefix(r, v) ||
	   m[len(v):] != ".BatchProcessMetadata" || r[len(v):] != ".BatchProcessResponse" {return {}, false}
	state := codec.text(op.metadata, "state") or_return
	if state != "SUCCEEDED" {return {}, false}
	items := codec.member(op.metadata, "individualProcessStatuses") or_return
	if items.kind != .Array || len(items.items) != 1 {return {}, false}
	row := items.items[0]
	input := codec.text(row, "inputGcsSource") or_return
	destination := codec.text(row, "outputGcsDestination") or_return
	if input != s.gcs_input {return {}, false}
	if status, found := codec.member(row, "status"); found {
		if status.kind != .Object {return {}, false}
		if _, has := codec.member(status, "code"); has {
			code := codec.natural(status, "code") or_return
			if code != 0 {return {}, false}
		}
	}
	want := gcs.parse(s.gcs_output, true) or_return
	got := gcs.parse(destination, true) or_return
	if got.bucket != want.bucket || !strings.has_prefix(got.key, want.key) {return {}, false}
	return got, true
}

Clock :: struct {
	now: proc(rawptr) -> i64,
	ctx: rawptr,
	intv: time.Duration,
}

Batch_Result :: struct {
	state: intent.State,
	output: string,
}

// Interrupted or unverified terminal polling retains the known operation in
// its pending receipt. Shard text is never exposed through operation metadata.
batch :: proc(reader, gcs_client: ^codec.Connection, s: spec.Selection, operation: string,
              scope: storage.Scope, content, observed: intent.Digest, read_cap, result_cap: u64,
              clock: Clock, allocator: mem.Allocator) -> Batch_Result {
	pending := Batch_Result{state = .Pending}
	if !spec.is_batch(s.id) || reader == nil || gcs_client == nil || clock.now == nil || clock.intv <= 0 ||
	   !codec.host_matches(reader, s.location) || result_cap == 0 || result_cap > spec.MAX_JSON {return pending}
	// Recheck protection before polling. An expired batch can still be
	// inspected in the authenticated local receipt without reading shards.
	now := clock.now(clock.ctx)
	if now <= 0 || now >= scope.protect_until {return pending}
	op_id := operation
	for strings.index_byte(op_id, '/') >= 0 {
		op_id = op_id[strings.index_byte(op_id, '/')+1:]
	}
	path, built := codec.path({id = .Operation_Get, version = s.version, project = s.project, location = s.location, operation_id = op_id}, allocator)
	if !built {return pending}
	for codec.live(reader) && codec.live(gcs_client) && clock.now(clock.ctx) < scope.protect_until {
		work: codec.Scratch
		if !codec.scratch_open(&work, 128*mem.Megabyte) {return pending}
		defer codec.scratch_close(&work)
		a := codec.scratch_allocator(&work)
		r, fault := codec.send(reader, path, "", false, read_cap, a)
		defer transport.response_destroy(&r)
		if fault.code != .None || r.status != 200 || !codec.live(reader) {return pending}
		op, decoded := decode(string(r.body), s.version, s.project, s.location, operation, a)
		if !decoded {return pending}
		switch op.state {
		case .Failed:
			return {state = .Failed}
		case .Succeeded:
			dir, valid := batch_directory(op, s)
			if !valid {return pending}
			facts, protected := storage.input_facts(gcs_client, scope, clock.now(clock.ctx), a)
			if !protected || !intent.equal(intent.Digest(facts.content), content) || !intent.equal(fingerprint(facts, a), observed) {return pending}
			items, listed := storage.list(gcs_client, scope, dir.key, false, a)
			if !listed || len(items) == 0 {return pending}
			shards, err := make([]result.Shard, len(items), a)
			if err != nil {return pending}
			seen: [result.MAX_SHARDS]bool
			for item in items {
				file, read := storage.shard(gcs_client, scope, item, a)
				defer transport.response_destroy(&file)
				if !read {return pending}
				raw, copied := strings.clone(string(file.body), a)
				if copied != nil {return pending}
				root, parsed := codec.parse(raw, a)
				if !parsed {return pending}
				doc, valid_doc := result.parse_document(root, true)
				if !valid_doc || doc.count != u64(len(items)) || doc.index >= doc.count || seen[doc.index] {return pending}
				seen[doc.index] = true
				shards[doc.index] = doc
			}
			again, relisted := storage.list(gcs_client, scope, dir.key, false, a)
			if !relisted || len(again) != len(items) {return pending}
			for item, i in items {if item != again[i] {return pending}}
			final_facts, still_protected := storage.input_facts(gcs_client, scope, clock.now(clock.ctx), a)
			if !still_protected || !intent.equal(intent.Digest(final_facts.content), content) ||
			   !intent.equal(fingerprint(final_facts, a), observed) {return pending}
			text, rendered := result.render(shards, int(result_cap), allocator)
			if !rendered || !codec.clean(reader, text, a) || !codec.clean(gcs_client, text, a) ||
			   !codec.live(reader) || !codec.live(gcs_client) || clock.now(clock.ctx) >= scope.protect_until {return pending}
			return {.Succeeded, text}
		case .Pending:
			left := min(time.tick_diff(time.tick_now(), reader.deadline), time.tick_diff(time.tick_now(), gcs_client.deadline))
			if left <= 0 {return pending}
			until := time.tick_add(time.tick_now(), min(left, clock.intv))
			for time.tick_diff(time.tick_now(), until) > 0 {
				if transport.cancelled(reader.cancel) || transport.cancelled(gcs_client.cancel) {return pending}
				time.sleep(min(50 * time.Millisecond, time.tick_diff(time.tick_now(), until)))
			}
		case .Unknown, .Rejected, .Authentication, .Not_Sent:
			return pending
		}
	}
	return pending
}

fingerprint :: proc(facts: storage.Facts, a: mem.Allocator) -> intent.Digest {
	b := codec.open(4096, a)
	digits: [24]u8
	codec.write(&b, strconv.write_int(digits[:], facts.retention_until, 10), "/")
	codec.write(&b, strconv.write_int(digits[:], facts.retention_effective, 10), "/")
	codec.write(&b, strconv.write_uint(digits[:], facts.retention_period, 10), "/")
	codec.write(&b, strconv.write_uint(digits[:], facts.object.generation, 10), "/")
	codec.write(&b, strconv.write_uint(digits[:], facts.object.size, 10), "/", facts.object.key)
	out, ok := codec.value(&b)
	return intent.sha(out) if ok else {}
}
