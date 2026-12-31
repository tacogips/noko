package runhost

import "core:crypto/sha2"
import spec "../connectors/googleservice/spec"
import fpl "../flowplan"
import "core:strings"
import "core:time"
import "core:mem"

// An adapter is provided only by the local CLI. identity returns the current
// nonsecret configuration commitment and validates the slot's credential handle.
// run borrows this dispatch and its output storage for one physical job.
Native_Adapter :: struct {
	version: u32,
	gmail: Native_Gmail_Adapter,
	services: Native_Service_Adapter,
	ctx: rawptr,
	identity: proc(ctx: rawptr, op: fpl.Native_Op, view: fpl.Native_View) -> ([32]u8, bool),
	run: proc(ctx: rawptr, work: ^Native_Dispatch, out: []u8, allocator: mem.Allocator) -> (int, Native_Result),
	cancel: proc(ctx: rawptr, state: ^Native_Cancel),
	connector_approval: proc(view: fpl.Google_Service_View, grant: ^Native_Grant, preview: Native_Connector_Preview,
	                         fresh: bool) -> ([32]u8, bool),
}

// Connector-owned state is initialized before the worker starts. The stop
// callback can access it until the pool has physically joined the worker.
Native_Cancel :: distinct [8]u64
Native_Result :: enum u8 {Refused, Ok, Failed, Stopped, Lost}

Native_Dispatch :: struct {
	op: fpl.Native_Op,
	view: fpl.Native_View,
	grant: ^Native_Grant,
	started, deadline: time.Tick,
	live_ctx: rawptr,
	live: proc(ctx: rawptr) -> bool,
	active: proc(ctx: rawptr) -> bool, // stop, token and time only; safe under credential locks
	cancel: ^Native_Cancel,
	connector: Native_Connector_Dispatch,
	service_binding: [32]u8, // read-only copy of the physical sample from the physical slot
	binding: [32]u8, // current binding selected by the host for a saved social job
}

@(private)
native_blocked :: proc(host: string, blocks: []string) -> bool {
	canonical: [253]u8
	domain, ok := fpl.public_dns_name(host, &canonical)
	if !ok {return true}
	for block in blocks {
		buf: [253]u8
		name, valid := fpl.public_dns_name(block, &buf, true)
		if !valid || domain == name {return true}
		if len(domain) > len(name) && domain[len(domain)-len(name)-1] == '.' && strings.has_suffix(domain, name) {
			return true
		}
	}
	return false
}

