package runhost

import "core:strings"
import spec "../connectors/googleservice/spec"
import fpl "../flowplan"
import sg "../stepgrant"

// Selectors borrow argv. Admission canonicalizes a separate copy.
Native_Selectors :: struct {
	search, page, home: string,
	connector, apply, confirm: string,
	authorized: bool,
}

Native_Grant :: struct {
	providers: bit_set[fpl.Public_Provider; u8],
	hosts: [fpl.PUBLIC_HOST_LIMIT][253]u8,
	lengths: [fpl.PUBLIC_HOST_LIMIT]u8,
	host_count: int,
	home: [32]u8,
	connector: spec.ID,
	gmail: fpl.Native_Op,
	account, apply, confirm: string,
}

native_host_allowed :: proc(grant: ^Native_Grant, hostname: string) -> bool {
	if grant == nil || grant.host_count < 0 || grant.host_count > len(grant.hosts) {return false}
	buf: [253]u8
	host, ok := fpl.public_dns_name(hostname, &buf)
	if !ok {return false}
	for i in 0..<grant.host_count {
		if host == string(grant.hosts[i][:grant.lengths[i]]) {return true}
	}
	return false
}

@(private)
native_selectors :: proc(sel: Native_Selectors) -> (g: Native_Grant, ok: bool) {
	if !sel.authorized {return {}, false}
	if sel.home != "" {
		if sel.search != "" || sel.page != "" || sel.connector != "" ||
		   sel.apply != "" || sel.confirm != "" || len(sel.home) != 64 {return {}, false}
		for i in 0..<len(g.home) {
			hi, hi_ok := hex_nibble(sel.home[2*i])
			lo, lo_ok := hex_nibble(sel.home[2*i+1])
			if !hi_ok || !lo_ok {return {}, false}
			g.home[i] = hi<<4 | lo
		}
		if g.home == {} {return {}, false}
		return g, true
	}
	if sel.connector != "" {
		if sel.search != "" || sel.page != "" {return {}, false}
		separator := strings.index_byte(sel.connector, '@')
		if separator <= 0 {return {}, false}
		name, account := sel.connector[:separator], sel.connector[separator+1:]
		if !spec.account_name(account) {return {}, false}
		g = {account = account, apply = sel.apply, confirm = sel.confirm}
		mutation: bool
		switch name {
		case "gmail.collect": g.gmail = .Gmail_Collect
		case "gmail.resume": g.gmail = .Gmail_Resume
		case "gmail.draft_create": g.gmail, mutation = .Gmail_Draft_Create, true
		case:
			prefix :: "google-service."
			if !strings.has_prefix(name, prefix) {return {}, false}
			operation := spec.select(spec.VERSION, name[len(prefix):])
			if operation.id == .Invalid {return {}, false}
			g.connector, mutation = operation.id, operation.mutation
		}
		if mutation {
			if !connector_hex(sel.apply, 32) || !connector_hex(sel.confirm, 64) {return {}, false}
		} else if sel.apply != "" || sel.confirm != "" {return {}, false}
		return g, true
	}
	if sel.apply != "" || sel.confirm != "" || (sel.search == "" && sel.page == "") {return {}, false}
	if sel.search != "" {
		it := sel.search
		for item in strings.split_iterator(&it, ",") {
			p := fpl.public_provider(item)
			if p == .Invalid || p in g.providers {return {}, false}
			g.providers += {p}
		}
		if strings.has_suffix(sel.search, ",") {return {}, false}
	}
	if sel.page != "" {
		it := sel.page
		for item in strings.split_iterator(&it, ",") {
			if g.host_count == len(g.hosts) || native_host_allowed(&g, item) {return {}, false}
			host, valid := fpl.public_dns_name(item, &g.hosts[g.host_count])
			if !valid || native_local_name(host) {return {}, false}
			g.lengths[g.host_count] = u8(len(host))
			g.host_count += 1
		}
		if strings.has_suffix(sel.page, ",") {return {}, false}
	}
	for i in 1..<g.host_count {
		for j := i; j > 0; j -= 1 {
			left := string(g.hosts[j-1][:g.lengths[j-1]])
			right := string(g.hosts[j][:g.lengths[j]])
			if left < right {break}
			g.hosts[j-1], g.hosts[j] = g.hosts[j], g.hosts[j-1]
			g.lengths[j-1], g.lengths[j] = g.lengths[j], g.lengths[j-1]
		}
	}
	return g, true
}

