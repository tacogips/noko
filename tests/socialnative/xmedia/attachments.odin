package main

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import sa "../../../odin/connectors/socialauth"
import soc "../../../odin/connectors/soceffects"
import transport "../../../odin/connectors/transport"
import x "../../../odin/connectors/x"
import spec "../../../odin/connectors/x/spec"

publish :: proc(o: spec.Operands, authority, actor: string, ids: []string, a: mem.Allocator) -> (soc.Wire, bool) {
	if actor != "9" || len(ids) != 2 || ids[0] == ids[1] {return {}, false}
	body, err := strings.concatenate({"{\"text\":\"fixture\",\"media\":{\"media_ids\":[\"",
		ids[0], "\",\"", ids[1], "\"]}}"}, a)
	return {method = .POST, authority = authority, target = "/2/tweets", body = transmute([]u8)body,
		headers = x.JSON_HEADERS[:]}, err == nil && o.id == .create_post
}

match_publish :: proc(_: spec.Operands, reply: ^soc.Response, _: mem.Allocator) -> (soc.Receipt, string) {
	if reply.status == 201 && string(reply.body) == "{\"data\":{\"id\":\"99\",\"text\":\"fixture\"}}" {
		return {category = .Complete, correlation = "99", evidence = {0 = 9}}, "{\"id\":\"99\",\"text\":\"fixture\"}"
	}
	return {}, ""
}

result :: proc(ordinal: u32, receipt: soc.Receipt) -> soc.Outcome {
	outcome := soc.Outcome{category = receipt.category, intent = {0 = 99}, phase = ordinal,
		confirmed = ordinal, durable = true, evidence = receipt.evidence, acknowledged = receipt.acknowledged}
	outcome.correlation_len = u16(copy(outcome.correlation[:], receipt.correlation))
	if receipt.category != .Complete {outcome.confirmed -= 1}
	return outcome
}

attachment_rights :: proc(o: ^spec.Operands, bindings: ^[spec.MAX_RELATED_RIGHTS]x.Media_Binding,
                          grants: ^[spec.MAX_RELATED_RIGHTS]x.Related_Right) -> int {
	needs, known := spec.rights_for(o)
	check(known && needs.count == 6, "all attachment and metadata rights")
	for right, i in needs.related[:needs.count] {
		bindings[i] = bind(right.id, 6*1024*1024)
		grants[i] = {right, "reader" if right == spec.secondary_right(.Media_Status) else "writer"}
	}
	return int(needs.count)
}

attached_recipes :: proc(f: ^Fixture, a: mem.Allocator) {
	for legacy in ([?]bool{false, true}) {
		test_attachment_plan(f, legacy, a)
	}
}

