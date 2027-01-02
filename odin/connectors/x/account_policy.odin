package x

import sa "../socialauth"
import "spec"

// The extension is for exact upload-phase rights on the dedicated audience.
// A legacy upload alias cannot authorize a general X API operation.
account_upload_catalog :: proc(p: sa.Profile, origin: sa.Origin, right: sa.Right) -> bool {
	if origin != .X_Legacy_Upload || !spec.right_valid({u16(right.id), right.name}) {return false}
	if p == .X_Reader {return right.id == sa.Operation(spec.Secondary_Right.Media_Status)}
	if p != .X_Writer {return false}
	#partial switch spec.ID(right.id) {
	case .upload_media, .append_media_upload, .finalize_media_upload, .create_media_metadata: return true
	}
	return right.id == sa.Operation(spec.Secondary_Right.Media_Initialize)
}

// Use these Env hooks for account management and upload aliases. The public
// command catalog still owns ordinary routing and remains unchanged here.
account_catalog :: proc(p: sa.Profile, origin: sa.Origin, right: sa.Right) -> bool {
	return account_upload_catalog(p, origin, right) if origin == .X_Legacy_Upload else catalog(p, origin, right)
}

account_scopes_allow :: proc(p: sa.Profile, origin: sa.Origin, credential: sa.Credential_Kind,
                             right: sa.Right, scopes: string) -> bool {
	return account_catalog(p, origin, right) && account_scope_requirements(p, origin, credential, right, scopes)
}

// Call after the family catalog checks exact role, audience and right.
// Product access is a separately verified right in the attested policy.
// These are the base OAuth scopes. Unknown operations are denied.
account_scope_requirements :: proc(p: sa.Profile, origin: sa.Origin, credential: sa.Credential_Kind,
                                   right: sa.Right, scopes: string) -> bool {
	if !spec.right_valid({u16(right.id), right.name}) {return false}
	if origin == .X_Legacy_Upload {
		if credential != .OAuth1 || !account_upload_catalog(p, origin, right) {return false}
	} else if origin != .X && origin != .Twitter {return false}
	id := spec.ID(right.id)
	rules := id == .update_stream_rules || right.id == sa.Operation(spec.Secondary_Right.Rules_Validate)
	if p == .X_App {return rules && credential == .Application && scope(scopes, "tweet.write")}
	if (p != .X_Reader && p != .X_Writer) || (credential != .Bearer && credential != .OAuth1) ||
	   !scope(scopes, "tweet.read") || !scope(scopes, "users.read") {return false}
	if right.id == sa.Operation(spec.Secondary_Right.Media_Status) {return p == .X_Reader}
	if right.id == sa.Operation(spec.Secondary_Right.Media_Initialize) || rules {
		return p == .X_Writer && scope(scopes, "tweet.write")
	}
	if p == .X_Reader {
		#partial switch id {
		case .account_me, .posts, .search_posts, .following_timeline, .stream_sample, .stream_filtered, .collect: return true
		}
		#partial switch spec.Secondary_Right(right.id) {
		case .Cache_Author_Read, .Cache_Author_Write, .Cache_Usage_Read, .Cache_Usage_Write, .Memory_Read: return true
		}
		return false
	}
	required := spec.writer_scope(id)
	return required != "" && scope(scopes, required)
}
