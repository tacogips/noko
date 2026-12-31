package googlemarketing

import "core:crypto"
import "core:crypto/hash"
import "core:crypto/hmac"
import "core:fmt"
import "core:mem"
import "core:strings"
import store "../intentstore"
import soc "../socialauth"
import effects "../soceffects"
import secret "../secret"
import spec "spec"
import api "wire"
import reader "reader"
import writer "writer"
import deleter "deleter"
import admin "admin"

// The host supplies an opened account store, private journal, clock and live
// gate. Providers and test transport are explicitly injected by the caller.
Host :: struct {
	accounts: ^soc.Env,
	effects: effects.Context,
}

Result :: struct {
	outcome: effects.Outcome,
	approval: effects.Approval,
}

@(private)
Work :: struct {
	host: ^Host,
	ctx: effects.Context,
	cmd: Command,
	row: spec.Row,
	access: effects.Access,
	authority: string,
	bindings: [8]soc.Binding,
	leases: [6]soc.Lease,
	slots: [3][2]int,
	count: int,
	fixed: effects.Wire,
	expected: [3]effects.Digest,
	recipes: [3]effects.Phase,
	out: []u8,
	written: int,
	launch: effects.Digest,
	validation_step: u32,
	validation_resource: [effects.MAX_ID]u8,
	validation_size: int,
	metadata_only: bool,
	allocator: mem.Allocator,
}

commitment :: proc(domain: string, parts: ..string) -> effects.Digest {
	h: hash.Context
	hash.init(&h, .SHA256)
	frame(&h, domain)
	for part in parts {frame(&h, part)}
	result: effects.Digest
	hash.final(&h, result[:])
	return result
}

@(private)
frame :: proc(h: ^hash.Context, value: string) {
	size := u64be(len(value))
	hash.update(h, (cast(^[8]u8)&size)[:])
	hash.update(h, transmute([]u8)value)
}

@(private)
current :: proc(user: rawptr) -> bool {
	work := (^Work)(user)
	host := work.host
	return soc.gate_live(host.accounts.gate) && host.effects.live != nil && host.effects.live(host.effects.user)
}

@(private)
clock :: proc(user: rawptr) -> i64 {
	host := (^Work)(user).host
	return host.effects.wall_seconds(host.effects.user)
}

@(private)
fault :: proc(user: rawptr, at: effects.Fault, phase: u32) -> bool {
	host := (^Work)(user).host
	return host.effects.fault == nil || host.effects.fault(host.effects.user, at, phase)
}

@(private)
authorize :: proc(user: rawptr, request: effects.Authorization) -> bool {
	work := (^Work)(user)
	if request.access != work.access || request.file_path != "" ||
	   request.launch != {} && request.launch != work.launch {return false}
	if request.point == .Status {
		if work.launch != {} || work.cmd.mode == .Status && request.intent != work.cmd.intent {return false}
	} else if request.point == .Preview {
		if work.cmd.mode != .Preview {return false}
	} else if request.point == .Apply {
		if work.cmd.mode != .Apply || request.intent != work.cmd.approval.id {return false}
	} else if request.point == .Read && request.phase == 0 {
		if work.cmd.mode != .Read && work.cmd.mode != .Validate {return false}
	} else if request.point != .Before_Send && request.point != .Publish && request.point != .Read {return false}

	if request.wire != {} || request.http_authority != "" || request.http_target != "" {
		if request.phase > 3 || request.http_authority != work.authority ||
		   request.wire == {} || request.http_target == "" ||
		   work.expected[max(1, int(request.phase))-1] != request.wire {return false}
	}
	if work.host.effects.authorize != nil && !work.host.effects.authorize(work.host.effects.user, request) {return false}
	for &binding in work.bindings[:work.count] {
		if work.metadata_only || request.point == .Preview || request.point == .Status {
			actual, st := soc.bind(work.host.accounts, binding.need, work.allocator)
			matches := st == .Ok && soc.binding_snapshot(&actual) == soc.binding_snapshot(&binding)
			soc.binding_destroy(&actual)
			if !matches {return false}
		} else if soc.revalidate(work.host.accounts, &binding) != .Ok {return false}
	}
	return true
}

@(private)
setup :: proc(work: ^Work, host: ^Host, cmd: Command, launch: effects.Digest, metadata: bool, a: mem.Allocator) -> bool {
	if host == nil || host.accounts == nil || host.effects.wall_seconds == nil || !valid(cmd) {return false}
	work^ = {host = host, cmd = cmd, row = spec.get(cmd.id), ctx = host.effects, launch = launch,
		metadata_only = metadata, allocator = a}
	work.ctx.user = work
	work.ctx.live = current
	work.ctx.authorize = authorize
	work.ctx.wall_seconds = clock
	work.ctx.fault = fault
	return current(work)
}

