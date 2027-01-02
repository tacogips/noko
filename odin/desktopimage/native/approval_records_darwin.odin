#+build darwin
package imagenative

import di ".."
import dd "../../desktopdelivery"
import local "../../desktopdelivery/local"
import "core:strings"

IMAGE_APPROVAL_ARG_MAX :: 32

Approval_Arguments :: struct {
	count: u32,
	words: [IMAGE_APPROVAL_ARG_MAX]string,
}

Approval_Request :: struct {
	namespace: di.Manifest_Namespace,
	producer, run, attempt: dd.ID,
	overall_deadline: u64,
	workspace, metadata_owner, source, toolchain, parent: local.Release_Source_Root,
	build: dd.Build_Pin,
	bundle: dd.Bundle_Pin,
	stage: dd.Bundle,
	icon, source_snapshot, toolchain_snapshot: dd.Digest,
	revision, soko_revision: string,
	floor: u64,
	target: string,
	dependencies: [local.RELEASE_SOURCE_DEPENDENCY_COUNT]dd.Dependency,
	arguments: [dd.Role]Approval_Arguments,
	policy: dd.Digest,
	signing_text, asset: string,
	produce_network: Network_Permissions,
}

Approval_Policy :: struct {
	leaf: dd.Digest,
	signer, team: string,
	identifiers: [di.Code_Target]string,
	entitlements: [di.Code_Target]dd.Digest,
	app_layout: di.Inventory_Layout,
	identity_ref, profile_ref, developer_root, keychain: string,
	keychain_id: dd.Root_ID,
	selector, profile: string,
	tools: [Apple_Tool]Named_Pin,
	timeouts: [Apple_Tool]u64,
}

Approval_Stamp :: struct { tag: u8, digest: dd.Digest }
Approval_Accepted :: struct {
	dispatch: Engine_Submission_Dispatch,
	submission_id: dd.ID,
	// Accepted is the only verdict in this type.
}

Approval_Produced :: struct {
	record: Engine_Produced,
	stamps: [4]Approval_Stamp,
}
Approval_Verified :: struct {
	record: Engine_Verified,
	produced_stamps: [4]Approval_Stamp,
}
Approval_Moved :: struct {
	record: Engine_Moved,
	produced_stamps: [4]Approval_Stamp,
	stamps: [6]Approval_Stamp,
}
Approval_Receipt :: struct {
	record: Engine_Receipt,
	produced_stamps: [4]Approval_Stamp,
	moved_stamps: [6]Approval_Stamp,
}

@(private)
APPROVAL_PRODUCE_BITS :: Network_Permissions{.Timestamp, .Submit_App, .Submit_DMG, .Staple_App, .Staple_DMG}

@(private)
approval_id_fields :: proc(c: ^Approval_Cursor, v: dd.Root_ID) -> dd.Root_ID {
	id := dd.Root_ID{approval_uint(c, v.device), approval_uint(c, v.inode)}
	if id.device > u64(max(u32)) || (id != {} && !root_pin_valid(id)) do c.bad = true
	return id
}

@(private)
approval_root_fields :: proc(c: ^Approval_Cursor, v: local.Release_Source_Root) -> local.Release_Source_Root {
	id := approval_id_fields(c, v.id)
	path := approval_path(c, v.path)
	if id == {} do c.bad = true
	return {id, path}
}

@(private)
approval_revision :: proc(c: ^Approval_Cursor, v: string) -> string {
	revision := v
	if c.reading {
		revision = string(approval_take(c, 40))
	} else {
		approval_write(c, transmute([]u8)revision)
	}
	if len(revision) != 40 || revision == "0000000000000000000000000000000000000000" do c.bad = true
	for b in transmute([]u8)revision {
		if !(b >= '0' && b <= '9') && !(b >= 'a' && b <= 'f') do c.bad = true
	}
	return revision
}

@(private)
approval_network :: proc(c: ^Approval_Cursor, v: Network_Permissions) -> Network_Permissions {
	if v - (APPROVAL_PRODUCE_BITS + {.Validate, .Assess}) != {} do c.bad = true
	bits := approval_uint(c, transmute(u8)v)
	if bits >= 128 do c.bad = true
	return transmute(Network_Permissions)bits
}

