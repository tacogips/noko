package runhost

import "core:crypto/sha2"
import fp "../flowplan"
import xs "../connectors/x/spec"

@(private)
social_hash_preview :: proc(h: ^sha2.Context_256, op: fp.Native_Op, input: Native_Connector_Preview) {
	p := input
	catalog_launch_hash_text(h, "noko-native-social-preview-1")
	catalog_launch_hash_text(h, fp.native_social_name(op))
	catalog_launch_hash_number(h, fp.SOCIAL_NATIVE_VERSION)
	catalog_launch_hash_text(h, NATIVE_CATALOG_OWNER)
	catalog_launch_hash_text(h, p.snapshot.id)
	catalog_launch_hash_number(h, u64(p.snapshot.sequence))
	catalog_launch_hash_text(h, transmute(string)p.snapshot.authority[:])
	catalog_launch_hash_text(h, p.step)
	catalog_launch_hash_number(h, u64(p.step_index))
	catalog_launch_hash_text(h, transmute(string)p.source[:])
	catalog_launch_hash_text(h, transmute(string)p.instance[:])
	catalog_launch_hash_text(h, transmute(string)p.operands[:])
}

@(private)
social_preview_valid :: proc(op: fp.Native_Op, p: Native_Connector_Preview) -> bool {
	return fp.native_social_operation(op) && catalog_coord_valid(p.snapshot) && catalog_id_valid(p.step) &&
	       p.source != {} && p.instance != {} && p.operands != {}
}

native_social_preview_commitment :: proc(op: fp.Native_Op, p: Native_Connector_Preview) -> ([32]u8, bool) {
	if !social_preview_valid(op, p) {return {}, false}
	h: sha2.Context_256
	out: [32]u8
	sha2.init_256(&h)
	social_hash_preview(&h, op, p)
	sha2.final(&h, out[:])
	return out, out != {}
}

@(private)
social_hash_grant :: proc(h: ^sha2.Context_256, g: Social_Grant_View) {
	catalog_launch_hash_text(h, "noko-native-social-grant-1")
	catalog_launch_hash_text(h, fp.native_social_name(g.op))
	catalog_launch_hash_number(h, fp.SOCIAL_NATIVE_VERSION)
	catalog_launch_hash_number(h, u64(g.id))
	catalog_launch_hash_text(h, fp.native_social_row(g.op, g.id).name)
	a := g.approval.assertions
	r := g.rights
	for field in ([14]string{g.account, g.approval.apply, g.approval.confirm, r.reader_account, r.reader_grant,
	                          a.id, a.path, a.status, a.account, a.name, a.customer_id, a.resource_name,
	                          a.manager_customer_id, a.client_customer_id}) {
		catalog_launch_hash_text(h, field)
	}
	if g.op == .X && (g.x_choices != {} ||
	   g.x_primary != {} && g.x_primary != xs.operation_right(xs.ID(g.id))) {
		catalog_launch_hash_text(h, "noko-native-x-grant-extension-1")
		right := g.x_primary
		if right == {} {right = xs.operation_right(xs.ID(g.id))}
		catalog_launch_hash_number(h, u64(right.id))
		catalog_launch_hash_text(h, right.name)
		for n in ([4]u64{u64(g.x_choices.origin), u64(g.x_choices.credential),
		                 u64(g.x_choices.has_origin), u64(g.x_choices.has_credential)}) {
			catalog_launch_hash_number(h, n)
		}
	}
	catalog_launch_hash_number(h, u64(r.paid))
	catalog_launch_hash_number(h, u64(a.yes))
	catalog_launch_hash_number(h, u64(r.related_count))
	for item in r.related[:r.related_count] {
		catalog_launch_hash_text(h, item.operation)
		catalog_launch_hash_text(h, item.account)
	}
	for file_grants in ([4]Social_File_Grants{r.read, r.create, r.headers, r.body}) {
		files := file_grants
		catalog_launch_hash_number(h, u64(files.count))
		for path in files.paths[:files.count] {catalog_launch_hash_text(h, path)}
	}
}

// The run binding commits the actual store identity obtained from the opened
// root, including on terminal resume, so copying a run's files cannot move it.
@(private)
native_social_store_seal :: proc(s: ^Session, prior: [32]u8) -> [32]u8 {
	if social_grant_view(&s.native_grant.service).op == .Invalid {return prior}
	h: sha2.Context_256
	out: [32]u8
	original := prior
	sha2.init_256(&h)
	catalog_launch_hash_text(&h, "noko-native-social-store-1")
	catalog_launch_hash_text(&h, transmute(string)original[:])
	catalog_launch_hash_text(&h, s.req.root)
	catalog_launch_hash_number(&h, s.req.run_id)
	catalog_launch_hash_number(&h, s.device)
	catalog_launch_hash_number(&h, s.inode)
	sha2.final(&h, out[:])
	return out
}

// A family passes this commitment to its durable executor before consumption.
native_social_launch_commitment :: proc(d: ^Native_Dispatch) -> ([32]u8, bool) {
	if !native_service_dispatch_valid(d) || !fp.native_social_operation(d.op) {return {}, false}
	h: sha2.Context_256
	out: [32]u8
	sha2.init_256(&h)
	catalog_launch_hash_text(&h, "noko-native-social-dispatch-1")
	social_hash_preview(&h, d.op, d.connector.preview)
	social_hash_grant(&h, social_grant_view(&d.grant.service))
	binding, policy := d.binding, d.connector.policy
	catalog_launch_hash_text(&h, transmute(string)binding[:])
	catalog_launch_hash_text(&h, transmute(string)policy[:])
	t := d.connector.ticket
	for n in ([7]u64{t.run_id, u64(t.serial), u64(t.step), u64(t.wave), u64(t.item), d.connector.device, d.connector.inode}) {
		catalog_launch_hash_number(&h, n)
	}
	sha2.final(&h, out[:])
	return out, out != {}
}
