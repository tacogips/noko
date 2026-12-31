// Shared authority for native social, video and advertising connectors.
package connector_socialauth

import "core:mem"
import "core:time"
import auth "../auth"
import secret "../secret"

Family :: enum u8 {
	Invalid, X, YouTube, Threads, Instagram, TikTok_Business,
	Google_Marketing, Google_Analytics, Meta_Marketing,
}

Profile :: enum u8 {
	Invalid,
	// Google profiles preserve their on-disk index codes (9–22).
	YouTube_Reader = 9, YouTube_Writer,
	Ads_Reader, Ads_Writer, Ads_Deleter, Ads_Admin,
	AdSense_Reader, AdMob_Reader, AdMob_Writer, Analytics_Data_Reader, Search_Console_Reader,
	Analytics_Reader, Analytics_Writer, Analytics_Admin,
	X_Reader, X_Writer, X_App,
	Threads_Reader, Threads_Writer, Threads_App, Threads_Webhook,
	Instagram_Facebook_Reader, Instagram_Facebook_Writer,
	Instagram_Reader, Instagram_Writer, Instagram_OEmbed, Instagram_Webhook,
	TikTok_Reader, TikTok_Writer,
	Meta_Reader, Meta_Writer, Meta_Deleter,
}

Origin :: enum u8 {
	Invalid, X, Twitter, YouTube, Threads, Instagram, Facebook, TikTok,
	Google_Ads, AdSense, AdMob, Analytics_Data, Search_Console, Analytics_Admin, Tag_Manager, Instagram_Upload, X_Legacy_Upload,
}

// The only slot exposed to an executor is the credential for its approved
// audience. OAuth refresh and client credentials stay inside account management.
Credential_Kind :: enum u8 {
	Invalid, Bearer, OAuth1, Application, App_Secret, Webhook_Secret, Signing_Secret,
}

Operation :: distinct u16

// Produced by an installed family spec. Both the nonzero ID and canonical name
// must match the spec for this exact role and origin. Legacy aliases are lowered
// by the family before they enter this package.
Right :: struct {
	id: Operation,
	name: string,
}

Catalog :: proc(profile: Profile, origin: Origin, right: Right) -> bool
Scopes_Check :: proc(profile: Profile, origin: Origin, credential: Credential_Kind,
                     right: Right, scopes: string) -> bool

Limits :: struct {
	request_bytes, response_bytes, file_bytes: u64,
	requests, seconds: u32,
}

Policy :: struct {
	version: u16,
	profile: Profile,
	origin: Origin,
	credential: Credential_Kind,
	account, owner, issuer, subject, client, scopes: string,
	rights: []Right,
	targets, roots: []string,
	limits: Limits,
}

POLICY_VERSION :: 1
POLICY_BYTES :: 16 * 1024
ID_BYTES :: 512

// The caller supplies one explicitly granted right per need. Empty target and
// file_root select the explicit empty entry in the policy.
Need :: struct {
	profile: Profile,
	origin: Origin,
	credential: Credential_Kind,
	account: string,
	right, grant: Right,
	target, file_root: string,
	limits: Limits,
}

// Owned, with one allocator. Move it or borrow by pointer.
Binding :: struct {
	valid: bool,
	need: Need,
	identity: Identity,
	summary: auth.Summary,
	allocator: mem.Allocator,
}

// The validated access secret belongs to this object.
Lease :: struct {
	value: auth.Lease,
}

// Host-trusted hooks. live may inspect the host before taking the account lock.
// active is nonblocking and cannot recursively enter auth or host liveness.
// A nil hook grants no access. All pointers are borrowed synchronously.
Gate :: struct {
	ctx: rawptr,
	live, active: proc(rawptr) -> bool,
	deadline: time.Tick,
}

Identity :: struct {
	issuer, subject, client, scopes: string,
}

// The provider verifier checks returned identity, credential type and
// expiration over a fixed, authorized endpoint. True requires an exact match.
Verify :: proc(ctx: rawptr, expected: Identity, kind: Credential_Kind, credential: secret.Secret, expires_at: i64) -> bool

// A provider callback can return a new token but cannot change the policy or
// pick another credential. Refresh is followed by Verify before persistence.
Provider :: struct {
	ctx: rawptr,
	verify: Verify,
	refresh: auth.Refresh_Proc,
}

Env :: struct {
	store: ^auth.Store,
	owner: string,
	catalog: Catalog,
	scopes_allow: Scopes_Check, // required for provider-specific scope sets
	now: proc(rawptr) -> i64,
	clock_ctx: rawptr,
	gate: Gate,
	provider: Provider,
}

Profile_Info :: struct {
	family: Family,
	service, subject, scopes: string,
}

Auth_Help :: `auth login --account ALIAS --role ROLE    Approve a policy and import or sign in through the private host channel.
auth status --account ALIAS --role ROLE   Inspect the selected account and role.
auth refresh --account ALIAS --role ROLE  Refresh where the provider supports it.
auth logout --account ALIAS --role ROLE   Revoke local access for the observed login.
Auth runs outside saved steps. A new login or refreshed generation requires new operation approval.
`