@(private)
approval_asset_matches :: proc(asset, version: string) -> bool {
	prefix :: "noko-app-"
	suffix :: "-darwin-arm64.dmg"
	return len(asset) == len(prefix) + len(version) + len(suffix) &&
		strings.has_prefix(asset, prefix) && strings.has_suffix(asset, suffix) &&
		asset[len(prefix):len(asset)-len(suffix)] == version
}

// The Darwin tree encoding uses u32 for kind, role and mode. The sidecar pin
// binds the whole stage record and is intentionally absent from this hash.
@(private)
approval_stage_tree :: proc(stage: ^dd.Bundle) -> dd.Digest {
	bytes: [4096]u8
	c := Approval_Cursor{output = bytes[:], limit = len(bytes)}
	approval_text(&c, "noko-desktop-tree/v1", 32)
	approval_uint(&c, u32(dd.BUNDLE_MEMBER_COUNT))
	for m in stage.members {
		approval_text(&c, m.name, 255)
		approval_uint(&c, u32(m.kind))
		approval_uint(&c, u32(m.role))
		approval_uint(&c, u32(m.mode))
		approval_uint(&c, m.length)
		approval_fixed(&c, m.digest)
	}
	return {} if c.bad else dd.digest_bytes(bytes[:c.at])
}