@(private)
cleanup :: proc(work: ^Work) {
	for &lease in work.leases {soc.lease_destroy(&lease)}
	for &binding in work.bindings[:work.count] {soc.binding_destroy(&binding)}
}

@(private)
need :: proc(work: ^Work, row: spec.Row, alias, target: string, kind: soc.Credential_Kind) -> (int, bool) {
	if work.count == len(work.bindings) {return 0, false}
	selected, origin := profile(row)
	right := soc.Right{soc.Operation(row.id), row.name}
	input := soc.Need{profile = selected, origin = origin, credential = kind,
		account = alias, target = target, right = right, grant = right,
		limits = {row.bounds.request_bytes, row.bounds.response_bytes, 0, row.bounds.requests, row.bounds.seconds}}
	binding, status := soc.bind(work.host.accounts, input, work.allocator)
	if status != .Ok {return 0, false}
	at := work.count
	work.bindings[at] = binding
	work.count += 1
	return at, true
}

@(private)
identities_match :: proc(a, b: soc.Identity) -> bool {
	return a.issuer == b.issuer && a.client == b.client && a.subject == b.subject
}

@(private)
phase_bind :: proc(work: ^Work, index: int, row: spec.Row, alias, target: string) -> bool {
	primary, bound := need(work, row, alias, target, .Bearer)
	if !bound {return false}
	work.slots[index][0] = primary
	if row.product != .Ads {return true}
	developer := work.cmd.rights.lookup_developer_account if index == 1 else work.cmd.rights.developer_account
	dev, paired := need(work, row, developer, target, .App_Secret)
	if !paired || !identities_match(soc.binding_identity(&work.bindings[primary]), soc.binding_identity(&work.bindings[dev])) {return false}
	work.slots[index][1] = dev
	return true
}

@(private)
seal :: proc(work: ^Work) {
	primary := soc.binding_identity(&work.bindings[0])
	h: hash.Context
	hash.init(&h, .SHA256)
	frame(&h, "noko.google-marketing.generations.v1")
	for &binding in work.bindings[:work.count] {
		state := soc.binding_snapshot(&binding)
		login := ([16]u8)(state.login)
		generation := u64be(state.generation)
		frame(&h, binding.need.account)
		frame(&h, binding.need.target)
		frame(&h, state.subject)
		frame(&h, state.policy)
		frame(&h, string(login[:]))
		frame(&h, string((cast(^[8]u8)&generation)[:]))
	}
	generation: effects.Digest
	hash.final(&h, generation[:])
	cmd := work.cmd
	work.access = {
		family = .Google_Marketing, operation = u16(cmd.id), generation = generation,
		owner = commitment("noko.google-marketing.owner.v1", work.host.accounts.owner,
		                   primary.issuer, primary.subject),
		rights = commitment("noko.google-marketing.rights.v1", work.row.name, cmd.account,
		                    cmd.rights.developer_account, cmd.rights.reader_account, cmd.rights.client_account, cmd.rights.lookup_developer_account,
		                    "paid" if cmd.rights.paid else ""),
	}
}

@(private)
attach :: proc(work: ^Work, result: ^effects.Wire, index: int) {
	result.credential = effects.Credential{result.authority, "Authorization", "Bearer ", soc.lease_secret(&work.leases[index*2])}
	if result.authority == "googleads.googleapis.com" {
		result.developer_token = effects.Credential{result.authority, "developer-token", "", soc.lease_secret(&work.leases[index*2+1])}
	}
}

@(private)
acquire :: proc(work: ^Work, phases: int) -> bool {
	for i in 0..<phases {
		columns := 2 if work.row.product == .Ads else 1
		for j in 0..<columns {
			lease, st := soc.lease(work.host.accounts, &work.bindings[work.slots[i][j]])
			if st != .Ok {return false}
			work.leases[i*2+j] = lease
		}
	}
	return true
}

@(private)
public_body :: proc(work: ^Work, data: string) -> bool {
	for &lease in work.leases {
		value := secret.expose(soc.lease_secret(&lease))
		if value != "" && strings.contains(data, value) {return false}
	}
	return true
}

@(private)
public_node :: proc(work: ^Work, node: effects.JSON_Node) -> bool {
	if !public_body(work, node.text) {return false}
	for key in node.keys {
		if !public_body(work, key) {return false}
	}
	for child in node.items {
		if !public_node(work, child) {return false}
	}
	return true
}