@(private)
native_config :: proc(s: ^Session, grant: ^Native_Grant, fresh := false, gmail: ^Native_Gmail_Config = nil, service: ^Service_Config = nil) -> (identity: [32]u8, ok: bool) {
	adapter := s.platform.public_native
	if grant == nil || adapter.version != fpl.PUBLIC_NATIVE_VERSION || adapter.cancel == nil ||
	   grant.service == nil && grant.gmail == .Invalid && (adapter.identity == nil || adapter.run == nil) {
		return {}, false
	}
	plan := &s.admitted.handle
	sum, known := fpl.summary(plan)
	if !known || sum.natives == 0 || sum.natives != s.admitted.natives || s.plan == nil ||
	   s.plan.versioned != int(sum.natives) || s.plan.plugins != 0 {return {}, false}
	providers: bit_set[fpl.Public_Provider; u8]
	pages, home, google, gmail_used: bool
	service_use: Service_Config
	service_used := false
	mail: Native_Gmail_Config
	count: u32
	hash: sha2.Context_256
	sha2.init_256(&hash)
	for i in 0..<sum.steps {
		step, found := fpl.step(plan, fpl.Step_Index(i))
		node, has_node := fpl.node(plan, step.node)
		if !found || !has_node || step.role != .Ordinary || step.route == .Fanout ||
		   s.plan.steps[i].node != u32(step.node) {return {}, false}
		encoded := s.plan.nodes[step.node].kind
		if node.kind != .Native {
			if encoded == .Plugin {return {}, false}
			continue
		}
		op, view, typed := fpl.native(plan, step.node)
		if !typed || encoded != .Plugin || s.plan.nodes[step.node].repeatable {return {}, false}
		// A service grant may never reach the legacy identity callback.
		if (grant.service != nil) != fpl.native_service_operation(op) {return {}, false}
		id: [32]u8
		identity_ok: bool
		approved := false
		switch scoped in view {
		case fpl.Google_Service_View:
			if op != .Google_Service || count != 0 || grant.gmail != .Invalid || grant.home != {} ||
			   grant.providers != {} || grant.host_count != 0 || scoped.version != spec.VERSION ||
			   scoped.operation != grant.connector || scoped.account != grant.account {return {}, false}
			row := spec.get(scoped.operation)
			if row.id == .Invalid {return {}, false}
			google = true
			if row.mutation {
				if !connector_hex(grant.apply, 32) || !connector_hex(grant.confirm, 64) {return {}, false}
				preview, pinned := native_connector_preview_at(s, fpl.Step_Index(i))
				if !pinned || adapter.connector_approval == nil {return {}, false}
				id, identity_ok = adapter.connector_approval(scoped, grant, preview, fresh)
				approved = true
			} else if grant.apply != "" || grant.confirm != "" {return {}, false}
		case fpl.Gmail_View:
			when ODIN_OS == .Darwin {
				if count != 0 || !native_gmail_grant(grant, op, scoped) {return {}, false}
				coord, decoded := catalog_snapshot_decode(s.cat_snap[:s.cat_snap_n])
				if !decoded {return {}, false}
				preview, pinned, preview_ok := native_gmail_preview(plan, coord, fpl.Step_Index(i))
				if !preview_ok || pinned != scoped {return {}, false}
				mail, identity_ok = native_gmail_config(adapter.gmail, scoped, grant, preview, fresh)
				id, approved, gmail_used = mail.identity, true, true
			} else {
				return {}, false
			}
		case fpl.Wrike_View, fpl.Resend_View, fpl.DocumentOCR_View,
		     fpl.Docs_View, fpl.Sheets_View, fpl.Drive_View, fpl.Calendar_View, fpl.Gmail_Action_View, fpl.X_View, fpl.YouTube_View, fpl.Thread_View, fpl.Instagram_View, fpl.TikTok_Business_View, fpl.Google_Marketing_View, fpl.Google_Analytics_View, fpl.Meta_Marketing_View:
			when ODIN_OS == .Darwin {
				if count != 0 || sum.natives != 1 || !native_service_only(grant) ||
				   adapter.services.bind == nil || adapter.services.run == nil ||
				   !native_service_grant_matches(&grant.service, op, view) {return {}, false}
				coord, decoded := catalog_snapshot_decode(s.cat_snap[:s.cat_snap_n])
				if !decoded {return {}, false}
				preview, selected_op, _, pinned := native_service_preview(plan, coord, fpl.Step_Index(i))
				if !pinned || selected_op != op {return {}, false}
				id, identity_ok = adapter.services.bind(adapter.services.ctx, op, view, &grant.service, preview, fresh)
				service_use = {preview, id}
				service_used, approved = true, true
			} else {
				return {}, false
			}
		case fpl.Public_Search_View:
			if grant.home != {} || grant.connector != .Invalid || grant.gmail != .Invalid {return {}, false}
			for provider_index in 0..<scoped.provider_count {providers += {scoped.providers[provider_index]}}
		case fpl.Public_Page_View:
			if grant.home != {} || grant.connector != .Invalid || grant.gmail != .Invalid {return {}, false}
			pages = true
			page := scoped
			host, valid := fpl.public_page_authority(page.url)
			if !valid || !native_host_allowed(grant, host) || native_blocked(host, page.blocked_hosts[:page.blocked_count]) {
				return {}, false
			}
		case fpl.Home_View:
			if grant.home == {} || grant.connector != .Invalid || grant.gmail != .Invalid ||
			   grant.providers != {} || grant.host_count != 0 ||
			   !fpl.native_home_matches(op, scoped.operation) {return {}, false}
			when ODIN_OS == .Darwin {
				bound, valid := native_bind_home(s, scoped, grant.home)
				if !valid {return {}, false}
				view, home = bound, true
			} else {
				return {}, false
			}
		}
		if !approved {id, identity_ok = adapter.identity(adapter.ctx, op, view)}
		if !identity_ok || id == {} || home && id != grant.home {return {}, false}
		sha2.update(&hash, id[:])
		count += 1
	}
	if count != sum.natives || providers != grant.providers || pages != (grant.host_count != 0) || home != (grant.home != {}) ||
	   service_used != (grant.service != nil) || google != (grant.connector != .Invalid) || gmail_used != (grant.gmail != .Invalid) ||
	   (!google && !gmail_used && (grant.account != "" || grant.apply != "" || grant.confirm != "")) {
		return {}, false
	}
	if gmail != nil {gmail^ = mail}
	if service != nil {service^ = service_use}
	sha2.final(&hash, identity[:])
	return identity, true
}