@(private)
approval_request_fields :: proc(c: ^Approval_Cursor, v: Approval_Request) -> Approval_Request {
	r := v
	approval_literal(c, "NOKOIMR1")
	r.namespace = approval_enum(c, r.namespace)
	r.producer = approval_fixed(c, r.producer)
	r.run = approval_fixed(c, r.run)
	r.attempt = approval_fixed(c, r.attempt)
	r.overall_deadline = approval_uint(c, r.overall_deadline)
	r.workspace = approval_root_fields(c, r.workspace)
	r.metadata_owner = approval_root_fields(c, r.metadata_owner)
	r.source = approval_root_fields(c, r.source)
	r.toolchain = approval_root_fields(c, r.toolchain)
	r.parent = approval_root_fields(c, r.parent)
	r.build.generation = approval_fixed(c, r.build.generation)
	r.build.digest = approval_fixed(c, r.build.digest)
	r.bundle.generation = approval_fixed(c, r.bundle.generation)
	r.bundle.digest = approval_fixed(c, r.bundle.digest)
	r.stage.tree_digest = approval_fixed(c, r.stage.tree_digest)
	r.icon = approval_fixed(c, r.icon)
	r.source_snapshot = approval_fixed(c, r.source_snapshot)
	r.toolchain_snapshot = approval_fixed(c, r.toolchain_snapshot)
	r.revision = approval_revision(c, r.revision)
	r.soko_revision = approval_revision(c, r.soko_revision)
	r.stage.version = approval_text(c, r.stage.version, dd.MAX_VERSION_BYTES)
	r.floor = approval_uint(c, r.floor)
	r.stage.build_number = approval_uint(c, r.stage.build_number)
	r.target = approval_text(c, r.target, 12)
	names := [local.RELEASE_SOURCE_DEPENDENCY_COUNT]string{"emaki", "hako-sqlite", "http-tls", "soko"}
	for &d, i in r.dependencies {
		d.name = approval_text(c, d.name, 32)
		d.identity = approval_fixed(c, d.identity)
		if d.name != names[i] || d.identity == {} do c.bad = true
	}
	for role in dd.Role {
		a := &r.arguments[role]
		if approval_uint(c, u8(role)) != u8(role) do c.bad = true
		a.count = approval_uint(c, a.count)
		if a.count == 0 || a.count > IMAGE_APPROVAL_ARG_MAX {
			c.bad = true
			return {}
		}
		count := int(a.count)
		output_index := count - (2 if role == .CLI else 1)
		for &word, i in a.words {
			if i >= count {
				if word != "" do c.bad = true
				continue
			}
			limit := 1024
			if i == output_index do limit = 1029
			if role == .CLI && i == count-1 do limit = dd.MAX_VERSION_BYTES + 24
			word = approval_text(c, word, limit)
		}
	}
	for &m in r.stage.members {
		m.name = approval_text(c, m.name, 255)
		m.kind = approval_enum(c, m.kind)
		m.role = approval_enum(c, m.role)
		m.mode = approval_uint(c, m.mode)
		m.length = approval_uint(c, m.length)
		m.digest = approval_fixed(c, m.digest)
	}
	r.policy = approval_fixed(c, r.policy)
	r.signing_text = string(approval_blob(c, transmute([]u8)r.signing_text, IMAGE_APPROVAL_POLICY_MAX))
	r.asset = approval_text(c, r.asset, di.IMAGE_ASSET_MAX_BYTES)
	r.produce_network = approval_network(c, r.produce_network)
	if c.reading do r.stage.build_digest = r.build.digest
	if c.bad do return {}
	_, version_error := dd.short_version(r.stage.version)
	intent, signing_error := dd.parse_signing_intent(r.signing_text)
	if r.namespace != .Release || r.producer == {} || r.run == {} || r.attempt == {} ||
	   r.overall_deadline == 0 || r.build.generation == {} || r.bundle.generation == {} ||
	   r.build.digest == {} || r.bundle.digest == {} || r.stage.build_digest != r.build.digest ||
	   r.icon == {} || r.source_snapshot == {} || r.toolchain_snapshot == {} || r.policy == {} ||
	   r.floor == 0 || r.stage.build_number < r.floor || version_error != .None ||
	   r.soko_revision != local.SOKO_BUILD_REVISION || r.target != dd.TARGET ||
	   !(APPROVAL_PRODUCE_BITS <= r.produce_network) ||
	   signing_error != .None || intent.mode != .Developer_ID_Plan || intent.domains != .None ||
	   intent.bundle_id != dd.BUNDLE_ID || !approval_asset_matches(r.asset, r.stage.version) ||
	   !engine_stage_valid(&r.stage) || r.stage.members[7].digest != r.icon ||
	   r.stage.tree_digest == {} || approval_stage_tree(&r.stage) != r.stage.tree_digest {
		c.bad = true
	}
	roots := [?]local.Release_Source_Root{r.workspace, r.metadata_owner, r.source, r.toolchain, r.parent}
	if !tool_child(r.workspace.path, r.metadata_owner.path, "workspace") ||
	   r.workspace.id.device != r.metadata_owner.id.device {
		c.bad = true
	}
	for root, i in roots {
		for earlier, j in roots[:i] {
			workspace_and_owner := i == 1 && j == 0
			if root.id == earlier.id || (!workspace_and_owner && !tool_distinct(root.path, earlier.path)) {
				c.bad = true
			}
		}
	}
	return r
}