// Read and validate have a bounded single-response projection. A validation
// route retains its own grant and never enters the mutation journal.
@(private)
one_page :: proc(user: rawptr, cursor: string, _: mem.Allocator) -> (effects.Wire, bool) {
	work := (^Work)(user)
	return work.fixed, cursor == ""
}

@(private)
page :: proc(user: rawptr, response: ^effects.Response, a: mem.Allocator) -> (effects.Page, bool) {
	work := (^Work)(user)
	raw := string(response.body)
	if !public_body(work, raw) {return {}, false}
	node, decoded := effects.decode_json(raw, effects.json_bounds(spec.RESPONSE_BYTES), a)
	if decoded != .Valid || !public_node(work, node) {return {}, false}
	if work.validation_step != 0 {
		root := node
		if root.kind != .Object {return {}, false}
		if _, found := effects.json_member(root, "error"); found {return {}, false}
		link, typed := work.cmd.operands.(spec.Link)
		if !typed {return {}, false}
		switch work.validation_step {
		case 1:
			item, _ := effects.json_member(root, "result")
			resource, present := api.text(item, "resourceName")
			_, matches := spec.link_resource(resource, link.manager_customer_id, link.client_customer_id)
			if !present || !matches || len(resource) > len(work.validation_resource) {return {}, false}
			work.validation_size = copy(work.validation_resource[:], resource)
		case 2:
			resource := string(work.validation_resource[:work.validation_size])
			id, matches := spec.link_resource(resource, link.manager_customer_id, link.client_customer_id)
			if !matches || !reader.lookup_result(string(response.body), id, a) {return {}, false}
		case 3:
			// A validate-only mutation may omit results entirely.
			if _, partial := effects.json_member(root, "partialFailureError"); partial {return {}, false}
		case: return {}, false
		}
	}
	if lookup, typed := work.cmd.operands.(spec.Lookup); typed {
		expected, _ := spec.link_resource(lookup.resource_name, lookup.manager_customer_id, lookup.client_customer_id)
		if !reader.lookup_result(string(response.body), expected, a) {return {}, false}
	}
	n, ok := reader.render(work.cmd.id, string(response.body), work.out, a)
	if !ok || !public_body(work, string(work.out[:n])) {return {}, false}
	work.written = n
	return {}, true
}

@(private)
primary_wire :: proc(cmd: Command, a: mem.Allocator) -> (result: effects.Wire, ok: bool) {
	row := spec.get(cmd.id)
	switch row.shape {
	case .Campaign: return writer.campaign(cmd.id, cmd.operands, a)
	case .Removal: return deleter.build(cmd.id, cmd.operands, a)
	case .Client: return admin.create_client(cmd.id, cmd.operands, a)
	case .Link: return admin.invite(cmd.id, cmd.operands.(spec.Link), a)
	case .Invalid, .Empty, .Search, .Customer, .Customer_JSON, .Target_Account, .Report,
	     .AdMob_List, .AdMob_Report, .Property, .Property_JSON, .Site_JSON, .Inspect, .Ad_Unit, .Lookup:
		return {}, false
	}
	return {}, false
}

@(private)
targets :: proc(cmd: Command) -> (string, string) {
	f := spec.unpack(cmd.operands)
	for item in ([?]spec.Field{.Customer_Id, .Target_Account, .Property, .Site, .Manager_Customer_Id}) {
		if f[item] != "" {secondary := f[.Client_Customer_Id]
			if spec.get(cmd.id).shape == .Removal {secondary = f[.Resource_Name]}
			return f[item], secondary}
	}
	return "", ""
}

@(private)
bind_operation :: proc(work: ^Work, a: mem.Allocator) -> bool {
	row := work.row
	target, secondary := targets(work.cmd)
	wire: effects.Wire
	if work.cmd.mode == .Status {
		if _, ok := need(work, row, work.cmd.account, "", .Bearer); !ok {return false}
		seal(work)
		return true
	}
	if row.effect == .Read {
		read, built := reader.build(row.id, work.cmd.operands, a)
		if !built {return false}
		target, secondary, wire = read.target, read.second_target, read.wire
	} else {
		built: bool
		wire, built = primary_wire(work.cmd, a)
		if !built {return false}
	}
	if !phase_bind(work, 0, row, work.cmd.account, target) {return false}
	if secondary != "" {
		if _, bound := need(work, row, work.cmd.account, secondary, .Bearer); !bound {return false}
	}
	if row.shape == .Link {
		lookup := spec.get(.Google_Ads_Manager_Links_Lookup)
		if !phase_bind(work, 1, lookup, work.cmd.rights.reader_account, target) ||
		   !phase_bind(work, 2, row, work.cmd.rights.client_account, secondary) {return false}
		if _, bound := need(work, lookup, work.cmd.rights.reader_account, secondary, .Bearer); !bound {return false}
	}
	work.authority = wire.authority
	work.fixed = wire
	seal(work)
	return true
}

