package x

import "core:mem"
import auth "../auth"
import sa "../socialauth"
import secret "../secret"
import soc "../soceffects"
import "spec"

// Returns a binding owned by the caller. The upload alias must be separately
// granted on the upload audience and agree with the final post's principal.
account_bind_upload :: proc(env: ^sa.Env, need: sa.Need, final: ^sa.Binding,
                            a: mem.Allocator) -> (sa.Binding, auth.Status) {
	if final == nil || !final.valid || final.need.profile != .X_Writer ||
	   (final.need.origin != .X && final.need.origin != .Twitter) || final.need.credential != .OAuth1 ||
	   (spec.ID(final.need.right.id) != .create_post && spec.ID(final.need.right.id) != .reply_to_post &&
	    spec.ID(final.need.right.id) != .quote_post) ||
	   need.origin != .X_Legacy_Upload || need.credential != .OAuth1 ||
	   !account_upload_catalog(need.profile, need.origin, need.right) {return {}, .Invalid}
	bound, status := sa.bind(env, need, a)
	if status != .Ok {return {}, status}
	primary, upload := sa.binding_identity(final), sa.binding_identity(&bound)
	if primary.issuer != upload.issuer || primary.client != upload.client || primary.subject != upload.subject {
		sa.binding_destroy(&bound)
		return {}, .Conflict
	}
	return bound, .Ok
}

// Installs the signed credential on this wire. The returned owner must be
// destroyed after the synchronous exchange, while the bound lease stays live.
account_sign_upload :: proc(env: ^sa.Env, binding: ^sa.Binding, wire: ^soc.Wire,
                            a: mem.Allocator) -> (secret.Secret, bool) {
	if binding == nil || !binding.valid || env == nil || env.now == nil ||
	   binding.need.origin != .X_Legacy_Upload || binding.need.credential != .OAuth1 ||
	   wire == nil || wire.credential != nil || !soc.x_legacy_upload_shape(wire) {return nil, false}
	want: spec.Right
	switch wire.x_upload {
	case .Initialize: want = spec.secondary_right(.Media_Initialize)
	case .Append: want = spec.operation_right(.append_media_upload)
	case .Finalize: want = spec.operation_right(.finalize_media_upload)
	case .Status: want = spec.secondary_right(.Media_Status)
	case .Metadata: want = spec.operation_right(.create_media_metadata)
	case .Invalid: return nil, false
	}
	if binding.need.right != (sa.Right{sa.Operation(want.id), want.name}) {return nil, false}
	lease, acquired := sa.lease(env, binding)
	defer sa.lease_destroy(&lease)
	if acquired != .Ok {return nil, false}
	signed, ok := sign_oauth1(wire, sa.lease_secret(&lease), env.now(env.clock_ctx), a)
	if !ok {return nil, false}
	wire.credential = soc.Credential{soc.X_LEGACY_UPLOAD_HOST, "Authorization", "OAuth ", signed}
	return signed, true
}