@(private)
approval_policy_fields :: proc(c: ^Approval_Cursor, v: Approval_Policy) -> Approval_Policy {
	p := v
	approval_literal(c, "NOKOIMP1")
	p.leaf = approval_fixed(c, p.leaf)
	p.signer = approval_text(c, p.signer, di.IMAGE_SIGNER_MAX_BYTES)
	p.team = approval_text(c, p.team, 10)
	for target in di.Code_Target {
		p.identifiers[target] = approval_text(c, p.identifiers[target], di.IMAGE_IDENTIFIER_MAX_BYTES)
		p.entitlements[target] = approval_fixed(c, p.entitlements[target])
		if !approval_token(p.identifiers[target]) || p.entitlements[target] == {} do c.bad = true
	}
	layout := &p.app_layout
	layout.ticket = approval_enum(c, layout.ticket)
	layout.attribute_path = approval_text(c, layout.attribute_path, 255, true)
	layout.attribute_name = approval_text(c, layout.attribute_name, 127, true)
	switch layout.ticket {
	case .Separate_File:
		if layout.attribute_path != "" || layout.attribute_name != "" do c.bad = true
	case .Attribute:
		known := false
		for member in ENGINE_SIGNED_LAYOUT do known |= member.path == layout.attribute_path
		if !known || !approval_token(layout.attribute_name) do c.bad = true
	case .Invalid:
		c.bad = true
	case:
		c.bad = true
	}
	p.identity_ref = approval_text(c, p.identity_ref, dd.MAX_SIGNING_REFERENCE_BYTES)
	p.profile_ref = approval_text(c, p.profile_ref, dd.MAX_SIGNING_REFERENCE_BYTES)
	p.developer_root = approval_path(c, p.developer_root)
	p.keychain = approval_path(c, p.keychain)
	p.keychain_id = approval_id_fields(c, p.keychain_id)
	p.selector = approval_text(c, p.selector, dd.MAX_SIGNING_LEAF_BYTES)
	p.profile = approval_text(c, p.profile, dd.MAX_SIGNING_LEAF_BYTES)
	apple_paths := APPLE_PATH
	for tool in Apple_Tool {
		if tool == .Invalid do continue
		t := &p.tools[tool]
		t.path = approval_path(c, t.path)
		t.id = approval_id_fields(c, t.id)
		t.digest = approval_fixed(c, t.digest)
		p.timeouts[tool] = approval_uint(c, p.timeouts[tool])
		if t.id == {} || t.digest == {} || p.timeouts[tool] == 0 do c.bad = true
		if tool == .Notarytool || tool == .Stapler {
			leaf := "notarytool" if tool == .Notarytool else "stapler"
			if !tool_under(t.path, p.developer_root) ||
			   t.path[strings.last_index_byte(t.path, '/')+1:] != leaf {
				c.bad = true
			}
		} else if t.path != apple_paths[tool] {
			c.bad = true
		}
	}
	if p.leaf == {} || p.keychain_id == {} || p.tools[.Invalid] != {} || p.timeouts[.Invalid] != 0 ||
	   !policy_word(p.selector) || !policy_word(p.profile) || !approval_reference(p.identity_ref) || !approval_reference(p.profile_ref) ||
	   !approval_team(p.team) || !identifier_word(p.identifiers[.Storage]) || !identifier_word(p.identifiers[.CLI]) ||
	   !policy_signer_valid(p.signer) ||
	   p.identifiers[.Main] != dd.BUNDLE_ID || p.identifiers[.Outer] != dd.BUNDLE_ID ||
	   p.identifiers[.Storage] == p.identifiers[.CLI] || p.identifiers[.Storage] == dd.BUNDLE_ID ||
	   p.identifiers[.CLI] == dd.BUNDLE_ID {
		c.bad = true
	}
	return p
}

@(private)
approval_alnum :: proc(b: u8) -> bool {
	return ('A' <= b && b <= 'Z') || ('a' <= b && b <= 'z') || ('0' <= b && b <= '9')
}

@(private)
approval_reference :: proc(s: string) -> bool {
	if len(s) == 0 || !approval_alnum(s[0]) do return false
	for b in transmute([]u8)s {
		if !approval_alnum(b) && b != '.' && b != '_' && b != '-' do return false
	}
	return true
}

@(private)
approval_token :: proc(s: string) -> bool {
	return approval_reference(s) && s[len(s)-1] != '.'
}

@(private)
approval_team :: proc(s: string) -> bool {
	if len(s) != 10 do return false
	for b in transmute([]u8)s {
		if !('A' <= b && b <= 'Z') && !('0' <= b && b <= '9') do return false
	}
	return true
}

@(private)
policy_signer_valid :: proc(s: string) -> bool {
	if len(s) == 0 || s[0] == ' ' || s[len(s)-1] == ' ' do return false
	for b in transmute([]u8)s {
		if b < 32 || b > 126 do return false
	}
	return true
}