@(private)
plan :: proc(work: ^Work, preview: effects.Digest) -> (effects.Plan, bool) {
	cmd, row := work.cmd, work.row
	target, second := targets(cmd)
	fields := spec.unpack(cmd.operands)
	attach(work, &work.fixed, 0)
	first, valid := effects.wire_digest(&work.fixed)
	if !valid {return {}, false}
	work.expected[0] = first

	// Stable action keys deliberately exclude confirmation, expiry, policy
	// generation and mutable values such as the campaign's budget.
	logical_target := logical_decimal(target)
	logical_second := logical_decimal(second) if row.shape == .Link else ""
	logical_resource := effects.Digest{}
	if row.shape == .Removal {logical_resource = removal_identity(fields[.Resource_Name])}
	resource := commitment("noko.google-marketing.resource.v1", logical_target, logical_second, string(logical_resource[:]))
	action := commitment("noko.google-marketing.action.v1", row.name, logical_target, logical_second, string(logical_resource[:]), fields[.Name])
	expected := assertions_for(cmd.operands)
	operands := commitment("noko.google-marketing.operands.v1", ..([]string{
		row.qualified, string(first[:]), expected.customer_id, expected.resource_name,
		expected.manager_customer_id, expected.client_customer_id, fields[.Budget_Micros],
	}))
	work.recipes[0] = {.Exact, false, first, commitment("noko.google-marketing.reply.v1", row.name, "submit")}
	phases := 1
	if row.shape == .Link {
		phases = 3
		work.recipes[1] = {
			.From_Predecessor, true, commitment("noko.google-marketing.recipe.v1", target, second, "lookup invitation"),
			commitment("noko.google-marketing.reply.v1", row.name, "exact link ID"),
		}
		work.recipes[2] = {
			.From_Predecessor, false, commitment("noko.google-marketing.recipe.v1", target, second, "accept invitation"),
			commitment("noko.google-marketing.reply.v1", row.name, "exact ACTIVE acceptance"),
		}
	}
	return {
		access = work.access, resource = resource, action = action, operands = operands,
		preview = preview, phases = work.recipes[:phases],
		user = work, materialize = materialize, match = match,
	}, true
}

// Provider IDs still use the exact approved wire spelling. The action key
// folds decimal aliases so an equivalent customer cannot bypass an old claim.
@(private)
logical_decimal :: proc(value: string) -> string {
	n := 0
	for n + 1 < len(value) && value[n] == '0' {n += 1}
	return value[n:]
}

@(private)
removal_identity :: proc(resource: string) -> effects.Digest {
	_, _, rest := strings.partition(resource, "/")
	customer, _, remainder := strings.partition(rest, "/")
	collection, _, tail := strings.partition(remainder, "/")
	first, _, second := strings.partition(tail, "~")
	return commitment("noko.google-marketing.removal-resource.v1", logical_decimal(customer), collection,
		logical_decimal(first), logical_decimal(second))
}

@(private)
materialize :: proc(user: rawptr, ordinal: u32, recipe: effects.Phase, prior: ^effects.Outcome,
                   a: mem.Allocator) -> (out: effects.Wire, ok: bool) {
	work := (^Work)(user)
	if ordinal < 1 || ordinal > 3 || work.recipes[ordinal-1] != recipe {return {}, false}
	if ordinal == 1 {return work.fixed, recipe.mode == .Exact}
	link, typed := work.cmd.operands.(spec.Link)
	if !typed || prior == nil || !prior.durable || prior.category != .Complete || prior.phase != ordinal-1 ||
	   prior.confirmed != ordinal-1 || prior.correlation_len == 0 || int(prior.correlation_len) > len(prior.correlation) {
		return {}, false
	}
	resource := string(prior.correlation[:prior.correlation_len])
	result: effects.Wire
	if ordinal == 2 {
		result = reader.link_lookup(link.manager_customer_id, link.client_customer_id, resource, a) or_return
		result.correlation = resource
	} else {
		result = admin.accept(work.cmd.id, link, resource, a) or_return
	}
	attach(work, &result, int(ordinal)-1)
	work.expected[ordinal-1] = effects.wire_digest(&result) or_return
	return result, true
}