@(private)
connector_hex :: proc(text: string, size: int) -> bool {
	if len(text) != size {return false}
	for i in 0..<size {
		c := text[i]
		if !(c >= '0' && c <= '9' || c >= 'a' && c <= 'f') {return false}
	}
	return true
}

@(private)
native_local_name :: proc(host: string) -> bool {
	for suffix in ([5]string{".local", ".localhost", ".internal", ".localdomain", ".home.arpa"}) {
		if strings.has_suffix(host, suffix) {return true}
	}
	return false
}

@(private)
native_request_ok :: proc(req: Request) -> bool {
	if req.native == {} {return true}
	if !(req.op == .Resume || req.op == .Run && req.has_snapshot) ||
	   req.file != "" || req.inputs.n_pairs != 0 || req.inputs.n_dependencies != 0 ||
	   req.has_grant || req.grant != {} || req.allow_model != "" || req.profile_mode ||
	   req.profile_count != 0 || req.catalog != {} || req.profile != {} || req.workdir != "" ||
	   req.commands || req.command_dir != "" || req.containers || req.state || req.state_grant != {} ||
	   req.git != {} || req.plugins || req.plugin_dir != "" || req.workflows || req.workflow_dir != "" ||
	   req.progress != {} || req.prompt != {} || req.pause_uncertain || req.durable_window {
		return false
	}
	_, ok := native_selectors(req.native)
	return ok
}

// Only a tail containing a Native selector takes this grammar.
@(private)
strip_native :: proc(req: ^Request, rest: []string, buf: ^[32]string) -> ([]string, bool) {
	claimed := false
	for arg in rest {
		switch arg {
		case "--public-search", "--public-page", "--home-assistant-grant", "--connector-grant", "--connector-apply", "--connector-confirm":
			claimed = true
		}
		if claimed {break}
	}
	if !claimed {return rest, true}
	n := 0
	for i := 0; i < len(rest); i += 1 {
		switch rest[i] {
		case "--public-search", "--public-page", "--home-assistant-grant", "--connector-grant", "--connector-apply", "--connector-confirm":
			field: ^string
			switch rest[i] {
			case "--public-search": field = &req.native.search
			case "--public-page": field = &req.native.page
			case "--home-assistant-grant": field = &req.native.home
			case "--connector-grant": field = &req.native.connector
			case "--connector-apply": field = &req.native.apply
			case "--connector-confirm": field = &req.native.confirm
			}
			if field^ != "" || i+1 >= len(rest) || rest[i+1] == "" {return nil, false}
			field^ = rest[i+1]
			i += 1
		case "--authorize-launch":
			if req.native.authorized {return nil, false}
			req.native.authorized = true
		case "--max-steps", "--deadline-ms":
			if req.op != .Run || i+1 >= len(rest) || n+2 > len(buf) {return nil, false}
			buf[n], buf[n+1] = rest[i], rest[i+1]
			n += 2
			i += 1
		case:
			return nil, false
		}
	}
	return buf[:n], native_request_ok(req^)
}

// Legacy rights cannot substitute for Native rights, including on a live
// resume with an empty legacy grant. A stop-only resume never sets live rights.
@(private)
native_resume_verdict :: proc(selected, matching, safety: bool) -> sg.Verdict {
	if selected && !matching {return .Refused}
	if safety {return .Stop_Only}
	return .Granted if matching else .Refused
}