@(private)
approval_grant_fields :: proc(c: ^Approval_Cursor, v: Engine_Grant) -> Engine_Grant {
	g := v
	g.operation = approval_enum(c, g.operation)
	g.namespace = approval_enum(c, g.namespace)
	g.caller = approval_fixed(c, g.caller)
	g.run = approval_fixed(c, g.run)
	g.nonce = approval_fixed(c, g.nonce)
	g.attempt = approval_fixed(c, g.attempt)
	g.review = approval_fixed(c, g.review)
	g.request = approval_fixed(c, g.request)
	g.policy = approval_fixed(c, g.policy)
	g.manifest = approval_fixed(c, g.manifest)
	g.workspace = approval_id_fields(c, g.workspace)
	g.metadata_owner = approval_id_fields(c, g.metadata_owner)
	g.parent = approval_id_fields(c, g.parent)
	g.destination.parent = approval_id_fields(c, g.destination.parent)
	g.destination.leaf = approval_text(c, g.destination.leaf, 255, true)
	g.network = approval_network(c, g.network)
	g.deadline = approval_uint(c, g.deadline)
	binding := di.Manifest_Authority{request = {namespace = .Release, attempt = g.attempt, request = g.request, policy = g.policy}}
	if g.attempt == {} || g.request == {} || g.policy == {} || !engine_grant_valid(g, g.operation, &binding) {
		c.bad = true
	}
	return g
}

@(private)
approval_measurement_fields :: proc(c: ^Approval_Cursor, v: di.Image_Measurement, optional := false) -> di.Image_Measurement {
	m := di.Image_Measurement{approval_uint(c, v.length), approval_fixed(c, v.digest)}
	if !(optional && m == {}) && (m.length == 0 || m.length > u64(max(i64)) || m.digest == {}) do c.bad = true
	return m
}

@(private)
approval_file_fields :: proc(c: ^Approval_Cursor, v: Engine_File) -> Engine_File {
	id := approval_id_fields(c, v.id)
	m := approval_measurement_fields(c, engine_measurement(v), true)
	if (id == {}) != (m == {}) do c.bad = true
	return {id, m.length, m.digest}
}

@(private)
approval_set_fields :: proc(c: ^Approval_Cursor, v: Engine_Set) -> Engine_Set {
	s := v
	s.parent = approval_id_fields(c, s.parent)
	s.root = approval_id_fields(c, s.root)
	s.casks_dir = approval_id_fields(c, s.casks_dir)
	s.image = approval_file_fields(c, s.image)
	s.checksum = approval_file_fields(c, s.checksum)
	s.manifest = approval_file_fields(c, s.manifest)
	s.cask = approval_file_fields(c, s.cask)
	return s
}

@(private)
approval_stamp_fields :: proc(c: ^Approval_Cursor, v: Approval_Stamp) -> Approval_Stamp {
	s := Approval_Stamp{approval_uint(c, v.tag), approval_fixed(c, v.digest)}
	if s.tag < 1 || s.tag > 2 || (s.tag == 1) != (s.digest == {}) do c.bad = true
	return s
}

@(private)
approval_dispatch_fields :: proc(c: ^Approval_Cursor, v: Engine_Submission_Dispatch) -> Engine_Submission_Dispatch {
	d := v
	d.invocation = approval_fixed(c, d.invocation)
	d.kind = approval_enum(c, d.kind)
	d.input = approval_measurement_fields(c, d.input)
	if d.invocation == {} || (d.kind != .App_Zip && d.kind != .DMG) do c.bad = true
	return d
}

@(private)
approval_accepted_fields :: proc(c: ^Approval_Cursor, v: Approval_Accepted) -> Approval_Accepted {
	a := Approval_Accepted{approval_dispatch_fields(c, v.dispatch), approval_fixed(c, v.submission_id)}
	if approval_uint(c, u8(1)) != 1 || a.submission_id == {} do c.bad = true
	return a
}

// Compare to the separately retained intent. This is a byte/field binding
// only and cannot attest that the submission started or was accepted.
approval_match_dispatch :: proc(a: Approval_Accepted, expected: Engine_Submission_Dispatch) -> bool {
	_, err := approval_encode(nil, a)
	return err == .None && a.dispatch == expected
}

