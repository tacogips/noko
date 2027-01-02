package main

import "core:crypto/cert_store"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:time"
import secret "../../../odin/connectors/secret"
import soc "../../../odin/connectors/soceffects"
import transport "../../../odin/connectors/transport"
import x "../../../odin/connectors/x"
import spec "../../../odin/connectors/x/spec"

Fixture :: struct {
	root: string,
	dir: posix.FD,
	token: secret.Secret,
	source: string,
	rel, extra_source, extra_rel: string,
	stop: bool,
	file_read: bool,
	key: soc.Digest,
	ctx: soc.Context,
	requests: int,
	authorized_files: int,
}

check :: proc(ok: bool, why: string, loc := #caller_location) {
	if ok {return}
	fmt.eprintln(loc, why)
	os.exit(1)
}

bind :: proc(id: u16, request: u64) -> x.Media_Binding {
	return {{.X, id, {0 = 17}, {0 = 19}, {0 = 23}}, request}
}

authorize :: proc(user: rawptr, request: soc.Authorization) -> bool {
	f := cast(^Fixture)user
	if request.access.family != .X || request.access.owner != (soc.Digest{0 = 17}) {return false}
	if request.file_path != "" {
		if !f.file_read {return false}
		if request.file_path == f.source || request.file_path == f.extra_source {f.authorized_files += 1; return true}
		if request.file_path != f.rel && request.file_path != f.extra_rel {return false}
	}
	if request.http_authority == "" {return true}
	return request.http_authority == "api.x.com" && request.method == .POST &&
	       (request.http_target == "/2/media/upload/71/append" || request.http_target == "/2/media/upload")
}

credential :: proc(user: rawptr, phase: x.Media_Phase, wire: soc.Wire,
                   _: mem.Allocator) -> (secret.Secret, bool) {
	f := cast(^Fixture)user
	f.requests += 1
	return f.token, phase.access.operation == phase.right.id && phase.authority == wire.authority &&
		(wire.authority == "api.x.com" || wire.authority == x.MEDIA_UPLOAD_AUTHORITY)
}

cut :: proc(user: rawptr, point: soc.Fault, _: u32) -> bool {
	return !(cast(^Fixture)user).stop || point != .Before_Wire
}