test_attachment_plan :: proc(f: ^Fixture, legacy: bool, a: mem.Allocator) {
	state: x.Media_Operation
	defer check(x.media_close(&state), "close attachment snapshots")
	chunk := x.media_chunk(legacy)
	bytes, allocated := make([]u8, int(chunk+97), a)
	check(allocated == nil, "allocate fixture bytes")
	for &byte, i in bytes {byte = u8(i % 251)}
	first := write_file(f, "first.png", bytes, a)
	second := write_file(f, "second.webp", {3}, a)
	raw := fmt.aprintf("{{\"text\":\"fixture\",\"attachments\":[{{\"kind\":\"image\",\"filePath\":\"%s\"}},{{\"kind\":\"image\",\"filePath\":\"%s\",\"altText\":\"Blue\"}}]}}",
		first, second, allocator = a)
	paths, count, decoded := x.media_input_paths(.create_post, raw, {first, second}, a)
	check(decoded && count == 2 && paths[0].limit == 5_000_000 && paths[1].path == second, "ordered media paths")
	_, _, swapped := x.media_input_paths(.create_post, raw, {second, first}, a)
	check(!swapped, "reject competing input order")
	rights := x.File_Rights{read = {first, second}, roots = {{f.root, f.dir}}}
	main := bind(18, 1024*1024)
	f.source, f.rel = first, "first.png"
	ref1, got1 := x.media_describe_file(&f.ctx, main.access, rights, first, paths[0].limit, a)
	f.source, f.rel = second, "second.webp"
	ref2, got2 := x.media_describe_file(&f.ctx, main.access, rights, second, paths[1].limit, a)
	check(got1 == .Complete && got2 == .Complete, "describe both anchored files")
	args, attachments, parsed := x.media_decode_arguments(.create_post, raw, {ref1, ref2}, a)
	check(parsed && len(attachments) == 2, "decode ordered file references")
	sel, _ := x.decode_selection("id,text")
	o := spec.Operands{id = .create_post, args = args, attachments = attachments, select_fields = sel, timeout_ms = 30000}
	bindings: [spec.MAX_RELATED_RIGHTS]x.Media_Binding
	grants: [spec.MAX_RELATED_RIGHTS]x.Related_Right
	n := attachment_rights(&o, &bindings, &grants)
	kind := sa.Credential_Kind.OAuth1 if legacy else sa.Credential_Kind.Bearer
	cmd := x.Command{verb = .Plan, id = o.id, account = "writer", reader_account = "reader", origin = .X,
		credential = kind, operands = o, primary = spec.operation_right(o.id), related = grants[:n], read_grants = rights.read}
	options := x.Media_Options{main = main, related = bindings[:n], files = rights, actor = "9",
		user = f, limits = transport.default_limits(), credential = credential, publish = publish, match_publish = match_publish}
	// Physical hard links are refused at the anchored file seam.
	check(posix.linkat(f.dir, "first.png", f.dir, "alias.png", {}) == .OK, "add hard-link fixture")
	f.source, f.rel = first, "first.png"
	_, aliased := x.media_describe_file(&f.ctx, main.access, rights, first, paths[0].limit, a)
	check(aliased == .Unsent, "reject aliased inode")
	check(posix.unlinkat(f.dir, "alias.png", {}) == .OK, "remove hard-link fixture")
	// Removing a hard link changes ctime but not the content reference.
	plan, denied := x.media_prepare(&state, &f.ctx, cmd, options, {}, {}, a)
	check(denied == .Unsent && plan.phases == nil, "deny second file lacking a verified exact read")
	// This fixture grants each bound path by exact spelling.
	f.source, f.rel = first, "first.png"
	f.extra_source, f.extra_rel = second, "second.webp"
	defer f.extra_source, f.extra_rel = "", ""
	prepared: soc.Category
	plan, prepared = x.media_prepare(&state, &f.ctx, cmd, options, {}, {}, a)
	check(prepared == .Complete && len(plan.phases) == 9 && plan.materialize == nil, "prepare ordered nine-phase plan")
	_, old_engine := soc.issue(&f.ctx, &plan)
	check(old_engine == .Invalid, "attached plans require authenticated-prefix execution")
	prefix: [8]soc.Outcome
	total := chunk + 98
	for i in 0..<9 {
		ordinal := u32(i+1)
		row, described := x.media_phase(&state, ordinal)
		wire, built := x.media_materialize_prefix(&state, ordinal, plan.phases[i], prefix[:i], a)
		check(described && built, "materialize public phase from ordered fixture receipts")
		host := x.MEDIA_UPLOAD_AUTHORITY if legacy else "api.x.com"
		check(wire.authority == ("api.x.com" if row.kind == .Publish else host), "restrict upload authority")
		reply := soc.Response{status = 204}
		switch row.kind {
		case .Initialize:
			id := "71" if i == 0 else "72"
			field := "media_id_string" if legacy else "media_id"
			text := fmt.aprintf("{{\"%s\":\"%s\"}}", field, id, allocator = a)
			reply = {status = 200, body = transmute([]u8)text}
			expected := x.MEDIA_LEGACY_UPLOAD_PATH if legacy else "/2/media/upload/initialize"
			check(wire.target == expected, "exact initialize target")
		case .Append:
			verified := chunk if i == 1 else (97 if i == 2 else 1)
			check(wire.region.length == u64(verified) && row.segment == (1 if i == 2 else 0) &&
			      strings.contains(string(wire.prefix), "filename=\"media\""), "exact append region and index")
		case .Finalize:
			check(wire.file == nil, "finalize is bodyless V2 or a legacy form")
			if i == 3 {
				reply = {status = 200, body = transmute([]u8)string("{\"processing_info\":{\"state\":\"pending\",\"check_after_secs\":6}}")}
				pending := plan.match(plan.user, ordinal, plan.phases[i], &wire, &reply, a)
				check(pending.category == .Pending && pending.acknowledged == chunk+97, "pending keeps durable bytes")
				prefix[i] = poll(&state, &f.ctx, ordinal, result(ordinal, pending), f, legacy, a)
				continue
			}
		case .Metadata:
			check(strings.contains(string(wire.body), "\"text\":\"Blue\""), "optional metadata after verified finalize")
		case .Publish:
			check(row.before == total && string(wire.body) == "{\"text\":\"fixture\",\"media\":{\"media_ids\":[\"71\",\"72\"]}}",
				"verified ordered IDs reach writer body")
			reply = {status = 201, body = transmute([]u8)string("{\"data\":{\"id\":\"99\",\"text\":\"fixture\"}}")}
		case .Standalone, .Invalid, .Status:
			check(false, "unexpected attachment phase")
		}
		receipt := plan.match(plan.user, ordinal, plan.phases[i], &wire, &reply, a)
		check(receipt.category == .Complete && receipt.acknowledged == row.after, "checked phase progress")
		if i < len(prefix) {prefix[i] = result(ordinal, receipt)}
	}
	prefix[2].correlation[1] = '2'
	_, forged := x.media_materialize_prefix(&state, 9, plan.phases[8], prefix[:], a)
	check(!forged, "reject contradictory predecessor ID even with unchanged byte prefix")
	check(x.media_projected(&state) == "{\"id\":\"99\",\"text\":\"fixture\"}", "stage writer projection")
	check(x.media_poll_delay(true, 6) == 6 && x.media_poll_delay(false, 6) == 5, "separate DM and post processing ceilings")
}

