package desktopdelivery

// This package describes offline delivery. Platform adapters own every descriptor,
// clock, grant channel, file read and effect. All views borrow for the call unless
// an operation explicitly places its result in the caller's arena.
MAX_RECORD_BYTES :: 256 * 1024
MAX_ICON_BYTES :: 16 * 1024 * 1024
MAX_IMAGE_BYTES :: 512 * 1024 * 1024
MAX_VERSION_BYTES :: 128
BUNDLE_NAME :: "Noko.app"
BUNDLE_ID :: "com.tacogips.noko.app"
MINIMUM_OS :: "14.0"
BUNDLE_MEMBER_COUNT :: 8
MAX_CHANGES :: 12

Digest :: [32]u8
ID :: [16]u8
Build_Pin :: struct { generation: ID, digest: Digest }
Bundle_Pin :: struct { generation: ID, digest: Digest }

Error :: enum {
	None, Invalid, Bounds, Allocation, Version, Metadata, Icon, Image,
	Record, Pin, Membership, Identity, Stale, Busy, Authority,
	Recovery_Required, Unsupported, IO, Cancelled, Timeout,
}
Decision :: enum {
	Invalid, Allow, Malformed, Mismatch, Stale, Busy, Unauthorized, Recovery_Required,
}
Role :: enum { App, CLI, Storage }
Member_Kind :: enum { Invalid, Directory, Executable, Plist, Icon }
Member :: struct {
	name: string, // Relative to Noko.app for bundles. A single role leaf for builds.
	kind: Member_Kind,
	role: Role,   // App (zero) for all non-executable members.
	mode: u16,
	length: u64,
	digest: Digest,
}
Observed :: Member

Build_Mode :: enum { Invalid, Check, Release }
Dependency :: struct { name: string, identity: Digest }
Build_Request :: struct { version: string, build_number: u64 }
Build :: struct {
	version: string,
	build_number: u64,
	revision: string,
	source: Digest,
	compiler: Digest,
	mode: Build_Mode,
	target: string,
	dependencies: []Dependency, // Strictly byte-sorted names.
	arguments: [Role][]string,  // Each argv in the original execution order.
	members: [Role]Member,
}
Metadata :: struct {
	icon: []u8, // Reviewed ICNS bytes, supplied independently of the candidate tree.
	icon_digest: Digest, // Independently pinned reviewed asset digest.
}
Bundle :: struct {
	build_digest: Digest,
	version: string,
	build_number: u64,
	members: [BUNDLE_MEMBER_COUNT]Member,
	tree_digest: Digest,
}

Signing_Mode :: enum { Invalid, Unprovisioned, Developer_ID_Plan }
Domains_Choice :: enum { Invalid, None, Configured }
Origin :: distinct string
Signing_Intent :: struct {
	mode: Signing_Mode,
	identity_ref, team_id, bundle_id, notary_profile: string,
	domains: Domains_Choice,
	origin: Origin,
	application_id: string,
}
Entitlement_Type :: enum { Invalid, Array, Other }
Entitlement_View :: struct {
	present: bool,
	kind: Entitlement_Type,
	all_strings: bool,
	strings: []string,
}
Provisioning :: enum { Invalid, Unprovisioned, Plan_Only }
Tool :: enum { Invalid, Codesign, Ditto, Notarytool, Stapler, Hdiutil, Spctl, SHA256 }
Action_Kind :: enum {
	Invalid, Sign_Storage, Sign_CLI, Sign_App_Executable, Sign_App,
	Verify_Storage, Verify_CLI, Verify_App_Executable, Verify_App,
	Zip_App, Notarize_App, Staple_App, Validate_App, Create_DMG,
	Sign_DMG, Notarize_DMG, Staple_DMG, Validate_DMG, Assess_DMG, Checksum_DMG,
}
Action :: struct { kind: Action_Kind, tool: Tool, arguments: []string }
Plan :: struct {
	provisioning: Provisioning,
	passkeys_available: bool,
	bundle_digest: Digest,
	artifact_name: string,
	entitlements: []u8,
	actions: []Action,
}
Cask_Kind :: enum { Invalid, Legacy_Tar, Planned_DMG }
Artifact :: struct { version: string, digest: Digest, finalized: bool }

