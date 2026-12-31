// Offline external consumer of the production social execution seam.
package main

import "core:crypto/cert_store"
import "core:crypto/hash"
import "core:encoding/hex"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:time"
import secret "../../../odin/connectors/secret"
import social "../../../odin/connectors/soceffects"
import transport "../../../odin/connectors/transport"

Case :: struct {
	family: social.Family,
	host, path, payload: string,
	method: social.Method,
}

CASES := [?]Case {
	{.X, "api.x.com", "/2/tweets", `{"text":"synthetic"}`, .POST},
	{.YouTube, "www.googleapis.com", "/upload/youtube/v3/videos?uploadType=resumable", `{"status":{"privacyStatus":"private"}}`, .POST},
	{.Thread, "graph.threads.com", "/v1.0/123/threads_publish", `{"creation_id":"456"}`, .POST},
	{.Instagram, "graph.instagram.com", "/v26.0/123/media_publish", `{"creation_id":"456"}`, .POST},
	{.TikTok_Business, "business-api.tiktok.com", "/open_api/v1.3/campaign/status/update/", `{"advertiser_id":"123","campaign_ids":["456"],"operation_status":"DISABLE"}`, .POST},
	{.Google_Marketing, "googleads.googleapis.com", "/v25/customers/123/googleAds:mutate", `{"partialFailure":false,"validateOnly":false}`, .POST},
	{.Google_Analytics, "analyticsadmin.googleapis.com", "/v1alpha/properties/123", "", .DELETE},
	{.Meta_Marketing, "graph.facebook.com", "/v25.0/act_123/campaigns", `{"status":"PAUSED"}`, .POST},
}

Fixture :: struct {
	row: Case,
	token, sealed_target: secret.Secret,
	cut: string,
	now: i64,
	launch: social.Digest,
	multi: bool,
	upload: bool,
	file: ^social.Checked_File,
}

digest :: proc(value: string) -> social.Digest {
	result: social.Digest
	hash.hash_string_to_buffer(.SHA256, value, result[:])
	return result
}

fail :: proc(what: string) -> ! {
	fmt.eprintln(what)
	os.exit(1)
}

MULTIPART := [?]social.Field{{"Content-Type", "multipart/form-data; boundary=synthetic"}}
RANGE_FIRST := [?]social.Field{{"Content-Range", "bytes 0-8388607/8388612"}}
RANGE_LAST := [?]social.Field{{"Content-Range", "bytes 8388608-8388611/8388612"}}

make_wire :: proc(f: ^Fixture, ordinal: u32) -> social.Wire {
	path, body := f.row.path, f.row.payload
	if ordinal == 2 {path, body = "/second", `{"step":2}`}
	wire := social.Wire{method = f.row.method, authority = f.row.host, target = path, correlation = "456",
		body = transmute([]u8)body, credential = social.Credential{f.row.host, "Authorization", "Bearer ", f.token}}
	if !f.upload {return wire}
	wire.file, wire.body = f.file, nil
	#partial switch f.row.family {
	case .X:
		wire.target = "/2/media/upload"
		wire.region = {offset = 0, length = 4}
		wire.headers = MULTIPART[:]
		wire.prefix = transmute([]u8)string("--synthetic\r\nContent-Disposition: form-data; name=\"media\"\r\n\r\n")
		wire.suffix = transmute([]u8)string("\r\n--synthetic--\r\n")
	case .YouTube:
		wire.method = .PUT
		wire.target = "/upload/youtube/v3/videos"
		wire.sealed_target = f.sealed_target
		if ordinal == 1 {
			wire.region = {offset = 0, length = 8*1024*1024}
			wire.headers = RANGE_FIRST[:]
		} else {
			wire.region = {offset = 8*1024*1024, length = 4}
			wire.headers = RANGE_LAST[:]
		}
	case:
	}
	return wire
}