@(private)
approval_produced_accepted :: proc(p: Engine_Produced, i: int) -> Approval_Accepted {
	r := p.receipts[i]
	s := p.submissions.app if i == 0 else p.submissions.image
	return {{r.invocation, r.kind, s.input}, r.reply.id}
}

@(private)
approval_expand_accepted :: proc(g: Engine_Grant, a: Approval_Accepted) -> (di.Image_Submission, Submission_Receipt) {
	d := a.dispatch
	kind := di.Submission_Kind.App_Zip if d.kind == .App_Zip else di.Submission_Kind.Signed_Image
	return {g.request, g.attempt, a.submission_id, kind, d.input, .Accepted},
	       {g.attempt, d.invocation, g.request, d.kind, d.input.digest, {a.submission_id, .Accepted}}
}

@(private)
approval_produced_fields :: proc(c: ^Approval_Cursor, value: Approval_Produced) -> Approval_Produced {
	v := value
	p := &v.record
	p.grant = approval_grant_fields(c, p.grant)
	p.set = approval_set_fields(c, p.set)
	accepted: [2]Approval_Accepted
	for &a, i in accepted {
		a = approval_accepted_fields(c, approval_produced_accepted(p^, i))
		s, receipt := approval_expand_accepted(p.grant, a)
		if c.reading {
			p.receipts[i] = receipt
			if i == 0 do p.submissions.app = s
			if i == 1 do p.submissions.image = s
		} else if p.receipts[i] != receipt || (p.submissions.app if i == 0 else p.submissions.image) != s {
			c.bad = true
		}
	}
	for &s in v.stamps do s = approval_stamp_fields(c, s)
	a, b := accepted[0], accepted[1]
	if p.grant.operation != .Produce || !engine_set_valid(p.set, false) || p.set.parent != p.grant.parent ||
	   a.dispatch.kind != .App_Zip || b.dispatch.kind != .DMG ||
	   a.dispatch.invocation == b.dispatch.invocation || a.submission_id == b.submission_id ||
	   a.dispatch.input.digest == b.dispatch.input.digest ||
	   a.dispatch.input.digest == p.set.image.digest || b.dispatch.input.digest == p.set.image.digest ||
	   v.stamps[1].tag != 1 {
		c.bad = true
	}
	return v
}

@(private)
approval_prior_grants :: proc(prior, next: Engine_Grant, manifest: dd.Digest) -> bool {
	return prior.run == next.run && prior.attempt == next.attempt && prior.request == next.request &&
		prior.policy == next.policy && prior.parent == next.parent && prior.nonce != next.nonce &&
		next.manifest == manifest
}

@(private)
approval_verified_fields :: proc(c: ^Approval_Cursor, value: Approval_Verified) -> Approval_Verified {
	v := value
	g := &v.record.grant
	g^ = approval_grant_fields(c, g^)
	p := approval_produced_fields(c, {v.record.produced, v.produced_stamps})
	v.record.produced, v.produced_stamps = p.record, p.stamps
	v.record.set = approval_set_fields(c, v.record.set)
	if g.operation != .Verify || !approval_prior_grants(p.record.grant, g^, p.record.set.manifest.digest) ||
	   v.record.set != p.record.set {
		c.bad = true
	}
	return v
}

@(private)
approval_approval_fields :: proc(c: ^Approval_Cursor, value: Engine_Approval) -> Engine_Approval {
	a := value
	b := &a.binding
	b.request = approval_fixed(c, b.request)
	b.manifest = approval_fixed(c, b.manifest)
	b.attempt = approval_fixed(c, b.attempt)
	b.asset = approval_text(c, b.asset, di.IMAGE_ASSET_MAX_BYTES)
	b.image = approval_measurement_fields(c, b.image)
	b.destination.parent = approval_id_fields(c, b.destination.parent)
	b.destination.leaf = approval_text(c, b.destination.leaf, 255)
	a.reviewer = approval_fixed(c, a.reviewer)
	a.decision = approval_fixed(c, a.decision)
	a.verification = approval_fixed(c, a.verification)
	if b.request == {} || b.manifest == {} || b.attempt == {} || b.destination.parent == {} ||
	   !engine_leaf(b.destination.leaf) || a.reviewer == {} || a.decision == {} || a.verification == {} {
		c.bad = true
	}
	prefix, suffix :: "noko-app-", "-darwin-arm64.dmg"
	if !strings.has_prefix(b.asset, prefix) || !strings.has_suffix(b.asset, suffix) ||
	   len(b.asset) <= len(prefix) + len(suffix) {
		c.bad = true
	} else if _, err := dd.short_version(b.asset[len(prefix):len(b.asset)-len(suffix)]); err != .None {
		c.bad = true
	}
	return a
}