@(private)
match :: proc(user: rawptr, ordinal: u32, recipe: effects.Phase, sent: ^effects.Wire,
              response: ^effects.Response, a: mem.Allocator) -> effects.Receipt {
	work := (^Work)(user)
	if ordinal < 1 || ordinal > 3 || work.recipes[ordinal-1] != recipe || sent == nil || response == nil {return {}}
	body := string(response.body)
	if !public_body(work, body) {return {}}
	root, decoded := api.object(body, spec.RESPONSE_BYTES, a)
	if !decoded || !public_node(work, root) {return {}}
	evidence := commitment("noko.google-marketing.receipt.v1", work.row.name, body)
	if error, exists := effects.json_member(root, "error"); exists {
		if error.kind != .Object {return {}}
		if code, present := effects.json_member(error, "code"); !present || code.kind != .Number {return {}}
		switch response.status {
		case 400, 401, 403, 404, 429: return {.Rejected, sent.correlation, evidence, 0}
		}
		return {}
	}
	if response.status < 200 || response.status >= 300 {return {}}
	resource, accepted := matched_resource(work, ordinal, sent, root, body, a)
	if !accepted || !public_body(work, resource) {return {}}
	return {.Complete, resource, evidence, 0}
}

@(private)
matched_resource :: proc(work: ^Work, ordinal: u32, sent: ^effects.Wire, root: effects.JSON_Node,
                          body: string, a: mem.Allocator) -> (selected: string, ok: bool) {
	switch op in work.cmd.operands {
	case spec.Campaign:
		replies, present := effects.json_member(root, "mutateOperationResponses")
		if !present || len(replies.items) != 2 || replies.kind != .Array {return "", false}
		if _, partial := effects.json_member(root, "partialFailureError"); partial {return "", false}
		budget, _ := effects.json_member(replies.items[0], "campaignBudgetResult")
		campaign, _ := effects.json_member(replies.items[1], "campaignResult")
		budget_name := api.text(budget, "resourceName") or_return
		campaign_name := api.text(campaign, "resourceName") or_return
		return campaign_name, spec.resource_matches(budget_name, op.customer_id, "campaignBudgets") &&
			spec.resource_matches(campaign_name, op.customer_id, "campaigns")
	case spec.Removal:
		resource := single_result(root) or_return
		return resource, resource == op.resource_name
	case spec.Client:
		resource := api.text(root, "resourceName") or_return
		prefix := "customers/"
		return resource, strings.has_prefix(resource, prefix) && spec.decimal(resource[len(prefix):]) &&
			resource[len(prefix):] != op.manager_customer_id
	case spec.Link:
		switch ordinal {
		case 1:
			result, _ := effects.json_member(root, "result")
			resource := api.text(result, "resourceName") or_return
			_, linked := spec.link_resource(resource, op.manager_customer_id, op.client_customer_id)
			return resource, linked
		case 2:
			expected := spec.link_resource(sent.correlation, op.manager_customer_id, op.client_customer_id) or_return
			return sent.correlation, reader.lookup_result(body, expected, a)
		case 3:
			resource := single_result(root) or_return
			return resource, sent.correlation == resource
		}
	case spec.Empty, spec.Search, spec.Customer, spec.Customer_JSON, spec.Target_Account, spec.Report,
	     spec.AdMob_List, spec.AdMob_Report, spec.Property, spec.Property_JSON, spec.Site_JSON, spec.Inspect, spec.Ad_Unit, spec.Lookup:
		return "", false
	}
	return "", false
}

@(private)
single_result :: proc(root: effects.JSON_Node) -> (resource: string, ok: bool) {
	if _, partial := effects.json_member(root, "partialFailureError"); partial {return "", false}
	results, present := effects.json_member(root, "results")
	if !present || results.kind != .Array || len(results.items) != 1 {return "", false}
	return api.text(results.items[0], "resourceName")
}

@(private)
read_once :: proc(work: ^Work, out: []u8, slot: int, a: mem.Allocator) -> effects.Outcome {
	attach(work, &work.fixed, slot)
	digest, sealed := effects.wire_digest(&work.fixed)
	if !sealed {return {category = .Invalid}}
	work.expected[0], work.out = digest, out
	result, _ := effects.read_pages(&work.ctx, work.access, "", {1, spec.RESPONSE_BYTES, 1, effects.MAX_CURSOR}, one_page, page, a)
	if result.category == .Complete {result.written = work.written}
	return result
}