poll :: proc(state: ^x.Media_Operation, ctx: ^soc.Context, ordinal: u32, input: soc.Outcome,
             f: ^Fixture, legacy: bool, a: mem.Allocator) -> soc.Outcome {
	original := input
	recipe, found := x.media_status_recipe(state, ordinal)
	check(found, "derive separate status right")
	wire, built := x.media_status_wire(recipe, &original, f, credential, a)
	check(built && wire.method == .GET && wire.target ==
	      ("/1.1/media/upload.json?command=STATUS&media_id=71" if legacy else "/2/media/upload?media_id=71"),
	      "read only verified upload ID")
	short := ctx^
	short.deadline = {}
	check(!x.media_poll_wait(&short, false, {.Waiting, 1}), "deadline blocks processing read")
	for body in ([?]string{
		"{\"media_id\":\"72\",\"processing_info\":{\"state\":\"succeeded\"}}",
		"{\"media_id\":\"71\"}",
		"{\"media_id\":\"71\",\"processing_info\":{\"state\":\"pending\"},\"data\":{\"processing_info\":{\"state\":\"in_progress\"}}}",
	}) {
		reply := soc.Response{status = 200, body = transmute([]u8)body}
		verdict, receipt, _ := x.media_status_match(recipe, &original, &reply, a)
		check(verdict == .Invalid && receipt.evidence == {}, "refuse mismatch, missing evidence and contradictions")
	}
	reply := soc.Response{status = 200, body = transmute([]u8)string("{\"media_id\":\"71\",\"processing_info\":{\"state\":\"succeeded\"}}")}
	verdict, receipt, observed := x.media_status_match(recipe, &original, &reply, a)
	check(verdict == .Effect && observed.state == .Ready && receipt.correlation == "71" &&
	      receipt.acknowledged == original.acknowledged && receipt.evidence != {}, "positive status resolution preserves bytes")
	return result(ordinal, receipt)
}