Verb :: enum { Invalid, Help, Build, Stage, Inspect, Status, Package, Install, Rollback, Uninstall, Recover }
Root_ID :: struct { device, inode: u64 }
Slot :: enum { None, Current, Previous, Candidate, Retired_Current, Retired_Previous }
Tree :: struct {
	id: Root_ID,
	pin: Bundle_Pin,
}
State :: struct {
	root: Root_ID,
	sequence: u64,
	current, previous: Bundle_Pin, // A zero pin means explicit absence.
}
Request :: struct {
	verb: Verb,
	build_request: Build_Request,
	build: Build_Pin,
	bundle: Bundle_Pin,
	signing_file: string,
	dry_run: bool,
	expect: State,
	transaction: ID,
	review: Digest, // Zero requests preview; an apply must supply the exact review.
}
Journal :: struct {
	transaction: ID,
	verb: Verb,
	before: State,
	prior_transaction: ID,
	prior_review: Digest,
	old_current, old_previous, candidate: Tree, // The pin is fixed at intent; the ID is recorded before copy publication.
	review: Digest, // Digest of the original reviewed changes.
	// A cleanup bit records durable authorization for that exact slot/tree.
	// The adapter journals verified per-member cleanup and confirms observed
	// absence before dropping this intent. No replacement is authorized.
	cleanup_started: bit_set[Slot],
	profile_compatible: bool, // Durable evidence for a reviewed upgrade.
}
Receipt :: struct {
	state: State,
	current, previous: Root_ID,
	transaction: ID,
	review: Digest,
	resolution: Resolution, // Last reviewed recovery, retained before clearing intent.
}
Resolution :: struct {
	transaction: ID,
	review: Digest,
	sequence: u64,
	committed: bool,
}
Snapshot :: struct {
	state: State,
	receipt_current, receipt_previous: Root_ID,
	receipt_transaction: ID, // Last committed transaction, retained on removal.
	receipt_review: Digest,
	resolution: Resolution,
	journal: Journal,
	slots: [Slot]Tree, // Only independently inspected trees; {} is confirmed absent.
	// A partial retirement is reportable only after validating recorded identity
	// and membership progress. Unknown contents are an observation failure.
	partial_cleanup: bit_set[Slot],
	incomplete_candidate: bool, // Adapter has an owned but incompletely copied candidate.
	active_transaction: ID, // Set only by the invocation that created this intent under lock.
	recovery_start: Recovery_Start, // In-memory observation held under that same lock.
	now: u64, // Monotonic clock in the launcher's grant domain.
	caller, run: ID,
	profile_compatible: bool, // Independently observed for the requested upgrade.
	custody: bool, // Adapter holds the lock and exclusive offline lifecycle custody.
	fenced: bool, // Adapter could not confirm durability or an observation.
}
// Capture once after checking a recovery review under the same uninterrupted
// lock. Leave zero on a new invocation. The policy checks subsequent progress
// against this starting observation and the original reviewed effects.
Recovery_Start :: struct {
	transaction: ID,
	slots: [Slot]Tree,
	cleanup_started, partial_cleanup: bit_set[Slot],
	incomplete_candidate: bool,
}
Grant :: struct {
	caller, run, nonce: ID,
	root: Root_ID,
	verb: Verb,
	sequence: u64,
	source, desired: Bundle_Pin,
	transaction: ID,
	review: Digest,
	deadline: u64,
	// Adapter checks a trusted fresh grant under lock and consumes its nonce
	// once before performing any effect. Pure policy does not own a nonce store.
	verified: bool,
}
Effect :: enum {
	Invalid, Preview, Complete, Copy_Candidate, Write_Intent, Move_Exclusive,
	Swap, Publish_Receipt, Start_Cleanup, Remove_Tree, Clear_Intent,
}
Change :: struct {
	effect: Effect,
	source, destination: Slot,
	before_source, before_destination: Tree,
}
Step :: struct {
	change: Change,
	review: Digest,
	preview: [MAX_CHANGES]Change,
	preview_count: int,
	transaction: ID,
	next_state: State,
	next_current, next_previous: Root_ID,
	intent: Journal,
	resolution: Resolution,
}
Publication :: enum { Invalid, Unchanged, Committed, Recovery_Required }
Outcome :: struct {
	decision: Decision,
	primary, cleanup: Error,
	publication: Publication,
	transaction: ID,
	remaining: bit_set[Slot],
	state: State,
}

// Maintainer help is safe to render before opening descriptors or reading HOME.
USAGE :: `noko-desktop-delivery
  --help
  build --version V --build-number N
  stage --build PIN
  inspect --bundle PIN
  status
  package --bundle PIN --dry-run --signing FILE
  install --bundle PIN --expect STATE [--apply DIGEST]
  rollback --previous PIN --expect STATE [--apply DIGEST]
  uninstall --expect STATE [--apply DIGEST]
  recover --transaction ID --expect STATE [--apply DIGEST]

Package produces a dry plan. NOKO_PACKAGING_DRY_RUN=1 also enables the dry plan.
Install, rollback, uninstall and recover preview changes by default. Applying
changes requires the matching review digest and a fresh offline launcher grant.
`