@(private)
copy_line :: proc(out: []u8, value: string) -> (int, bool) {
	if len(out) <= len(value) {return 0, false}
	n := copy(out, value)
	out[n] = '\n'
	return n+1, true
}

@(private)
preview_text :: proc(out: []u8, work: ^Work, p: ^effects.Plan, approval: effects.Approval) -> (int, bool) {
	approval := approval
	id: [32]u8
	confirm, fingerprint, target: [64]u8
	value := spec.unpack(work.cmd.operands)
	local: [768]u8
	text := fmt.bprintf(local[:], `{{"operation":"%s","apply":"%s","intent":"%s","confirm":"%s","expires":%d,"phases":%d,"targetFingerprint":"%s","requestFingerprint":"%s","budgetMicros":"%s","paid":%v}}`,
		work.row.name, encode_hex(approval.id[:], id[:]), string(id[:]),
		encode_hex(approval.confirm[:], confirm[:]), approval.expires, len(p.phases),
		encode_hex(p.resource[:], target[:]), encode_hex(p.operands[:], fingerprint[:]), value[.Budget_Micros], work.cmd.rights.paid)
	return copy_line(out, text)
}

@(private)
exit_code :: proc(result: effects.Outcome) -> int {
	#partial switch result.category {
	case .Complete: return 0
	case .Invalid, .Denied: return 2
	}
	return 1
}

// preview binds a saved coordinate. launch is the host's existing dispatch
// commitment. Both are empty for ordinary standalone operations.
run :: proc(host: ^Host, cmd: Command, preview, launch: effects.Digest,
            out: []u8, a: mem.Allocator) -> (int, Result) {
	if !valid(cmd) || cmd.mode == .Saved_Preview || len(out) == 0 || launch != {} && preview == {} {return 2, {{category = .Invalid}, {}}}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, a, a)
	defer mem.dynamic_arena_destroy(&arena)
	scratch := mem.dynamic_arena_allocator(&arena)
	if cmd.mode == .Offline_Plan {
		if preview != {} || launch != {} {return 2, {{category = .Invalid}, {}}}
		body: string
		if cmd.id == .Admob_Adunits_Create_Native_Plan {
			value, ok := writer.ad_unit(cmd.id, cmd.operands, scratch)
			if !ok {return 2, {{category = .Invalid}, {}}}
			body = value
		} else {
			value, ok := primary_wire(cmd, scratch)
			if !ok {return 2, {{category = .Invalid}, {}}}
			body = string(value.body)
		}
		n, ok := copy_line(out, body)
		if !ok {return 1, {{category = .Unsent}, {}}}
		return 0, {{category = .Complete, written = n}, {}}
	}
	work: Work
	if !setup(&work, host, cmd, launch, false, a) {return 2, {{category = .Denied}, {}}}
	defer cleanup(&work)
	if !bind_operation(&work, scratch) {return 2, {{category = .Denied}, {}}}
	switch cmd.mode {
	case .Status:
		if preview != {} || launch != {} {return 2, {{category = .Invalid}, {}}}
		if _, admitted := read_issued(&work, cmd.intent); !admitted {return 2, {{category = .Denied}, {}}}
		code, result := effects.status(&work.ctx, work.access, cmd.intent, nil, a)
		return render_receipt(code, result, out)
	case .Read, .Validate:
		result := read_or_validate(&work, out, scratch, a)
		return exit_code(result), {result, {}}
	case .Preview, .Apply:
		p, built := plan(&work, preview)
		if !built {return 2, {{category = .Invalid}, {}}}
		if cmd.mode == .Preview {
			if launch != {} || len(out) < 768 {return 2, {{category = .Invalid}, {}}}
			approval, result := effects.issue(&work.ctx, &p)
			if result != .Complete {return exit_code({category = result}), {{category = result}, {}}}
			if !save_issued(&work, approval) {return 1, {{category = .Unsent}, {}}}
			n, rendered := preview_text(out, &work, &p, approval)
			if !rendered {return 1, {{category = .Unsent}, approval}}
			return 0, {{category = .Complete, intent = approval.id, written = n, durable = true}, approval}
		}
		approval, restored := restore_issued(&work, cmd.approval)
		if !restored {return 2, {{category = .Denied}, {}}}
		work.metadata_only = true
		_, approved := effects.check_approval(&work.ctx, &p, approval, launch, true)
		work.metadata_only = false
		if !approved {return 2, {{category = .Denied}, {}}}
		if !acquire(&work, len(p.phases)) {return 2, {{category = .Denied}, {}}}
		if launch != {} && !record_launch(&work.ctx, cmd.approval.id, launch) {
			return 1, {{category = .Unsent}, {}}
		}
		attach(&work, &work.fixed, 0)
		code, result := effects.execute(&work.ctx, &p, approval, launch, nil, a)
		return render_receipt(code, result, out)
	case .Invalid, .Offline_Plan, .Saved_Preview: return 2, {{category = .Invalid}, {}}
	}
	return 2, {{category = .Invalid}, {}}
}

