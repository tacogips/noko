#+vet explicit-allocators
package desktopimage

import dd "../desktopdelivery"
import "core:mem"

IMAGE_MANIFEST_FORMAT :: "noko.desktop.image.v1"
IMAGE_MANIFEST_MAX_BYTES :: dd.MAX_RECORD_BYTES
IMAGE_IDENTIFIER_MAX_BYTES :: 128
IMAGE_SIGNER_MAX_BYTES :: 256
IMAGE_ASSET_MAX_BYTES :: len("noko-app-") + dd.MAX_VERSION_BYTES + len("-darwin-arm64.dmg")

Manifest_Namespace :: enum u8 { Invalid, Release, Fixture }
Manifest_Request :: struct {
	namespace: Manifest_Namespace,
	request: dd.Digest,
	attempt: dd.ID,
	build: dd.Build_Pin,
	bundle: dd.Bundle_Pin,
	stage_tree, policy: dd.Digest,
	revision, version, target: string,
	build_number: u64,
}

Code_Target :: enum u8 { Storage, CLI, Main, Outer, Image }
Image_Ticket_Layout :: enum u8 { Invalid, Embedded }
Signing_Trust :: enum u8 { Invalid, Developer_ID_Application }
Effective_Entitlements :: enum u8 { Invalid, Empty }
Check_Verdict :: enum u8 { Invalid, Passed }
Assessment_Kind :: enum u8 { Invalid, Execute, Open_Primary_Signature }

// Supply this view from the independently approved policy. The adapter owns
// binding the digest to the exact policy bytes, native tool and trust anchors.
Manifest_Policy :: struct {
	digest, leaf: dd.Digest,
	trust: Signing_Trust,
	domains: dd.Domains_Choice,
	signer, team: string,
	identifiers: [Code_Target]string,
	entitlements: [Code_Target]dd.Digest,
	app_layout: Inventory_Layout,
	image_layout: Image_Ticket_Layout,
}
Manifest_Authority :: struct {
	request: Manifest_Request,
	policy: Manifest_Policy,
}

Image_Measurement :: struct { length: u64, digest: dd.Digest }
Submission_Kind :: enum u8 { Invalid, App_Zip, Signed_Image }
Submission_Verdict :: enum u8 { Invalid, Accepted }

// Retain each tuple outside the candidate. Bind input bytes to the actual
// invocation by independently comparing the held input before and after it.
Image_Submission :: struct {
	request: dd.Digest,
	attempt, id: dd.ID,
	kind: Submission_Kind,
	input: Image_Measurement,
	verdict: Submission_Verdict,
}
Manifest_Submissions :: struct { app, image: Image_Submission }

Signature_Observation :: struct {
	target: Code_Target,
	signer, team, identifier: string,
	leaf, entitlements, subject: dd.Digest,
	trust: Signing_Trust,
	effective: Effective_Entitlements,
	timestamp: Check_Verdict,
	hardened: bool,
}
Ticket_Observation :: struct {
	submission: dd.ID,
	subject: dd.Digest,
	validation: Check_Verdict,
}
Assessment_Observation :: struct {
	kind: Assessment_Kind,
	subject: dd.Digest,
	verdict: Check_Verdict,
}

// The app subject is inventory_subject, computed from the fresh signed,
// stapled walk. The image subject is the final DMG digest. For code observations
// the three executable subjects are their own final digests, outer is the app
// subject and image is the DMG subject. Take fresh observations after stapling,
// including during verification of the read-only mounted app.
Manifest_Observations :: struct {
	inventory: Final_Inventory,
	signatures: [Code_Target]Signature_Observation,
	app_ticket, image_ticket: Ticket_Observation,
	app_assessment, image_assessment: Assessment_Observation,
	asset: string,
	image: Image_Measurement,
	sidecar: dd.Digest,
}
Image_Manifest :: struct {
	request: Manifest_Request,
	app_layout: Inventory_Layout,
	image_layout: Image_Ticket_Layout,
	submissions: Manifest_Submissions,
	observations: Manifest_Observations,
}