materialize :: proc(user: rawptr, ordinal: u32, recipe: social.Phase, previous: ^social.Outcome,
                    allocator: mem.Allocator) -> (social.Wire, bool) {
	_ = recipe
	_ = allocator
	if ordinal > 1 && (previous.confirmed != 1 || previous.correlation_len != 3) {return {}, false}
	return make_wire(cast(^Fixture)user, ordinal), true
}

match_reply :: proc(user: rawptr, ordinal: u32, recipe: social.Phase, wire: ^social.Wire,
                    response: ^social.Response, allocator: mem.Allocator) -> social.Receipt {
	f := cast(^Fixture)user
	_ = recipe
	if f.upload && f.row.family == .YouTube && ordinal == 1 {
		value, count := transport.header_counted(response, "Range")
		prefix, acknowledged := social.upload_ack(response.status, value, count, wire.region, 8388612)
		if !acknowledged {return {}}
		return {category = .Complete, correlation = "456", evidence = digest(value), acknowledged = prefix}
	}
	root, result := social.decode_json(string(response.body), social.json_bounds(4*1024), allocator)
	if result != .Valid || response.status != 200 {return {}}
	id, has_id := social.json_member(root, "id")
	if !has_id || id.text != "456" {return {}}
	changed, has_value := social.json_member(root, "changed")
	if !has_value || !changed.flag {return {}}
	result_receipt := social.Receipt{category = .Complete, correlation = id.text, evidence = digest(string(response.body))}
	if f.upload {
		if f.row.family == .YouTube {
			private, has_visibility := social.json_member(root, "private")
			if !has_visibility || !private.flag {return {}}
		}
		result_receipt.acknowledged = wire.region.offset + wire.region.length
	}
	return result_receipt
}

match_status :: proc(user: rawptr, original: ^social.Outcome, response: ^social.Response,
                     allocator: mem.Allocator) -> (social.Verified_Verdict, social.Receipt) {
	_ = user
	_ = original
	body := string(response.body)
	_, parsed := social.decode_json(body, social.json_bounds(4096), allocator)
	if response.status == 200 && parsed == .Valid && body == `{"id":"456","verdict":"no-effect"}` {
		return .No_Effect, {correlation = "456", evidence = digest(body)}
	}
	return .Pending, {}
}

build_page :: proc(user: rawptr, cursor: string, allocator: mem.Allocator) -> (social.Wire, bool) {
	_ = allocator
	fixture := cast(^Fixture)user
	path := "/items"
	if cursor == "again" {path = "/items?cursor=again"}
	if cursor != "" && cursor != "again" {return {}, false}
	return {method = .GET, authority = fixture.row.host, target = path,
		credential = social.Credential{fixture.row.host, "Authorization", "Bearer ", fixture.token}}, true
}

decode_page :: proc(user: rawptr, response: ^social.Response, allocator: mem.Allocator) -> (social.Page, bool) {
	_ = user
	root, parsed := social.decode_json(string(response.body), social.json_bounds(4096), allocator)
	if parsed != .Valid {return {}, false}
	next, has_next := social.json_member(root, "next")
	return {next = next.text, items = 1}, has_next
}

authorize :: proc(user: rawptr, request: social.Authorization) -> bool {
	f := cast(^Fixture)user
	if request.access.family != f.row.family || request.access.operation != 1 ||
	   request.access.owner != digest("fixture-owner") || request.access.rights != digest("fixture-rights") ||
	   request.access.generation != digest("fixture-generation") {return false}
	if f.cut == "wrong-role" || (request.point == .Before_Send && f.cut == "revoke") {return false}
	return request.http_authority == "" || request.http_authority == f.row.host
}