bind :: proc(host: ^Host, cmd: Command, preview, launch: effects.Digest, fresh: bool,
             a: mem.Allocator) -> (effects.Digest, bool) {
	if preview == {} || (cmd.mode != .Apply && cmd.mode != .Read && cmd.mode != .Validate) {return {}, false}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, a, a)
	defer mem.dynamic_arena_destroy(&arena)
	scratch := mem.dynamic_arena_allocator(&arena)
	work: Work
	if !setup(&work, host, cmd, launch, true, a) {return {}, false}
	defer cleanup(&work)
	if !bind_operation(&work, scratch) {return {}, false}
	launch := launch
	sealed: effects.Digest
	if cmd.mode == .Apply {
		p, valid := plan(&work, preview)
		if !valid {return {}, false}
		approval, restored := restore_issued(&work, cmd.approval)
		if !restored {return {}, false}
		verified: bool
		sealed, verified = effects.check_approval(&work.ctx, &p, approval, launch, true)
		if !fresh && !verified {
			if launch == {} {launch, _ = read_launch(&work.ctx, cmd.approval.id)}
			work.launch = launch
			sealed, verified = effects.check_approval(&work.ctx, &p, approval, launch, false)
		}
		if !verified {return {}, false}
	} else {
		attach(&work, &work.fixed, 0)
		valid: bool
		sealed, valid = effects.wire_digest(&work.fixed)
		if !valid {return {}, false}
	}
	coordinate := preview
	approval := cmd.approval
	return commitment("noko.google-marketing.saved.v1", string(coordinate[:]), string(sealed[:]),
		string(work.access.owner[:]), string(work.access.generation[:]), string(work.access.rights[:]),
		string(approval.id[:]), string(approval.confirm[:])), true
}

@(private)
read_or_validate :: proc(work: ^Work, out: []u8, scratch, a: mem.Allocator) -> effects.Outcome {
	link, linking := work.cmd.operands.(spec.Link)
	if !acquire(work, 3 if linking else 1) {return {category = .Denied}}
	if !linking {return read_once(work, out, 0, a)}
	if work.cmd.mode != .Validate {return {category = .Invalid}}
	work.validation_step = 1
	result := read_once(work, out, 0, a)
	if result.category != .Complete {
		result.phase = 1
		return result
	}
	resource := string(work.validation_resource[:work.validation_size])
	next, built := reader.link_lookup(link.manager_customer_id, link.client_customer_id, resource, scratch)
	if !built {return {category = .Partial, phase = 2, confirmed = 1}}
	work.fixed, work.validation_step = next, 2
	result = read_once(work, out, 1, a)
	if result.category != .Complete {return {category = result.category, phase = 2, confirmed = 1}}
	next, built = admin.accept(work.cmd.id, link, resource, scratch)
	if !built {return {category = .Partial, phase = 3, confirmed = 2}}
	work.fixed, work.validation_step = next, 3
	result = read_once(work, out, 2, a)
	result.phase = 3
	result.confirmed += 2
	return result
}

@(private)
launch_leaf :: proc(id: effects.Intent_ID) -> [len("googlemarketing-launch-")+33]u8 {
	id := id
	out: [len("googlemarketing-launch-")+33]u8
	n := copy(out[:], "googlemarketing-launch-")
	_ = encode_hex(id[:], out[n:])
	return out
}

@(private)
read_launch :: proc(ctx: ^effects.Context, id: effects.Intent_ID) -> (effects.Digest, bool) {
	leaf := launch_leaf(id)
	digest: effects.Digest
	if !store.private_directory(ctx.dir) || !store.read(ctx.dir, cstring(&leaf[0]), digest[:]) || digest == {} {
		return {}, false
	}
	return digest, true
}

@(private)
record_launch :: proc(ctx: ^effects.Context, id: effects.Intent_ID, launch: effects.Digest) -> bool {
	launch := launch
	leaf := launch_leaf(id)
	if !store.private_directory(ctx.dir) {return false}
	switch store.create_once(ctx.dir, cstring(&leaf[0]), launch[:]) {
	case .Durable: return true
	case .Uncertain: return false
	case .Exists:
		current, valid := read_launch(ctx, id)
		return valid && current == launch
	}
	return false
}