@(private)
approval_handoff_matches :: proc(v: Engine_Verified, g: Engine_Grant, a: Engine_Approval, asset: string) -> bool {
	return g.operation == .Handoff && approval_prior_grants(v.grant, g, v.set.manifest.digest) &&
		g.nonce != v.produced.grant.nonce && a.reviewer != v.produced.grant.caller &&
		a.decision == g.review && a.verification == v.grant.nonce &&
		a.binding == (di.Manifest_Handoff_Binding{
			g.request, g.manifest, g.attempt, asset, engine_measurement(v.set.image), g.destination,
		})
}

@(private)
approval_moved_fields :: proc(c: ^Approval_Cursor, value: Approval_Moved) -> Approval_Moved {
	v := value
	m := &v.record
	m.grant = approval_grant_fields(c, m.grant)
	verified := approval_verified_fields(c, {m.verified, v.produced_stamps})
	m.verified, v.produced_stamps = verified.record, verified.produced_stamps
	m.approval = approval_approval_fields(c, m.approval)
	m.set = approval_set_fields(c, m.set)
	for &s in v.stamps do s = approval_stamp_fields(c, s)
	before_cask := m.set
	before_cask.casks_dir, before_cask.cask = {}, {}
	if !approval_handoff_matches(m.verified, m.grant, m.approval, m.approval.binding.asset) ||
	   !engine_set_valid(m.set, true) || m.set.parent != m.grant.parent ||
	   !engine_copy_distinct(m.verified.set, m.set) || !engine_content_equal(m.verified.set, before_cask) {
		c.bad = true
	}
	return v
}

@(private)
approval_receipt_fields :: proc(c: ^Approval_Cursor, value: Approval_Receipt) -> Approval_Receipt {
	v := value
	m := approval_moved_fields(c, {v.record.moved, v.produced_stamps, v.moved_stamps})
	v.record.moved, v.produced_stamps, v.moved_stamps = m.record, m.produced_stamps, m.stamps
	v.record.child = approval_fixed(c, v.record.child)
	if v.record.child == {} do c.bad = true
	return v
}

@(private)
approval_request_grant :: proc(r: ^Approval_Request, request: dd.Digest, g: Engine_Grant) -> bool {
	if g.namespace != .Release || g.request != request || g.policy != r.policy ||
	   g.run != r.run || g.attempt != r.attempt || g.parent != r.parent.id || g.deadline > r.overall_deadline {
		return false
	}
	return g.operation != .Produce ||
		(g.caller == r.producer && g.network == r.produce_network &&
		 g.workspace == r.workspace.id && g.metadata_owner == r.metadata_owner.id)
}

@(private)
approval_policy_matches :: proc(r: ^Approval_Request, p: ^Approval_Policy) -> bool {
	intent, err := dd.parse_signing_intent(r.signing_text)
	return err == .None && intent.team_id == p.team &&
		intent.identity_ref == p.identity_ref && intent.notary_profile == p.profile_ref
}

Approval_Projection :: struct {
	// These are compatibility inputs for the engine. External authentication,
	// lease, freshness, operation principal and consumption are separate.
	authority: di.Manifest_Authority,
	policy: Tool_Policy,
	grant: Engine_Grant,
	command_grant: di.Command_Grant_Binding,
	stage: dd.Bundle,
	signing_text, asset: string,
	parent: local.Release_Source_Root,
	_source_request: Approval_Request,
}

