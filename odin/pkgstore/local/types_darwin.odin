#+build darwin
// Package pkgstore_local performs the effects of the local package store:
// descriptor filesystem work, the lockfile and receipts, Hako SQLite
// reconciliation and workflow execution through runhost. Package validation is
// an injected service, so this package does not import pkgcli.
package pkgstore_local

import store "../../pkgstore"
import reg "../../pkgregistry"
import view "../../pkgview"

// Parsed command input. Every string is borrowed for the call.
Options :: struct {
	verb:            store.Verb,
	target:          string, // source, package name or path, "" when absent
	scope:           string, // "project", "user" or for sync "all"
	locked:          bool,
	authorize_registry: bool,
	overwrite:       bool,
	no_dependencies: bool,
	dry_run:         bool,
	json:            bool,
	registry:        string,
	registry_url:    string,
	local_path:      string,
	source:          string, // --source of ci
	destination:     string,
	input:           string,
	run_store:       string,
	grant:           []string, // existing runhost grant tokens, passed unchanged
}

// The registry offer a client saw, for install_observed. Every string is borrowed
// for the call. These are the facts pkgcli.find_offer reports.
Observed_Offer :: struct {
	registry, root, directory, kind, name, version: string,
}

// Canonical absolute paths. home and db_path may be empty.
Env :: struct {
	cwd, home, db_path: string,
}

Validated :: struct {
	name, version, digest: string,
}

// One validated package directory with the very definition bytes its digest was
// computed over. Everything belongs to the allocator current at the call.
Package_Snapshot :: struct {
	using validated: Validated,
	dependencies:    []string, // sorted
	requirements:    []view.Dependency,
	workflows:       []Workflow, // sorted by id
}

Verified_Package :: struct {
	name, version: string,
	workflows:     []Workflow, // sorted by id
}

// The installations of one scope that passed verification, the lockfile they
// passed under and the definition bytes that verification read.
Scope_Evidence :: struct {
	lock_name:  string, // "" without a lockfile
	lock_bytes: []u8,
	packages:   []Verified_Package, // one per lock entry, sorted by name
}

// What one download left behind.
Download :: struct {
	problem:   string, // "" means the file is complete
	// The download failed after the file was made visible, so it may be lost in
	// a crash. Nothing tells later whether the name still holds that file.
	published: bool,
}

// The existing validated package service and the GitHub download. A non-empty
// string is a refusal. Results are allocated with the allocator current at the
// call.
Services :: struct {
	ctx:          rawptr,
	validate:     proc(ctx: rawptr, path: string) -> (Validated, string),
	// Validation that also hands out what it validated. When set, admission
	// uses its result alone and never reads the manifest or a definition again.
	// A host without it reads them after validate.
	snapshot:     proc(ctx: rawptr, path: string) -> (Package_Snapshot, string),
	verify_scope: proc(ctx: rawptr, scope: string) -> string,
	// verify_scope that also hands out what it verified. When set, sync records
	// exactly this and reads no installation itself. A host without it verifies
	// and then reads the trees.
	verified:     proc(ctx: rawptr, scope: string) -> (Scope_Evidence, string),
	// Same evidence under the caller's borrowed exclusive store guard.
	verified_held: proc(ctx: rawptr, scope: string, guard: i32) -> (Scope_Evidence, string),
	// Writes one repository snapshot to the new file path. revision "" follows
	// the branch of source. "" means the file is complete. nil means GitHub
	// sources are unavailable. source borrows for the call.
	github:       proc(ctx: rawptr, source: reg.Github_Source, revision, path: string) -> string,
	// As github, also saying whether a failed download left a visible file. When
	// set it is used instead of github. The bit needs no memory.
	github_download: proc(ctx: rawptr, source: reg.Github_Source, revision, path: string) -> Download,
	registry: reg.Service,
}

// Both streams are owned by the allocator given to run. When a stream could not
// be copied into it, or a recovery diagnosis could not be made, lost is set, err
// is a static diagnosis that says what became of the change, and out is whatever
// was still copied. Only outcome_destroy may release an Outcome.
Outcome :: struct {
	code:      int,
	out, err:  string,
	committed: bool, // the store or the database changed
	unsynced:  bool, // committed, but the database was not reconciled
	lost:      bool, // err is static text and is not released
	// The change may be partial or unconfirmed; a lost diagnosis says so first.
	recovery:  bool,
}

SCOPE_PROJECT :: "project"
SCOPE_USER :: "user"
SCOPE_ALL :: "all"

UNSYNCED_HINT :: "package store not synced to database; run 'noko package sync'"

STORE_DIRECTORY :: ".noko/packages"
USER_ROOT_DIRECTORY :: ".noko"
RUN_STORE_DIRECTORY :: ".noko/package-runs"
USER_RUN_STORE :: "package-runs"
DATABASE_NAME :: ".noko/noko.db"
GUARD_NAME :: ".packages.lock"
JOURNAL_NAME :: ".pkg-txn.json"
ADMISSIONS_NAME :: ".pkg-admissions"
LOCKFILE_NAME :: "noko-lock.json"
LEGACY_LOCKFILE_NAME :: "riela-lock.json"
MANIFEST_NAME :: "noko-package.json"
LEGACY_MANIFEST_NAME :: "riela-package.json"
DEFINITION_NAME :: "workflow.json"
DIGEST_FORMAT :: "noko-pkg-sha256-v1"
ARCHIVE_SUFFIX :: ".nokopkg"

KIND_SOURCE :: "Source"
KIND_ARCHIVE :: "Archive"
KIND_INSTALLED :: "Installed"
KIND_REGISTRY :: "Registry"
KIND_GITHUB :: "GitHub"

DOCUMENT_LIMIT :: 16 * 1024 * 1024
FILE_LIMIT :: u64(1) << 30
TOTAL_LIMIT :: u64(4) << 30
ENTRY_LIMIT :: 100_000
DEPTH_LIMIT :: 128

Paths :: struct {
	scope, store_root, lock_root: string,
}