fault :: proc(user: rawptr, at: social.Fault, ordinal: u32) -> bool {
	f := cast(^Fixture)user
	return !((f.cut == "after-consume" && at == .After_Consume) ||
		(f.cut == "wire-cut" && at == .Before_Wire) ||
		(f.cut == "lost" && at == .After_Wire && ordinal == 1) ||
		(f.cut == "second-cut" && at == .After_Phase_Claim && ordinal == 2) ||
		(f.cut == "receipt" && at == .After_Receipt && ordinal == 1))
}

copy_id :: proc(out: []u8, text: string) {
	decoded, err := hex.decode(transmute([]u8)text, context.allocator)
	if err != nil {fail("bad hex fixture operand")}
	defer delete(decoded)
	if len(decoded) != len(out) {fail("wrong hex fixture length")}
	copy(out, decoded)
}

main :: proc() {
	// All inputs come from probe.py. A closed resolver prevents any live DNS
	// if a family fixture attempts to connect to an unexpected endpoint.
	if len(os.args) != 11 {fail("expected ten fixture arguments")}
	n, parsed := strconv.parse_int(os.args[5])
	if !parsed || n < 1 || n > len(CASES) {fail("bad family ordinal")}
	row := CASES[n-1]
	if os.args[6] == "changed" {row.payload = `{"edit":"one byte of intent"}`}
	port, valid := strconv.parse_int(os.args[4])
	if !valid || port <= 0 || port > 65535 {fail("bad fixture port")}
	mode := os.args[1]
	path, path_error := strings.clone_to_cstring(os.args[2], context.allocator)
	if path_error != nil {fail("copy private store location")}
	defer delete(path)
	dir := posix.open(path, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if dir < 0 {fail("open private store")}
	defer if posix.close(dir) != .OK {fail("close private store")}
	ca, err := os.read_entire_file(os.args[3], context.allocator)
	if err != nil {fail("read fixture CA")}
	defer delete(ca)
	roots: cert_store.Store
	cert_store.init(&roots)
	defer cert_store.destroy(&roots)
	if cert_store.append_pem(&roots, ca) != nil {fail("parse fixture CA")}
	grants := [1]transport.Test_Grant{{host = row.host, address = {127, 0, 0, 1}, port = u16(port)}}
	setup := transport.Test_Setup{grants = grants[:], roots = &roots,
		resolve = proc(_: rawptr, _: string, _: []transport.Address) -> int {return 0}}
	token, token_ok := secret.make_secret("synthetic-token")
	if !token_ok {fail("construct fixture credential")}
	defer secret.destroy(&token)
	target, target_ok := secret.make_secret("/upload/youtube/v3/videos?upload_id=synthetic")
	if !target_ok {fail("construct protected fixture target")}
	defer secret.destroy(&target)
	now: i64 = 1000
	if os.args[6] == "expired" {now += social.APPROVAL_SECONDS}
	if os.args[6] == "rollback" {now -= 1}
	fixture := Fixture{row = row, token = token, sealed_target = target, cut = os.args[6], now = now,
		multi = os.args[10] == "multi" || (os.args[10] == "upload" && row.family == .YouTube),
		upload = os.args[10] == "upload"}
	key := digest("private fixture key")
	ctx := social.Context{user = &fixture, dir = dir, key = &key, test_transport = &setup,
		deadline = time.tick_add(time.tick_now(), 10*time.Second), authorize = authorize, fault = fault,
		live = proc(_: rawptr) -> bool {return true},
		wall_seconds = proc(user: rawptr) -> i64 {return (cast(^Fixture)user).now}}
	// This hook exercises the Meta entry point in isolation. The Meta family
	// owns its real broker and must verify CAS recovery in its own tests.
	ctx.anchor = proc(user: rawptr, at: social.Anchor_Point, id: social.Intent_ID, ordinal: u32,
	                  plan, evidence: social.Digest) -> bool {
		f := cast(^Fixture)user
		if id == {} || plan == {} || evidence == {} || (at == .Claim && ordinal == 0) {
			return false
		}
		return f.cut != "no-broker"
	}
	access := social.Access{row.family, 1, digest("fixture-owner"), digest("fixture-rights"), digest("fixture-generation")}
	checked: social.Checked_File
	defer if !social.file_close(&checked) {fail("close synthetic input")}
	refs: [1]social.File_Ref
	pinned := [1]^social.Checked_File{&checked}
	files_count := 0
	if fixture.upload && (mode == "issue" || mode == "apply") {
		ref, category := social.file_preview(&ctx, access, dir, "media", 16*1024*1024, context.allocator)
		if category != .Complete {
			fmt.println("2 Denied 0 0 false")
			return
		}
		if social.file_pin(&ctx, access, dir, ref, 16*1024*1024, &checked, context.allocator) != .Complete {
			fail("pin synthetic input")
		}
		fixture.file = &checked
		refs[0] = ref
		files_count = 1
	}
	phases: [2]social.Phase
	width := 1 if !fixture.multi else 2
	for i in 0 ..< (width if mode == "issue" || mode == "apply" else 0) {
		wire := make_wire(&fixture, u32(i + 1))
		commitment, good := social.wire_digest(&wire)
		if !good {fail("construct wire")}
		phases[i] = {mode = .Exact, wire = commitment, reply = digest("match exact fixture reply")}
	}
	plan := social.Plan{access = access, resource = digest("family-resource:456"),
		action = digest("single synthetic action"), operands = digest("typed fixture operands"),
		phases = phases[:width], files = refs[:files_count], pinned = pinned[:files_count], user = &fixture, materialize = materialize, match = match_reply}
	if os.args[9] != "-" {copy_id(plan.previous[:], os.args[9])}
	switch mode {
	case "issue":
		approval, category := social.issue(&ctx, &plan)
		if category != .Complete {fail("issue refused")}
		buffer: [256]u8
		count, rendered := social.render_approval(buffer[:], approval)
		if !rendered {fail("render private approval")}
		fmt.print(string(buffer[:count]))
	case "apply", "status", "reconcile":
		approval := social.Approval{issued = 1000, expires = 1000 + social.APPROVAL_SECONDS}
		copy_id(approval.id[:], os.args[7])
		code: int
		result: social.Outcome
		switch mode {
		case "apply":
			copy_id(approval.confirm[:], os.args[8])
			short: [1]u8
			output: []u8
			if fixture.cut == "output" {output = short[:]}
			code, result = social.execute(&ctx, &plan, approval, fixture.launch, output, context.allocator)
		case "status":
			code, result = social.status(&ctx, access, approval.id, nil, context.allocator)
		case:
			wire := social.Wire{method = .GET, authority = row.host, target = "/verify", correlation = "456",
				credential = social.Credential{row.host, "Authorization", "Bearer ", token}}
			code, result = social.reconcile(&ctx, access, approval.id, &wire, match_status, nil, context.allocator)
		}
		fmt.printf("%d %v %d %d %v\n", code, result.category, result.phase, result.confirmed, result.durable)
	case "stream":
		wire := social.Wire{method = .GET, authority = row.host, target = "/stream",
			credential = social.Credential{row.host, "Authorization", "Bearer ", token}}
		seen := 0
		count, why := social.read_frames(&ctx, access, &wire, 64, 2, &seen,
			proc(user: rawptr, frame: []u8) -> bool {
				n := cast(^int)user
				expected := [2]string{`{"text":"é"}`, `{"text":"two"}`}
				if n^ >= len(expected) || string(frame) != expected[n^] {return false}
				n^ += 1
				return true
			}, context.allocator)
		fmt.printf("%v %d %d\n", why, count, seen)
	case "read":
		result, count := social.read_pages(&ctx, access, "", {pages = 2, bytes = 8192, cursor_bytes = 4096}, build_page, decode_page, context.allocator)
		fmt.printf("%v %d %d\n", result.category, result.confirmed, count)
	case: fail("bad fixture mode")
	}
}