@(private)
manifest_lower_hex :: proc(c: u8) -> bool {
	return (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')
}

@(private)
manifest_token :: proc(s: string, bound: int) -> bool {
	if len(s) == 0 || len(s) > bound do return false
	for c in transmute([]u8)s {
		if !(c >= '0' && c <= '9') && !(c >= 'a' && c <= 'z') && !(c >= 'A' && c <= 'Z') &&
		   c != '.' && c != '-' && c != '_' {
			return false
		}
	}
	return s[0] != '.' && s[0] != '-' && s[0] != '_' && s[len(s)-1] != '.'
}

@(private)
manifest_signer_valid :: proc(s: string) -> bool {
	if len(s) == 0 || len(s) > IMAGE_SIGNER_MAX_BYTES || s[0] == ' ' || s[len(s)-1] == ' ' do return false
	for c in transmute([]u8)s {
		if c < 32 || c > 126 do return false
	}
	return true
}

@(private)
manifest_team_valid :: proc(team: string) -> bool {
	if len(team) != 10 do return false
	for c in transmute([]u8)team {
		if !(c >= 'A' && c <= 'Z') && !(c >= '0' && c <= '9') do return false
	}
	return true
}

// Preflight the separately supplied policy and admitted stage before signing.
// Passing is a compatibility and binding check. The caller owns authorization.
validate_manifest_authority :: proc(authority: ^Manifest_Authority, stage: ^dd.Bundle) -> dd.Error {
	if authority == nil do return .Invalid
	r, p := authority.request, &authority.policy
	if r.namespace != .Release && r.namespace != .Fixture do return .Authority
	if r.request == {} || r.attempt == {} || r.build.generation == {} || r.build.digest == {} ||
	   r.bundle.generation == {} || r.bundle.digest == {} || r.stage_tree == {} ||
	   r.policy == {} || r.policy != p.digest {
		return .Pin
	}
	if len(r.revision) != 40 || r.revision == "0000000000000000000000000000000000000000" do return .Invalid
	for c in transmute([]u8)r.revision {
		if !manifest_lower_hex(c) do return .Invalid
	}
	if r.target != dd.TARGET || p.domains != .None || p.trust != .Developer_ID_Application ||
	   p.image_layout != .Embedded || !inventory_layout_valid(p.app_layout) {
		return .Unsupported
	}
	if _, err := dd.short_version(r.version); err != .None || r.build_number == 0 do return .Version
	if stage == nil || stage.tree_digest != r.stage_tree || stage.build_digest != r.build.digest ||
	   stage.version != r.version || stage.build_number != r.build_number {
		return .Pin
	}
	if p.leaf == {} || !manifest_signer_valid(p.signer) || !manifest_team_valid(p.team) do return .Identity
	if p.identifiers[.Main] != dd.BUNDLE_ID || p.identifiers[.Outer] != dd.BUNDLE_ID ||
	   p.identifiers[.CLI] == p.identifiers[.Storage] ||
	   p.identifiers[.CLI] == dd.BUNDLE_ID || p.identifiers[.Storage] == dd.BUNDLE_ID {
		return .Identity
	}
	for target in Code_Target {
		if !manifest_token(p.identifiers[target], IMAGE_IDENTIFIER_MAX_BYTES) ||
		   p.entitlements[target] == {} {
			return .Identity
		}
	}
	return .None
}

@(private)
manifest_measurement_valid :: proc(m: Image_Measurement) -> bool {
	return m.length > 0 && m.length <= u64(max(i64)) && m.digest != {}
}

@(private)
manifest_submission_valid :: proc(s: Image_Submission, r: Manifest_Request, kind: Submission_Kind) -> bool {
	return s.request == r.request && s.attempt == r.attempt && s.id != {} &&
	       s.kind == kind && s.verdict == .Accepted && manifest_measurement_valid(s.input)
}

@(private)
manifest_validate :: proc(
	m: ^Image_Manifest, authority: ^Manifest_Authority, stage: ^dd.Bundle,
) -> dd.Error {
	if err := validate_manifest_authority(authority, stage); err != .None do return err
	p, o := &authority.policy, &m.observations
	if m.request != authority.request || m.app_layout != p.app_layout || m.image_layout != p.image_layout do return .Authority
	app_subject, inventory_error := inventory_subject(stage, p.app_layout, &o.inventory)
	if inventory_error != .None do return inventory_error
	if !manifest_measurement_valid(o.image) || !manifest_asset_matches(o.asset, m.request.version) do return .Image
	if !manifest_submission_valid(m.submissions.app, m.request, .App_Zip) ||
	   !manifest_submission_valid(m.submissions.image, m.request, .Signed_Image) ||
	   m.submissions.app.id == m.submissions.image.id ||
	   m.submissions.app.input.digest == m.submissions.image.input.digest ||
	   m.submissions.image.input.digest == o.image.digest ||
	   m.submissions.app.input.digest == o.image.digest {
		return .Pin
	}
	if o.app_ticket != (Ticket_Observation{m.submissions.app.id, app_subject, .Passed}) ||
	   o.image_ticket != (Ticket_Observation{m.submissions.image.id, o.image.digest, .Passed}) ||
	   o.app_assessment != (Assessment_Observation{.Execute, app_subject, .Passed}) ||
	   o.image_assessment != (Assessment_Observation{.Open_Primary_Signature, o.image.digest, .Passed}) {
		return .Identity
	}

	subjects: [Code_Target]dd.Digest
	subjects[.Outer], subjects[.Image] = app_subject, o.image.digest
	for entry in o.inventory.members[:int(o.inventory.count)] {
		if entry.kind != .Executable do continue
		switch entry.role {
		case .App: subjects[.Main] = entry.digest
		case .CLI: subjects[.CLI] = entry.digest
		case .Storage: subjects[.Storage] = entry.digest
		}
	}
	for target in Code_Target {
		s := o.signatures[target]
		if s.target != target || s.signer != p.signer || s.team != p.team ||
		   s.identifier != p.identifiers[target] || s.leaf != p.leaf || s.trust != p.trust ||
		   s.entitlements != p.entitlements[target] || s.effective != .Empty ||
		   s.timestamp != .Passed || s.subject != subjects[target] ||
		   (target != .Image && !s.hardened) {
			return .Identity
		}
	}
	checksum := manifest_checksum(o.asset, o.image.digest)
	if o.sidecar != dd.digest_bytes(checksum.bytes[:checksum.size]) do return .Pin
	return .None
}

// Construct final evidence from the admitted stage, separate acceptance
// receipts and actual observations. This operation gives no release approval.
// All text in the result borrows its respective inputs.
make_image_manifest :: proc(
	authority: ^Manifest_Authority, stage: ^dd.Bundle, submissions: Manifest_Submissions,
	observations: ^Manifest_Observations,
) -> (Image_Manifest, dd.Error) {
	if authority == nil || observations == nil do return {}, .Invalid
	m := Image_Manifest{
		request = authority.request, app_layout = authority.policy.app_layout,
		image_layout = authority.policy.image_layout, submissions = submissions,
		observations = observations^,
	}
	if err := manifest_validate(&m, authority, stage); err != .None do return {}, err
	return m, .None
}

// Allocate the canonical record once. Caller deletes the returned exact slice
// with allocator. Digest is a comparison pin and grants no authority.
encode_image_manifest :: proc(
	m: ^Image_Manifest, authority: ^Manifest_Authority, stage: ^dd.Bundle, allocator: mem.Allocator,
) -> (record: []u8, pin: dd.Digest, err: dd.Error) {
	if m == nil || authority == nil || allocator.procedure == nil do return nil, {}, .Invalid
	if invalid := manifest_validate(m, authority, stage); invalid != .None do return nil, {}, invalid
	w: Manifest_Writer
	write_image_manifest(&w, m)
	if w.bad do return nil, {}, .Bounds
	bytes, alloc_error := make([]u8, w.size, allocator)
	if alloc_error != nil do return nil, {}, .Allocation
	w = {bytes = bytes}
	write_image_manifest(&w, m)
	if w.bad || w.size != len(bytes) {
		delete(bytes, allocator)
		return nil, {}, .Bounds
	}
	return bytes, dd.digest_bytes(bytes), .None
}

// Parse one exact record using a separately supplied pin, request, policy and
// admitted stage. The result borrows record. For fresh candidate or copy
// verification, use verify_release_manifest or verify_image_manifest.
decode_image_manifest :: proc(
	record: []u8, pin: dd.Digest, authority: ^Manifest_Authority, stage: ^dd.Bundle,
) -> (Image_Manifest, dd.Error) {
	if authority == nil do return {}, .Invalid
	if len(record) > IMAGE_MANIFEST_MAX_BYTES do return {}, .Bounds
	if pin == {} || dd.digest_bytes(record) != pin do return {}, .Pin
	m, ok := read_image_manifest(record)
	if !ok do return {}, .Record
	if err := manifest_validate(&m, authority, stage); err != .None do return {}, err
	return m, .None
}

// Compare every field to fresh observations and separately retained submissions.
// The caller supplies the complete sidecar bytes, freshly measured image and
// mounted-app evidence, and owns detach, file custody and independent approval.
// Namespace must come from trusted composition; live callers use the wrapper below.
verify_image_manifest :: proc(
	record: []u8, pin: dd.Digest, authority: ^Manifest_Authority, stage: ^dd.Bundle,
	retained: Manifest_Submissions, fresh: ^Manifest_Observations, sidecar: []u8,
) -> dd.Error {
	if fresh == nil do return .Invalid
	decoded, err := decode_image_manifest(record, pin, authority, stage)
	if err != .None do return err
	if decoded.submissions != retained do return .Pin
	if decoded.observations != fresh^ do return .Stale
	checksum := manifest_checksum(fresh.asset, fresh.image.digest)
	if string(sidecar) != string(checksum.bytes[:checksum.size]) do return .Record
	return .None
}

// Live verifier entry point. Fixture namespace is refused even with a matching pin.
verify_release_manifest :: proc(
	record: []u8, pin: dd.Digest, authority: ^Manifest_Authority, stage: ^dd.Bundle,
	retained: Manifest_Submissions, fresh: ^Manifest_Observations, sidecar: []u8,
) -> dd.Error {
	if authority == nil || authority.request.namespace != .Release do return .Authority
	return verify_image_manifest(record, pin, authority, stage, retained, fresh, sidecar)
}
