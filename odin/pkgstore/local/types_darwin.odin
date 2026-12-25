#+build darwin
// Package pkgstore_local performs the effects of the local package store:
// descriptor filesystem work, the lockfile and receipts, Hako SQLite
// reconciliation and workflow execution through runhost. Package validation is
// an injected service, so this package does not import pkgcli.
package pkgstore_local

import store "../../pkgstore"
import reg "../../pkgregistry"

// Parsed command input. Every string is borrowed for the call.
Options :: struct {
	verb:            store.Verb,
	target:          string, // source, package name or path, "" when absent
	scope:           string, // "project", "user" or for sync "all"
	locked:          bool,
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

// Canonical absolute paths. home and db_path may be empty.
Env :: struct {
	cwd, home, db_path: string,
}

Validated :: struct {
	name, version, digest: string,
}

// The existing validated package service and the GitHub download. A non-empty
// string is a refusal. Results are allocated with the allocator current at the
// call.
Services :: struct {
	ctx:          rawptr,
	validate:     proc(ctx: rawptr, path: string) -> (Validated, string),
	verify_scope: proc(ctx: rawptr, scope: string) -> string,
	// Writes one repository snapshot to the new file path. revision "" follows
	// the branch of source. "" means the file is complete. nil means GitHub
	// sources are unavailable. source borrows for the call.
	github:       proc(ctx: rawptr, source: reg.Github_Source, revision, path: string) -> string,
}

// Both streams are owned by the allocator given to run.
Outcome :: struct {
	code:     int,
	out, err: string,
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