fixture_init :: proc(f: ^Fixture, a: mem.Allocator) {
	tmp, found := os.lookup_env_alloc("TMPDIR", a)
	check(found && len(tmp) > 0 && tmp[0] == '/', "use a private TMPDIR")
	err: os.Error
	f.root, err = os.make_directory_temp(tmp, "xmedia-*", a)
	check(err == nil, "create fixture directory")
	name, allocated := strings.clone_to_cstring(f.root, a)
	check(allocated == nil, "copy fixture directory name")
	f.dir = posix.open(name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	check(f.dir >= 0, "open fixture directory")
	created: bool
	f.token, created = secret.make_secret("synthetic-media-fixture")
	check(created, "allocate synthetic credential")
	f.file_read, f.key = true, {0 = 81}
	f.ctx = {user = f, dir = f.dir, key = &f.key, deadline = time.tick_add(time.tick_now(), 30*time.Second),
		live = proc(_: rawptr) -> bool {return true}, authorize = authorize, fault = cut,
		wall_seconds = proc(_: rawptr) -> i64 {return 1000}}
}

fixture_close :: proc(f: ^Fixture) {
	secret.destroy(&f.token)
	check(posix.close(f.dir) == .OK, "close fixture root")
	check(os.remove_all(f.root) == nil, "remove fixture directory")
}

write_file :: proc(f: ^Fixture, name: string, data: []u8, a: mem.Allocator) -> string {
	leaf, copied := strings.clone_to_cstring(name, a)
	check(copied == nil, "copy fixture leaf")
	fd := posix.openat(f.dir, leaf, {.WRONLY, .CREAT, .TRUNC, .NOFOLLOW, .CLOEXEC}, {.IRUSR, .IWUSR})
	check(fd >= 0, "open fixture file")
	at := 0
	for at < len(data) {
		count := posix.write(fd, raw_data(data[at:]), uint(len(data))-uint(at))
		if count < 0 && posix.errno() == .EINTR {continue}
		check(count > 0, "write file")
		at += count
	}
	check(posix.close(fd) == .OK, "close fixture file")
	path, joined := strings.concatenate({f.root, "/", name}, a)
	check(joined == nil, "copy absolute file name")
	return path
}

standalone :: proc(f: ^Fixture, rights: x.File_Rights, id: spec.ID, raw: string, a: mem.Allocator) -> x.Command {
	binding := bind(u16(id), spec.MAX_FILE_BYTES+128*1024)
	ref, described := x.media_describe_file(&f.ctx, binding.access, rights, f.source, spec.MAX_FILE_BYTES, a)
	check(described == .Complete, "describe authorized file")
	args, attachments, decoded := x.media_decode_arguments(id, raw, {ref}, a)
	selection, selectable := x.decode_selection("ok,id,mediaKey,payload" if id == .upload_media else "id,ok,payload")
	check(decoded && selectable && attachments == nil, "decode standalone operands")
	return {verb = .Plan, id = id, account = "writer", primary = spec.operation_right(id), origin = .X, credential = .Bearer,
		operands = {id = id, args = args, select_fields = selection, timeout_ms = 30000},
		read_grants = rights.read}
}

standalone_arguments :: proc(path, suffix: string, a: mem.Allocator) -> string {
	raw, err := strings.concatenate({"{\"filePath\":\"", path, "\",", suffix, "}"}, a)
	check(err == nil, "encode fixture arguments")
	return raw
}

partition :: proc() {
	for legacy in ([?]bool{false, true}) {
		chunk := x.media_chunk(legacy)
		for total in ([?]u64{1, chunk-1, chunk, chunk+1, chunk+97, 5_000_000, 15_000_000, 512_000_000}) {
			at: u64
			for segment := u64(0); ; segment += 1 {
				region, valid := x.media_region(total, segment, legacy)
				if !valid {break}
				check(region.offset == at && region.length == min(total-at, chunk), "exact contiguous region")
				at += region.length
				ack, ok := x.media_acknowledge(total, 512_000_000-total, region, at, true, legacy)
				check(ok && ack == 512_000_000-total+at, "exact cumulative acknowledgment")
				_, early := x.media_acknowledge(total, 0, region, at-1, true, legacy)
				check(!early, "reject false acknowledgment")
			}
			check(at == total, "exact final remainder")
		}
		for size in ([?]u64{0, 512_000_001, max(u64)}) {
			_, ok := x.media_region(size, max(u64), legacy)
			check(!ok, "reject out-of-bounds")
		}
	}
}

standalone_journal :: proc(f: ^Fixture, a: mem.Allocator) {
	f.stop, f.rel = true, "input.png"
	f.source = write_file(f, f.rel, transmute([]u8)string("synthetic-upload"), a)
	rights := x.File_Rights{read = {f.source}, roots = {{f.root, f.dir}}}
	options := x.Media_Options{main = bind(73, spec.MAX_FILE_BYTES+128*1024), files = rights,
		actor = "9", user = f, credential = credential, limits = transport.default_limits()}
	raw := standalone_arguments(f.source, "\"mediaId\":\"71\",\"segmentIndex\":9223372036854775807", a)
	cmd := standalone(f, rights, .append_media_upload, raw, a)
	state: x.Media_Operation
	defer check(x.media_close(&state), "close final fixture snapshots")
	plan, prepared := x.media_prepare(&state, &f.ctx, cmd, options, {}, {}, a)
	check(prepared == .Complete && len(plan.phases) == 1 && plan.phases[0].mode == .Exact, "prepare standalone segment")
	first, issued := soc.issue(&f.ctx, &plan)
	check(issued == .Complete, "issue actual approval")
	empty: soc.Outcome
	wire, materialized := plan.materialize(plan.user, 1, plan.phases[0], &empty, a)
	check(materialized && wire.authority == "api.x.com" && wire.target == "/2/media/upload/71/append" &&
	      wire.region == (soc.Region{0, 16}) && strings.contains(string(wire.prefix), "\r\n9223372036854775807\r\n") &&
	      strings.contains(string(wire.prefix), "filename=\"input.png\"\r\nContent-Type: image/png\r\n"),
	      "exact standalone framing")
	f.requests = 0
	f.file_read = false
	_, denied := soc.execute(&f.ctx, &plan, first, {}, nil, a)
	check(denied.category == .Unsent && f.requests == 0, "denied file blocks consumption and materialization")
	f.file_read = true
	_, cut_result := soc.execute(&f.ctx, &plan, first, {}, nil, a)
	check(cut_result.category == .Unknown && cut_result.confirmed == 0 && f.requests == 1, "actual claim then stop before send")
	_, reopened := soc.status(&f.ctx, plan.access, first.id, nil, a)
	check(reopened.category == .Unknown && reopened.phase == 1 && reopened.confirmed == 0, "reopen physical claim")
	_, reapplied := soc.execute(&f.ctx, &plan, first, {}, nil, a)
	check(reapplied.category == .Unknown && f.requests == 1, "consumed approval cannot reissue wire")
	action := plan.action
	check(x.media_close(&state), "release plan and pins before replacement")
	f.source = write_file(f, f.rel, transmute([]u8)string("changed-file"), a)
	_, stale := x.media_prepare(&state, &f.ctx, cmd, options, {}, {}, a)
	check(stale == .Unsent && f.requests == 1, "changed file refuses stale digest before consumption")
	cmd = standalone(f, rights, .append_media_upload, raw, a)
	cmd.operands.correlation = "second-approval"
	plan, prepared = x.media_prepare(&state, &f.ctx, cmd, options, {}, {}, a)
	check(prepared == .Complete && plan.action == action, "append fence excludes changed bytes and caller correlation")
	second, issued_again := soc.issue(&f.ctx, &plan)
	check(issued_again == .Complete && second.id != first.id, "issue a distinct approval for contender")
	_, fenced := soc.execute(&f.ctx, &plan, second, {}, nil, a)
	check(fenced.category == .Unknown && f.requests == 1, "distinct approval cannot claim duplicate append")
	check(f.authorized_files >= 4, "pin used absolute file-right authorization")
}

peer_upload :: proc(f: ^Fixture, a: mem.Allocator) {
	check(len(os.args) == 4, "expected peer CA path and port")
	pem, err := os.read_entire_file(os.args[2], a)
	check(err == nil, "read private fixture root")
	roots: cert_store.Store
	cert_store.init(&roots)
	defer cert_store.destroy(&roots)
	check(cert_store.append_pem(&roots, pem) == nil, "load fixture CA")
	port, parsed := strconv.parse_u64(os.args[3], 10)
	check(parsed && port > 0 && port <= u64(max(u16)), "parse fixture port")
	grants := [1]transport.Test_Grant{{host = "api.x.com", address = {127, 0, 0, 1}, port = u16(port)}}
	setup := transport.Test_Setup{grants = grants[:], roots = &roots,
		resolve = proc(_: rawptr, _: string, _: []transport.Address) -> int {return 0}}
	f.ctx.test_transport = &setup
	defer f.ctx.test_transport = nil
	f.rel = "wire.png"
	f.source = write_file(f, f.rel, transmute([]u8)string("synthetic-upload"), a)
	rights := x.File_Rights{read = {f.source}, roots = {{f.root, f.dir}}}
	raw := standalone_arguments(f.source, "\"mediaCategory\":\"tweet_image\",\"mediaType\":\"image/png\",\"shared\":false,\"additionalOwners\":[]", a)
	cmd := standalone(f, rights, .upload_media, raw, a)
	options := x.Media_Options{main = bind(72, spec.MAX_FILE_BYTES+128*1024), files = rights,
		actor = "9", user = f, credential = credential, limits = transport.default_limits()}
	state: x.Media_Operation
	defer check(x.media_close(&state), "close peer fixture snapshots")
	plan, prepared := x.media_prepare(&state, &f.ctx, cmd, options, {}, {}, a)
	check(prepared == .Complete, "prepare peer upload")
	approval, issued := soc.issue(&f.ctx, &plan)
	check(issued == .Complete, "issue peer upload approval")
	_, result := soc.execute(&f.ctx, &plan, approval, {}, nil, a)
	check(result.category == .Complete && result.durable && result.confirmed == 1 &&
	      result.acknowledged == 16 && f.requests == 1, "one acknowledged physical upload")
	check(x.media_projected(&state) == "{\"ok\":true,\"id\":\"71\",\"mediaKey\":\"3_71\",\"payload\":{\"data\":{\"id\":\"71\",\"media_key\":\"3_71\"}}}",
	      "project checked native and provider payload fields")
	_, reopened := soc.execute(&f.ctx, &plan, approval, {}, nil, a)
	check(reopened.category == .Complete && f.requests == 1, "reopen via actual journal without another request")
}

main :: proc() {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	f: Fixture
	fixture_init(&f, a)
	defer fixture_close(&f)
	if len(os.args) > 1 && os.args[1] == "peer" {
		peer_upload(&f, a)
		return
	}
	partition()
	standalone_journal(&f, a)
	chat_segment(&f, a)
	attached_recipes(&f, a)
	dm_recipes(&f, a)
}

chat_segment :: proc(f: ^Fixture, a: mem.Allocator) {
	f.rel = "chat.part"
	f.source = write_file(f, f.rel, {0, 1, 2}, a)
	rights := x.File_Rights{read = {f.source}, roots = {{f.root, f.dir}}}
	raw := standalone_arguments(f.source,
		"\"id\":\"71\",\"conversationId\":\"9-42\",\"mediaHashKey\":\"synthetic-hash\",\"segmentIndex\":3", a)
	cmd := standalone(f, rights, .append_chat_media_upload, raw, a)
	options := x.Media_Options{main = bind(74, 64*1024), files = rights,
		actor = "9", user = f, credential = credential, limits = transport.default_limits()}
	state: x.Media_Operation
	defer check(x.media_close(&state), "close chat snapshot")
	failed, allocation := x.media_prepare(&state, &f.ctx, cmd, options, {}, {}, mem.nil_allocator())
	check(allocation != .Complete && failed.phases == nil, "constructor failure publishes no plan")
	plan, prepared := x.media_prepare(&state, &f.ctx, cmd, options, {}, {}, a)
	check(prepared == .Complete && len(plan.phases) == 1, "chat allocates after rolled back admission")
	wire, ok := plan.materialize(plan.user, 1, plan.phases[0], &soc.Outcome{}, a)
	framing := string(wire.prefix)
	first := strings.index(framing, "name=\"conversation_id\"")
	hash := strings.index(framing, "name=\"media_hash_key\"")
	index := strings.index(framing, "name=\"segment_index\"")
	file := strings.index(framing, "name=\"media\"")
	check(ok && wire.target == "/2/chat/media/upload/71/append" &&
	      first >= 0 && first < hash && hash < index && index < file, "chat wire field ordering")
	for body in ([?]string{
		"{\"data\":{\"id\":\"72\"}}",
		"{\"data\":{\"id\":\"71\",\"media_hash_key\":\"synthetic-hash\"}}",
		"{\"data\":{\"id\":\"71\",\"segment_index\":2}}",
		"{\"data\":{\"id\":\"71\"},\"echo\":\"synthetic-media-fixture\"}",
	}) {
		reply := soc.Response{status = 200, body = transmute([]u8)body}
		matched := plan.match(plan.user, 1, plan.phases[0], &wire, &reply, a)
		check(matched.category == .Invalid && x.media_projected(&state) == "", "refuse mismatches and protected echoes")
	}
	reply := soc.Response{status = 204}
	matched := plan.match(plan.user, 1, plan.phases[0], &wire, &reply, a)
	check(matched.category == .Complete && matched.acknowledged == 3 &&
	      x.media_projected(&state) == "{\"ok\":true,\"payload\":{}}", "empty response exposes no invented native ID")
}