@(private)
issued_leaf :: proc(id: effects.Intent_ID) -> [len("googlemarketing-time-")+33]u8 {
	id := id
	out: [len("googlemarketing-time-")+33]u8
	n := copy(out[:], "googlemarketing-time-")
	_ = encode_hex(id[:], out[n:])
	return out
}


@(private)
type_time_tag :: proc(work: ^Work, id: effects.Intent_ID, encoded: []u8) -> effects.Digest {
	id := id
	binding := commitment("noko.google-marketing.intent-owner.v1", work.cmd.account, work.row.name,
		string(work.access.owner[:]), string(id[:]), string(encoded))
	h: hmac.Context
	defer mem.zero_explicit(&h, size_of(h))
	hmac.init(&h, .SHA256, work.ctx.key[:])
	hmac.update(&h, binding[:])
	result: effects.Digest
	hmac.final(&h, result[:])
	return result
}

@(private)
save_issued :: proc(work: ^Work, approval: effects.Approval) -> bool {
	leaf := issued_leaf(approval.id)
	encoded := i64be(approval.issued)
	raw: [40]u8
	copy(raw[:8], (cast(^[8]u8)&encoded)[:])
	tag := type_time_tag(work, approval.id, raw[:8])
	copy(raw[8:], tag[:])
	return store.create_once(work.ctx.dir, cstring(&leaf[0]), raw[:]) == .Durable
}

@(private)
read_issued :: proc(work: ^Work, id: effects.Intent_ID) -> (i64, bool) {
	leaf := issued_leaf(id)
	raw: [40]u8
	if work.ctx.key == nil || !store.private_directory(work.ctx.dir) ||
	   !store.read(work.ctx.dir, cstring(&leaf[0]), raw[:]) {return 0, false}
	tag := type_time_tag(work, id, raw[:8])
	if crypto.compare_constant_time(tag[:], raw[8:]) != 1 {return 0, false}
	encoded: i64be
	copy((cast(^[8]u8)&encoded)[:], raw[:8])
	issued := i64(encoded)
	return issued, issued > 0 && issued <= max(i64) - effects.APPROVAL_SECONDS
}

// The shared authenticated preview confirms the same time, plan, and approval.
@(private)
restore_issued :: proc(work: ^Work, approval: effects.Approval) -> (effects.Approval, bool) {
	approval := approval
	issued, valid := read_issued(work, approval.id)
	if !valid || approval.issued != 0 && approval.issued != issued {return {}, false}
	approval.issued, approval.expires = issued, issued + effects.APPROVAL_SECONDS
	return approval, true
}

@(private)
render_receipt :: proc(code: int, result: effects.Outcome, out: []u8) -> (int, Result) {
	o := result
	if o.confirmed != 0 && (o.category == .Rejected || o.category == .Unsent) {o.category = .Partial}
	scratch: [1024]u8
	id: [32]u8
	length := int(o.correlation_len)
	if length > len(o.correlation) {return 1, {{category = .Unknown}, {}}}
	correlation := string(o.correlation[:length])
	// Every successful family matcher admits only a decimal Ads resource.
	for c in transmute([]u8)correlation {
		if c == '"' || c == 92 || c < ' ' || c >= 127 {return 1, {o, {}}}
	}
	text := fmt.bprintf(scratch[:], `{{"intent":"%s","category":"%v","phase":%d,"confirmed":%d,"durable":%v,"correlation":"%s"}}`,
		encode_hex(o.intent[:], id[:]), o.category, o.phase, o.confirmed, o.durable, correlation)
	n, rendered := copy_line(out, text)
	if !rendered {return 1, {o, {}}}
	o.written = n
	return code, {o, {}}
}

// Validate provider-shaped operands before a CLI host opens account files.
preflight :: proc(cmd: Command, a: mem.Allocator) -> bool {
	if !valid(cmd) {return false}
	if cmd.mode == .Status || cmd.mode == .Saved_Preview {return true}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, a, a)
	defer mem.dynamic_arena_destroy(&arena)
	scratch := mem.dynamic_arena_allocator(&arena)
	if cmd.mode == .Read {
		_, checked := reader.build(cmd.id, cmd.operands, scratch)
		return checked
	}
	if cmd.id == .Admob_Adunits_Create_Native_Plan {
		_, checked := writer.ad_unit(cmd.id, cmd.operands, scratch)
		return checked
	}
	_, checked := primary_wire(cmd, scratch)
	return checked
}