// The pins and retained stage must come from outside Open. All byte-backed
// strings borrow the immutable Open buffers. This does not construct an
// Engine_Input, install callbacks or read the clock.
approval_project :: proc(o: ^Approval_Open, request_pin, policy_pin: dd.Digest,
                         stage: ^dd.Bundle, command: di.Image_Command,
                         decision: di.Image_Command_Decision) -> (Approval_Projection, dd.Error) {
	if o == nil || stage == nil do return {}, .Invalid
	if _, err := approval_encode(nil, o^); err != .None do return {}, err
	if request_pin == {} || policy_pin == {} ||
	   dd.digest_bytes(o.request_bytes) != request_pin || dd.digest_bytes(o.policy_bytes) != policy_pin {
		return {}, .Pin
	}
	r, re := approval_decode(Approval_Request, o.request_bytes)
	p, pe := approval_decode(Approval_Policy, o.policy_bytes)
	if re != .None do return {}, re
	if pe != .None do return {}, pe
	if r.stage != stage^ do return {}, .Pin
	g := o.grant
	out := Approval_Projection{
		grant = g, stage = r.stage, parent = r.parent, asset = r.asset, signing_text = r.signing_text,
		authority = {
			request = {.Release, request_pin, r.attempt, r.build, r.bundle, r.stage.tree_digest, r.policy,
			           r.revision, r.stage.version, r.target, r.stage.build_number},
			policy = {policy_pin, p.leaf, .Developer_ID_Application, .None, p.signer, p.team,
			          p.identifiers, p.entitlements, p.app_layout, .Embedded},
		},
		policy = {
			signing = {policy_pin, p.keychain, p.keychain_id, p.selector, p.profile, p.team, p.leaf},
			identity_ref = p.identity_ref, profile_ref = p.profile_ref,
			storage_id = p.identifiers[.Storage], cli_id = p.identifiers[.CLI],
			developer_root = p.developer_root, tools = p.tools, timeout = p.timeouts,
		},
	}
	verb: di.Image_Command_Verb
	scope: Tool_Scope
	switch g.operation {
	case .Produce:
		verb, scope = .Produce, .Production
		out._source_request = r
	case .Verify: verb, scope = .Verify, .Candidate
	case .Handoff: verb, scope = .Handoff, .Copy
	case .Invalid: return {}, .Authority
	}
	out.command_grant = {verb, g.attempt, di.Command_Request_Digest(g.request), di.Command_Manifest_Digest(g.manifest)}
	if _, err := di.validate_image_command_authority(command, decision, out.command_grant, &out.authority,
	                                                stage, out.signing_text); err != .None {
		return {}, err
	}
	tools := Tool_Authority{g.attempt, scope, g.policy, g.request, stage.version, r.signing_text, g.network, g.deadline}
	if validate_tool_policy(&out.policy, tools) != .None do return {}, .Authority
	return out, .None
}

// The vector slices borrow slots in the caller's projection. Keep its address
// and backing frame bytes stable through source admission and revalidation.
approval_source_expected :: proc(p: ^Approval_Projection) -> (local.Release_Source_Expected, dd.Error) {
	if p == nil || p.grant.operation != .Produce || p._source_request.namespace != .Release do return {}, .Authority
	r := &p._source_request
	e := local.Release_Source_Expected{
		workspace = r.workspace, metadata_owner = r.metadata_owner, source = r.source, toolchain = r.toolchain,
		build = r.build, bundle = r.bundle, tree = r.stage.tree_digest, icon = r.icon,
		source_digest = r.source_snapshot, toolchain_digest = r.toolchain_snapshot,
		version = r.stage.version, revision = r.revision, soko_revision = r.soko_revision, target = r.target,
		build_number = r.stage.build_number, minimum_build_number = r.floor, dependencies = r.dependencies,
	}
	for role in dd.Role {
		a := &r.arguments[role]
		if a.count == 0 || a.count > IMAGE_APPROVAL_ARG_MAX do return {}, .Record
		e.arguments[role] = a.words[:int(a.count)]
	}
	return e, .None
}
