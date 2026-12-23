// Package pkgpublish owns the pure rules of local Git registry publication:
// option admission, branch and push destination rules, registry selection and
// the single commit decision. It performs no I/O. Results borrow their inputs
// unless an allocator is taken.
package pkgpublish

import "core:strings"
import idx "../pkgindex"
import reg "../pkgregistry"

DEFAULT_BRANCH :: reg.DEFAULT_BRANCH
PACKAGES_FOLDER :: "packages"
RECORDS_FOLDER :: "registry"
INDEX_FILE :: "registry-index.json"

Mode :: enum u8 {
	Direct,
	Pull_Request,
}

Options :: struct {
	create_pr, dry_run, yes: bool,
	branch, pr_base:         string,
	has_branch, has_pr_base: bool,
}

mode_of :: proc(o: Options) -> Mode {
	return .Pull_Request if o.create_pr else .Direct
}

// The pull request base in pull request mode, the publication branch otherwise.
effective_branch :: proc(o: Options) -> string {
	if mode_of(o) == .Pull_Request {return o.pr_base if o.has_pr_base else DEFAULT_BRANCH}
	return o.branch if o.has_branch else DEFAULT_BRANCH
}

// The historical ASCII rule combined with the Git reference component rule.
valid_branch :: proc(branch: string) -> bool {
	if !reg.valid_branch(branch) || strings.has_prefix(branch, "-") || strings.contains(branch, "..") {return false}
	for i in 0 ..< len(branch) {
		switch branch[i] {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '/', '-', '_', '.':
		case: return false
		}
	}
	return true
}

// Only filesystem destinations may receive a push. A colon means a remote
// scheme or an scp style host.
is_local_push_destination :: proc(value: string) -> bool {
	for i in 0 ..< len(value) {
		if value[i] < 0x20 || value[i] == 0x7f {return false}
	}
	if strings.has_prefix(value, "file://") {return strings.has_prefix(value[len("file://"):], "/")}
	return value != "" && !strings.has_prefix(value, "-") && !strings.contains(value, ":")
}

// The configured row chosen by a selector. A URL selector follows the registry
// selection rules. Any other selector must equal a configured ID to match.
select_registry :: proc(rows: []reg.Row, selector: string, allocator := context.allocator) -> (row: reg.Row, found: bool, err: string) {
	if strings.contains(selector, "://") {
		selected, problem := reg.select_rows(rows, selector, allocator)
		if problem != "" {return {}, false, problem}
		if len(selected) == 0 {return {}, false, ""}
		return selected[0], true, ""
	}
	for r in rows {
		if r.id == selector {return r, true, ""}
	}
	return {}, false, ""
}

// Fields serialize in this order with the historical camelCase names.
Publication_Record :: struct {
	package_name, registry_id, source_path, checksum: string,
}

// source_path is allocated. The other fields borrow the arguments.
make_record :: proc(name, registry_id, checksum: string, allocator := context.allocator) -> Publication_Record {
	key := idx.filesystem_key(name, context.temp_allocator)
	path := strings.concatenate({PACKAGES_FOLDER, "/", key}, allocator)
	return Publication_Record{name, registry_id, path, checksum}
}

// Every value except Commit refuses or ends without a write. The order is the
// detection order and matches proofs/Publish.lean.
Decision :: enum u8 {
	Pr_Base_Without_Create_Pr,
	Live_Pr_Deferred,
	Unconfirmed,
	Invalid_Branch,
	Invalid_Source,
	Package_Id_Mismatch,
	Invalid_Registry,
	No_Local_Path,
	Dry_Run,
	Dirty_Checkout,
	Destination_Exists,
	Stale_Source,
	Not_Staged,
	Not_Flushed,
	Commit,
}

Attempt :: struct {
	pr_base_without_create_pr, create_pr, dry_run, confirmed: bool,
	valid_branch, source_valid, package_id_match:             bool,
	valid_registry_id, has_local_path:                        bool,
	captured_digest, current_digest:                          string,
	dirty_checkout, destination_exists, staged, flushed:      bool,
}

// An attempt with no adverse fact yet. Callers replace each field as they learn
// it, so an earlier stage is judged only on what has been observed.
pending_attempt :: proc(o: Options) -> Attempt {
	return Attempt {
		pr_base_without_create_pr = o.has_pr_base && !o.create_pr,
		create_pr = o.create_pr,
		dry_run = o.dry_run,
		confirmed = o.yes,
		valid_branch = valid_branch(effective_branch(o)),
		source_valid = true,
		package_id_match = true,
		valid_registry_id = true,
		has_local_path = true,
		staged = true,
		flushed = true,
	}
}

decide_commit :: proc(a: Attempt) -> Decision {
	if a.pr_base_without_create_pr {return .Pr_Base_Without_Create_Pr}
	if a.create_pr && !a.dry_run {return .Live_Pr_Deferred}
	if !a.dry_run && !a.confirmed {return .Unconfirmed}
	if !a.valid_branch {return .Invalid_Branch}
	if !a.source_valid {return .Invalid_Source}
	if !a.package_id_match {return .Package_Id_Mismatch}
	if !a.valid_registry_id {return .Invalid_Registry}
	if !a.has_local_path {return .No_Local_Path}
	if a.dry_run {return .Dry_Run}
	if a.dirty_checkout {return .Dirty_Checkout}
	if a.destination_exists {return .Destination_Exists}
	if a.captured_digest != a.current_digest {return .Stale_Source}
	if !a.staged {return .Not_Staged}
	if !a.flushed {return .Not_Flushed}
	return .Commit
}

// True while the stages reached so far give no reason to stop. A dry run stops
// with success only after every validation, so it may pass an early stage.
may_continue :: proc(d: Decision) -> bool {
	return d == .Commit || d == .Dry_Run
}

// Empty for the two decisions that are not refusals.
refusal_message :: proc(d: Decision) -> string {
	switch d {
	case .Pr_Base_Without_Create_Pr: return "--pr-base requires --create-pr"
	case .Live_Pr_Deferred: return "live pull request creation is deferred"
	case .Unconfirmed: return "publication requires --dry-run, --yes or --force"
	case .Invalid_Branch: return "invalid publication branch"
	case .Invalid_Source: return "invalid package source"
	case .Package_Id_Mismatch: return "package ID does not match the manifest"
	case .Invalid_Registry: return "invalid registry identity"
	case .No_Local_Path: return "registry has no local path; use --registry-local-path or configure localPath"
	case .Dirty_Checkout: return "registry checkout has uncommitted changes"
	case .Destination_Exists: return "package already exists in the registry"
	case .Stale_Source: return "package source changed during publication"
	case .Not_Staged: return "cannot stage the publication"
	case .Not_Flushed: return "cannot flush the publication"
	case .Dry_Run, .Commit: return ""
	}
	return "publication refused"
}