@(private)
native_admit :: proc(s: ^Session) -> bool {
	grant, selected := native_selectors(s.req.native)
	if !selected {return false}
	service: Service_Config
	id, ok := native_config(s, &grant, fresh = s.req.op == .Run, service = &service)
	if !ok {return false}
	s.native_grant = grant
	s.native_identity = id
	s.native_service = service
	return true
}

@(private)
native_seal :: proc(s: ^Session, legacy: [32]u8) -> [32]u8 {
	if s.native_grant.service != nil {return native_service_seal(s, legacy)}
	hash: sha2.Context_256
	sha2.init_256(&hash)
	if s.native_grant.gmail != .Invalid {
		catalog_launch_hash_text(&hash, "noko-native-gmail-grant-1")
		prior := legacy
		catalog_launch_hash_text(&hash, transmute(string)prior[:])
		catalog_launch_hash_text(&hash, transmute(string)s.native_identity[:])
		out: [32]u8
		sha2.final(&hash, out[:])
		return out
	}
	if s.native_grant.connector != .Invalid {
		catalog_launch_hash_text(&hash, "noko-native-connector-grant-1")
		catalog_launch_hash_text(&hash, spec.get(s.native_grant.connector).qualified)
		catalog_launch_hash_text(&hash, s.native_grant.account)
		catalog_launch_hash_text(&hash, s.native_grant.apply)
		catalog_launch_hash_text(&hash, s.native_grant.confirm)
		prior := legacy
		sha2.update(&hash, prior[:])
		sha2.update(&hash, s.native_identity[:])
		out: [32]u8
		sha2.final(&hash, out[:])
		return out
	}
	if s.native_grant.home != {} {
		catalog_launch_hash_text(&hash, "noko-native-home-assistant-grant-1")
		sha2.update(&hash, s.native_grant.home[:])
	} else {
		catalog_launch_hash_text(&hash, "noko-native-grant-1")
	}
	catalog_launch_hash_number(&hash, u64(s.platform.public_native.version))
	provider_count: u64
	names := fpl.PUBLIC_PROVIDER_NAMES
	for i in 1..<len(names) {
		if fpl.Public_Provider(i) in s.native_grant.providers {provider_count += 1}
	}
	catalog_launch_hash_number(&hash, provider_count)
	for name, i in names {
		if fpl.Public_Provider(i) in s.native_grant.providers {catalog_launch_hash_text(&hash, name)}
	}
	catalog_launch_hash_number(&hash, u64(s.native_grant.host_count))
	for i in 0..<s.native_grant.host_count {
		catalog_launch_hash_text(&hash, string(s.native_grant.hosts[i][:s.native_grant.lengths[i]]))
	}
	prior := legacy
	sha2.update(&hash, prior[:])
	sha2.update(&hash, s.native_identity[:])
	out: [32]u8
	sha2.final(&hash, out[:])
	return out
}