dm_publish :: proc(o: spec.Operands, host, actor: string, ids: []string, a: mem.Allocator) -> (soc.Wire, bool) {
	body, err := strings.concatenate({"{\"text\":\"fixture\",\"attachments\":[{\"media_id\":\"", ids[0], "\"}]}"}, a)
	return {method = .POST, authority = host, target = "/2/dm_conversations/with/42/messages",
		body = transmute([]u8)body, headers = x.JSON_HEADERS[:]}, o.id == .create_direct_message && actor == "9" && err == nil
}

dm_recipes :: proc(f: ^Fixture, a: mem.Allocator) {
	f.rel = "dm.png"
	f.source = write_file(f, f.rel, {42}, a)
	rights := x.File_Rights{read = {f.source}, roots = {{f.root, f.dir}}}
	main := bind(44, 64*1024)
	ref, described := x.media_describe_file(&f.ctx, main.access, rights, f.source, 5_000_000, a)
	check(described == .Complete, "describe DM attachment")
	raw := fmt.aprintf("{{\"participantId\":\"42\",\"text\":\"fixture\",\"attachments\":[{{\"kind\":\"image\",\"filePath\":\"%s\",\"altText\":\"Blue\"}}]}}",
		f.source, allocator = a)
	args, attachments, parsed := x.media_decode_arguments(.create_direct_message, raw, {ref}, a)
	check(parsed, "decode DM attachment")
	selection, _ := x.decode_selection("id")
	o := spec.Operands{id = .create_direct_message, args = args, attachments = attachments,
		select_fields = selection, timeout_ms = 30000}
	needs, known := spec.rights_for(&o)
	check(known && needs.count == 5, "DM uploads skip metadata grant")
	bindings: [spec.MAX_RELATED_RIGHTS]x.Media_Binding
	grants: [spec.MAX_RELATED_RIGHTS]x.Related_Right
	for right, i in needs.related[:needs.count] {
		bindings[i] = bind(right.id, 64*1024)
		grants[i] = {right, "reader" if right == spec.secondary_right(.Media_Status) else "writer"}
	}
	cmd := x.Command{verb = .Plan, id = o.id, account = "writer", reader_account = "reader", origin = .X,
		credential = .OAuth1, operands = o, primary = spec.operation_right(o.id), related = grants[:needs.count],
		read_grants = rights.read}
	options := x.Media_Options{main = main, related = bindings[:needs.count], files = rights, actor = "9",
		user = f, limits = transport.default_limits(), credential = credential, publish = dm_publish, match_publish = match_publish}
	state: x.Media_Operation
	defer check(x.media_close(&state), "close DM fixture snapshots")
	plan, prepared := x.media_prepare(&state, &f.ctx, cmd, options, {}, {}, a)
	check(prepared == .Complete && len(plan.phases) == 4, "DM attested plan excludes metadata")
	wire, built := x.media_materialize_prefix(&state, 1, plan.phases[0], nil, a)
	actual_credential, present := wire.credential.?
	check(built && present && actual_credential.prefix == "OAuth " && wire.authority == "api.x.com" &&
	      wire.target == "/2/media/upload/initialize" &&
	      string(wire.body) == "{\"media_type\":\"image/png\",\"total_bytes\":1,\"media_category\":\"dm_image\"}",
	      "OAuth1 DM uses API upload V2 and DM category")
	recipe, found := x.media_status_recipe(&state, 3)
	check(found && recipe.dm && !recipe.legacy, "DM processing targets API")
}
