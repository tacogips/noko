#+build darwin
// The eight public operations.
package pkgstore_local

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import vmem "core:mem/virtual"
import "core:strings"
import "core:sys/posix"
import store "../../pkgstore"
import reg "../../pkgregistry"
import view "../../pkgview"

@(private)
scope_paths :: proc(env: Env, scope: string) -> (Paths, string) {
	switch scope {
	case SCOPE_PROJECT:
		return Paths{scope, join(env.cwd, STORE_DIRECTORY), env.cwd}, ""
	case SCOPE_USER:
		if env.home == "" {return {}, "home directory is unavailable"}
		return Paths{scope, join(env.home, STORE_DIRECTORY), join(env.home, USER_ROOT_DIRECTORY)}, ""
	}
	return {}, "scope must be project or user"
}

// The directory holding the registry configuration of one scope.
@(private)
config_root :: proc(env: Env, scope: string) -> string {
	return env.home if scope == SCOPE_USER else env.cwd
}

@(private)
report :: proc(o: Options, command, verb_text: string, entries: []Entry) -> string {
	b := strings.builder_make()
	if !o.json {
		for e in entries {fmt.sbprintf(&b, "%s %s %s %s\n", verb_text, e.name, e.version, e.digest)}
		return strings.to_string(b)
	}
	list := make(json.Array)
	for e in entries {
		item := make(json.Object)
		item["name"] = json.String(e.name)
		item["version"] = json.String(e.version)
		item["digest"] = json.String(e.digest)
		if e.revision != "" {item["revision"] = json.String(e.revision)}
		append(&list, item)
	}
	root := make(json.Object)
	root["command"] = json.String(command)
	root["dryRun"] = json.Boolean(o.dry_run)
	root["packages"] = list
	return strings.concatenate({canonical(root), "\n"})
}

// Reconcile after a committed store change. A failure leaves the database
// behind the lockfile, which installed runs refuse.
@(private)
sync_after :: proc(w: ^Work, paths: Paths) -> string {
	if _, problem := sync_scope(w, paths); problem != "" {
		w.unsynced = true
		warning := fmt.aprintf("package: store committed; database not synced: %s\n", problem)
		return warning if warning != "" else "package: store committed; database not synced\n"
	}
	return ""
}

@(private)
Result :: struct {
	out, warning, err: string,
}

@(private)
refuse :: proc(reason: string) -> Result {
	return {err = reason}
}

// An installed tree that still matches its pin.
@(private)
installed_intact :: proc(w: ^Work, paths: Paths, e: Entry) -> bool {
	found, refused := w.services.validate(w.services.ctx, join(paths.store_root, view.installed_key(e.name)))
	return refused == "" && found.name == e.name && found.version == e.version && found.digest == e.digest
}

@(private)
OFFER_CHANGED :: "package offer changed since it was shown"

// The candidate of a guarded install. It is the one the ordinary registry selection
// makes, and only if registry, root, directory, kind, name and version are still the
// observed ones. There is no other source to fall back to.
// This service installs workflow packages only: admission refuses every other
// manifest kind. So the observed and the listed kind must both be that kind, and the
// manifest is not read a second time: the digest and the files come from the one
// admitted sample.
@(private)
observed_candidate :: proc(w: ^Work, o: Options, paths: Paths) -> (c: Candidate, err: string) {
	seen := w.observed^
	roots, problem := registry_roots(w, o, config_root(w.env, paths.scope))
	if problem != "" {return c, problem}
	selected: Index_Selection
	candidate, listed, refused := discover(w, roots, seen.name, &selected)
	if refused != "" {return c, refused}
	if !listed {return c, strings.concatenate({"package not found in offline registry: ", seen.name})}
	listed_kind, listed_known := offer_kind(selected.record)
	listed_version := text_member(selected.record, "version")
	if seen.kind != ADMITTED_KIND || !listed_known || listed_kind != ADMITTED_KIND {return c, OFFER_CHANGED}
	if candidate.registry != seen.registry || selected.root != seen.root || selected.directory != seen.directory || listed_version != seen.version {
		return c, OFFER_CHANGED
	}
	if seen.version != "" && candidate.version != seen.version {return c, OFFER_CHANGED}
	return candidate, ""
}

// The kind of every package the admission of this service accepts.
@(private)
ADMITTED_KIND :: "workflow"

@(private)
root_candidate :: proc(w: ^Work, o: Options, paths: Paths) -> (c: Candidate, err: string) {
	if w.observed != nil {return observed_candidate(w, o, paths)}
	if o.target == "" {return c, "expected one package source"}
	if o.authorize_registry {
		candidate, found, refused := release_discover(w, paths, o.registry, o.target)
		if refused != "" {return c, refused}
		if !found {return c, "package not found in selected registry"}
		return candidate, ""
	}
	if remote_source(o.target) {
		source, ok := reg.parse_github(o.target)
		if !ok {return c, "invalid GitHub package URL"}
		return admit_github(w, source, "")
	}
	path := lexical(w.env.cwd, o.target)
	_, found := path_kind(path)
	configured := o.registry != "" || o.registry_url != "" || o.local_path != ""
	if !configured && found == .Found {return admit_path(w, path)}
	if !view.valid_package_name(o.target) {return c, strings.concatenate({"package path not found: ", path})}
	roots, problem := registry_roots(w, o, config_root(w.env, paths.scope))
	if problem != "" {return c, problem}
	candidate, listed, refused := discover(w, roots, o.target)
	if refused != "" {return c, refused}
	if !listed {return c, strings.concatenate({"package not found in offline registry: ", o.target})}
	return candidate, ""
}

// What can be refused about a remote address before anything is downloaded.
@(private)
remote_refusal :: proc(w: ^Work, o: Options, paths: Paths) -> string {
	source, ok := reg.parse_github(o.target)
	if !ok {return "invalid GitHub package URL"}
	if journal_pending(paths) {return "package store has an interrupted transaction"}
	lock, lock_problem := read_lockfile(paths.lock_root)
	if lock_problem != "" {return lock_problem}
	reference := reg.github_reference(source)
	for e in lock.entries {
		if e.source_kind == KIND_GITHUB && e.reference == reference && !o.overwrite {
			return fmt.aprintf("package %s is already installed; use --overwrite", e.name)
		}
	}
	return ""
}

// command names the verb in the report: "install" or "checkout".
@(private)
install :: proc(w: ^Work, o: Options, paths: Paths, command: string) -> Result {
	before_release: Lockfile
	if o.authorize_registry {
		if journal_pending(paths) {return refuse("package store has an interrupted transaction")}
		before, err := read_lockfile(paths.lock_root)
		if err != "" {return refuse(err)}
		before_release = before
		if !complete(w) {return refuse(OUT_OF_MEMORY)}
		if _, installed := find_entry(before, o.target); installed && !o.overwrite {
			return refuse(fmt.aprintf("package %s is already installed; use --overwrite", o.target))
		}
	}
	if remote_source(o.target) {
		if refused := remote_refusal(w, o, paths); refused != "" {return refuse(refused)}
	}
	root, problem := root_candidate(w, o, paths)
	if problem != "" {return refuse(problem)}
	if journal_pending(paths) {return refuse("package store has an interrupted transaction")}
	lock, lock_problem := read_lockfile(paths.lock_root)
	if lock_problem != "" {return refuse(lock_problem)}
	if o.authorize_registry && (lock.name != before_release.name || string(lock.bytes) != string(before_release.bytes)) {
		return refuse("package store changed; retry")
	}

	if o.authorize_registry && !o.no_dependencies && !locked_dependency_agrees(root, lock) {
		return refuse("locked dependency does not match its registry selector")
	}
	acquired := make([dynamic]Candidate)
	if n, err := append(&acquired, root); err != nil || n != 1 {return refuse("cannot allocate install plan")}
	if !o.no_dependencies {
		nodes := make([dynamic]store.Node)
		if n, err := append(&nodes, store.Node{root.name, root.dependencies}); err != nil || n != 1 {return refuse("cannot allocate install plan")}
		queue := make([dynamic]string)
		if n, err := append(&queue, ..root.dependencies); err != nil || n != len(root.dependencies) {return refuse("cannot allocate install plan")}
		roots: []Registry_Root
		roots_problem: string
		if !o.authorize_registry {roots, roots_problem = registry_roots(w, o, config_root(w.env, paths.scope))}
		for at := 0; at < len(queue); at += 1 {
			name := queue[at]
			known := false
			for n in nodes {
				if n.name == name {known = true}
			}
			if known {continue}
			// A verified installed dependency is satisfied and never rewritten.
			if e, locked := find_entry(lock, name); locked {
				if !installed_intact(w, paths, e) {return refuse(fmt.aprintf("installed dependency is damaged: %s", name))}
				if n, err := append(&nodes, store.Node{name, e.dependencies}); err != nil || n != 1 {return refuse("cannot allocate install plan")}
				if n, err := append(&queue, ..e.dependencies); err != nil || n != len(e.dependencies) {return refuse("cannot allocate install plan")}
				continue
			}
			if roots_problem != "" {return refuse(roots_problem)}
			found: Candidate
			listed: bool
			refused: string
			if o.authorize_registry {
				found, listed, refused = release_discover(w, paths, o.registry, name)
			} else {
				found, listed, refused = discover(w, roots, name)
			}
			if refused != "" {return refuse(refused)}
			if !listed {return refuse(fmt.aprintf("missing dependency: %s", name))}
			if o.authorize_registry && !locked_dependency_agrees(found, lock) {
				return refuse("locked dependency does not match its registry selector")
			}
			if n, err := append(&acquired, found); err != nil || n != 1 {return refuse("cannot allocate install plan")}
			if n, err := append(&nodes, store.Node{name, found.dependencies}); err != nil || n != 1 {return refuse("cannot allocate install plan")}
			if n, err := append(&queue, ..found.dependencies); err != nil || n != len(found.dependencies) {return refuse("cannot allocate install plan")}
		}
		order, reason := store.dependency_order(nodes[:], root.name)
		if reason == .Dependency_Cycle {return refuse("package dependency cycle")}
		if reason != .None {return refuse("missing dependency")}
		// Dependencies are published before the packages that name them.
		sorted := make([dynamic]Candidate)
		for name in order {
			for c in acquired {
				if c.name == name {
					if n, err := append(&sorted, c); err != nil || n != 1 {return refuse("cannot allocate install plan")}
				}
			}
		}
		if len(sorted) != len(acquired) {return refuse("incomplete install plan")}
		acquired = sorted
	}

	_, installed := find_entry(lock, root.name)
	outcome, reason := store.decide({verb = .Install, lock_valid = true, installed = installed, overwrite = o.overwrite, dependencies_present = true})
	if outcome != .Committed {
		if reason == .Already_Installed {return refuse(fmt.aprintf("package %s is already installed; use --overwrite", root.name))}
		return refuse("install refused")
	}
	upserts, upsert_err := make([]Upsert, len(acquired))
	if upsert_err != nil {return refuse("cannot allocate install plan")}
	entries, entry_err := make([]Entry, len(acquired))
	if entry_err != nil {return refuse("cannot allocate install plan")}
	for c, i in acquired {
		e := new_entry(c.name, c.version, c.digest, c.registry, c.source_kind, c.reference, c.dependencies, c.revision, c.branch, c.archive_digest)
		upserts[i] = Upsert{c, e, .Replace if c.name == root.name && installed else .Create}
		entries[i] = e
	}
	// The report comes from the same plan and exists before anything changes.
	text := report(o, command, "installed", entries)
	if failed := commit(w, paths, {before = lock, upserts = upserts}); failed != "" {return refuse(failed)}
	return {out = text, warning = sync_after(w, paths)}
}

// Whether typed names the locked source of e.
@(private)
names_source :: proc(w: ^Work, e: Entry, typed: string) -> bool {
	if registry_release(e) {return typed == e.reference}
	if e.source_kind == KIND_GITHUB {
		source, ok := reg.parse_github(typed)
		return ok && reg.github_reference(source) == e.reference
	}
	return lexical(w.env.cwd, typed) == e.reference
}

// Whether the pin selectors of this command agree with the locked source.
@(private)
selectors_agree :: proc(w: ^Work, o: Options, paths: Paths, e: Entry) -> bool {
	if o.source != "" && !names_source(w, e, o.source) {return false}
	if o.registry != "" && o.registry != e.registry {return false}
	if o.local_path != "" && !within(lexical(w.env.cwd, o.local_path), e.reference) {return false}
	if o.registry_url != "" {
		rows, problem := registry_rows(config_root(w.env, paths.scope))
		if problem != "" {return false}
		matched := false
		for row in rows {
			if row.id == e.registry && row.url == o.registry_url {matched = true}
		}
		if !matched {return false}
	}
	return true
}

// Acquire the locked source of one entry again. pinned asks for the locked
// commit of a GitHub source; otherwise the newest commit of its branch.
@(private)
reacquire :: proc(w: ^Work, paths: Paths, e: Entry, pinned: bool) -> (c: Candidate, err: string) {
	if registry_release(e) {
		request := reg.locked_release(e.registry, e.name, e.version, e.reference, e.archive_digest, w.release.generation)
		candidate, problem := acquire_release(w, request)
		if problem == "" && !authorized_dependencies(candidate, request.row, true) {
			return {}, "dependency is outside the registry grant"
		}
		return candidate, problem
	}
	switch e.source_kind {
	case KIND_SOURCE, KIND_REGISTRY:
		c, err = admit_directory(w, e.reference, e.source_kind, e.reference)
	case KIND_ARCHIVE:
		c, err = admit_archive(w, e.reference, e.source_kind, e.reference,
		                       e.archive_digest if pinned else "", e.archive_digest != "")
	case KIND_INSTALLED:
		// Staging replaces the tree, so copy it aside before admission.
		stage, made := new_stage(w)
		if !made {return c, "cannot create package staging"}
		// An index, not a pointer: the list can grow.
		registered := len(w.stages) - 1
		parent, found := open_dir(stage)
		if found != .Found {return c, "cannot create package staging"}
		defer close_fd(parent)
		tree := join(stage, "tree")
		if tree == "" {return c, OUT_OF_MEMORY}
		if _, _, copied := copy_into(w, join(paths.store_root, view.installed_key(e.name)), parent, "tree", tree); !copied {
			// The unverified directory is inside the stage, so removing the
			// stage would remove whatever holds that name now.
			if w.residual.left {w.stages[registered].retained = true}
			return c, "installed package is unavailable"
		}
		c, err = admit_directory(w, tree, e.source_kind, e.reference)
	case KIND_GITHUB:
		source, ok := reg.parse_github(e.reference)
		if !ok {return c, "invalid GitHub package URL"}
		if pinned && (!reg.valid_revision(e.revision) || reg.github_reference(source) != e.reference) {
			return c, fmt.aprintf("package ci lock mismatch for %s", e.name)
		}
		c, err = admit_github(w, source, e.revision if pinned else "")
	case:
		return c, "unsupported package source"
	}
	c.registry = e.registry
	return c, err
}

@(private)
Selection_Problem :: enum u8 {
	None,
	Absent, // the target is not installed
	Hole, // the lockfile lacks a dependency or holds a cycle
	Memory,
}

// The all-packages selection borrows lock.entries; other selections live in the
// caller's work allocator, as do the lock entries they reference.
@(private)
ci_selection :: proc(lock: Lockfile, target: string, with_dependencies: bool) -> ([]Entry, Selection_Problem) {
	if target == "" {return lock.entries, .None}
	first, found := find_entry(lock, target)
	if !found {return nil, .Absent}
	if !with_dependencies {
		selected, err := make([]Entry, 1)
		if err != nil {return nil, .Memory}
		selected[0] = first
		return selected, .None
	}
	nodes, err := make([]store.Node, len(lock.entries))
	if err != nil {return nil, .Memory}
	for e, i in lock.entries {nodes[i] = {e.name, e.dependencies}}
	order, reason := store.dependency_order(nodes, target)
	if reason != .None {return nil, .Hole}
	selected, selection_err := make([]Entry, len(order))
	if selection_err != nil {return nil, .Memory}
	for name, i in order {
		e, exists := find_entry(lock, name)
		if !exists {return nil, .Hole}
		selected[i] = e
	}
	return selected, .None
}

@(private)
ci :: proc(w: ^Work, o: Options, paths: Paths, with_dependencies: bool) -> Result {
	if journal_pending(paths) {return refuse("package store has an interrupted transaction")}
	lock, lock_problem := read_lockfile(paths.lock_root)
	if lock_problem != "" {return refuse(lock_problem)}
	if !lock.present {return refuse("missing lockfile")}

	// The one package asked for, "" for all of them.
	target := o.target
	if target == "" && o.source != "" {
		matches := 0
		for e in lock.entries {
			if names_source(w, e, o.source) {
				matches += 1
				target = e.name
			}
		}
		if matches != 1 {return refuse("locked source does not uniquely match the lockfile")}
	}
	selected, selection := ci_selection(lock, target, with_dependencies)
	switch selection {
	case .None:
	case .Absent: return refuse(fmt.aprintf("package %s is not installed", target))
	case .Hole: return refuse("missing dependency in lockfile")
	case .Memory: return refuse(OUT_OF_MEMORY)
	}

	// The selectors describe the requested package only: a dependency has its own
	// source and registry. Without one they describe every entry. All of them are
	// checked before anything is downloaded.
	for e in selected {
		if target != "" && e.name != target {continue}
		if !selectors_agree(w, o, paths, e) {return refuse(fmt.aprintf("package ci lock mismatch for %s", e.name))}
	}

	grant_id := ""
	if e, valid := find_entry(lock, target); o.authorize_registry && valid && registry_release(e) {
		grant_id = e.registry
	}
	if o.authorize_registry && grant_id == "" {return refuse("registry replay requires a targeted archive pin")}
	for e in selected {
		if registry_release(e) && e.registry != grant_id {
			return refuse("registry release requires authorization for its locked registry")
		}
		if o.authorize_registry && e.source_kind == KIND_GITHUB {
			return refuse("registry grant does not authorize a GitHub snapshot")
		}
	}
	if !complete(w) {return refuse(OUT_OF_MEMORY)}

	upserts, upsert_err := make([]Upsert, len(selected))
	if upsert_err != nil {return refuse(OUT_OF_MEMORY)}
	for e, i in selected {
		mismatch := fmt.aprintf("package ci lock mismatch for %s", e.name)
		c, problem := reacquire(w, paths, e, true)
		if problem != "" {return refuse(problem)}
		locked := store.Pin{e.name, e.version, e.digest, e.source_kind, e.reference, e.revision}
		observed := store.Pin{c.name, c.version, c.digest, c.source_kind, c.reference, c.revision}
		wire_matches := e.archive_digest == c.archive_digest
		if registry_release(e) {wire_matches = reg.raw_pin_matches(e.archive_digest, c.archive_digest)}
		outcome, _ := store.decide({verb = .Ci, lock_valid = true, installed = true, pin_matches = wire_matches && store.pin_matches(locked, observed)})
		if outcome != .Committed || (registry_release(e) && !locked_dependency_agrees(c, lock)) {return refuse(mismatch)}
		upserts[i] = Upsert{c, e, .Replace}
	}
	text := report(o, "ci", "replayed", selected)
	if failed := commit(w, paths, {before = lock, upserts = upserts, preserve_lock = true}); failed != "" {return refuse(failed)}
	return {out = text, warning = sync_after(w, paths)}
}

// The refusal when name, with these dependencies, would close a cycle through the
// installed packages. A dependency the lockfile lacks ends its branch here: the
// direct ones are refused by the caller and deeper ones are left as installed.
// Finding those holes takes one indexed lookup per dependency mention, counted
// in lookups for tests. A replacement without dependencies closes nothing.
@(private)
replacement_cycle :: proc(w: ^Work, lock: Lockfile, name: string, dependencies: []string, lookups: ^int = nil) -> string {
	if len(dependencies) == 0 {return ""}
	nodes := make([dynamic]store.Node)
	known := make(map[string]bool)
	if reserve(&known, len(lock.entries)) != nil {return OUT_OF_MEMORY}
	for entry in lock.entries {
		node := store.Node{entry.name, entry.dependencies}
		if entry.name == name {node.dependencies = dependencies}
		if n, err := append(&nodes, node); err != nil || n != 1 {return OUT_OF_MEMORY}
		known[entry.name] = true
		if entry.name not_in known {return OUT_OF_MEMORY}
	}
	for at := 0; at < len(nodes); at += 1 {
		for dependency in nodes[at].dependencies {
			if lookups != nil {lookups^ += 1}
			if dependency in known {continue}
			if n, err := append(&nodes, store.Node{name = dependency}); err != nil || n != 1 {return OUT_OF_MEMORY}
			known[dependency] = true
			if dependency not_in known {return OUT_OF_MEMORY}
		}
	}
	_, reason := store.dependency_order(nodes[:], name)
	if !complete(w) {return OUT_OF_MEMORY}
	if reason == .Dependency_Cycle {return "package dependency cycle"}
	// Without a hole left, any other refusal is a lost allocation.
	if reason != .None {return OUT_OF_MEMORY}
	return ""
}

@(private)
update :: proc(w: ^Work, o: Options, paths: Paths) -> Result {
	if o.target == "" {return refuse("expected one package name")}
	pending := journal_pending(paths)
	lock, lock_problem := read_lockfile(paths.lock_root)
	if lock_problem != "" {return refuse(lock_problem)}
	old: Entry
	installed := false
	remote := remote_source(o.target)
	if remote {
		source, ok := reg.parse_github(o.target)
		if !ok {return refuse("invalid GitHub package URL")}
		reference := reg.github_reference(source)
		for e in lock.entries {
			if e.source_kind != KIND_GITHUB {continue}
			locked_source, parsed := reg.parse_github(e.reference)
			if parsed && reg.github_reference(locked_source) == reference {
				old, installed = e, true
				break
			}
		}
	} else {
		old, installed = find_entry(lock, o.target)
	}
	if pending {return refuse("package store has an interrupted transaction")}
	if !installed {
		if remote {return refuse("package URL is not installed")}
		return refuse(fmt.aprintf("package %s is not installed", o.target))
	}

	// A local registry update looks the name up again when a root is named.
	c: Candidate
	if o.authorize_registry {
		if !registry_release(old) || (o.registry != "" && o.registry != old.registry) {
			return refuse("registry update requires a matching archive pin")
		}
		found, listed, refused := release_discover(w, paths, old.registry, old.name)
		if refused != "" {return refuse(refused)}
		if !listed {return refuse("package not found in selected registry")}
		c = found
	} else if old.source_kind == KIND_REGISTRY && o.local_path != "" && old.archive_digest == "" {
		found, listed, refused := discover(w, {{old.registry, lexical(w.env.cwd, o.local_path)}}, old.name)
		if refused != "" {return refuse(refused)}
		if !listed {return refuse(fmt.aprintf("package not found in offline registry: %s", old.name))}
		c = found
	} else {
		problem: string
		c, problem = reacquire(w, paths, old, false)
		if problem != "" {return refuse(problem)}
	}
	if c.name != old.name {return refuse("package source now holds another package")}
	if o.authorize_registry && !locked_dependency_agrees(c, lock) {
		return refuse("locked dependency does not match its registry selector")
	}
	present := true
	for name in c.dependencies {
		e, locked := find_entry(lock, name)
		if !locked || !installed_intact(w, paths, e) {present = false}
	}
	// Refused before a preview as well as before a commit.
	if present {
		if refused := replacement_cycle(w, lock, c.name, c.dependencies); refused != "" {return refuse(refused)}
	}
	outcome, _ := store.decide({verb = .Update, lock_valid = true, installed = true, dependencies_present = present, dry_run = o.dry_run})
	e := new_entry(c.name, c.version, c.digest, c.registry, c.source_kind, c.reference, c.dependencies, c.revision, c.branch, c.archive_digest)
	#partial switch outcome {
	case .Planned:
		return {out = report(o, "update", "would update", {e})}
	case .Committed:
		text := report(o, "update", "updated", {e})
		if failed := commit(w, paths, {before = lock, upserts = {{c, e, .Replace}}}); failed != "" {return refuse(failed)}
		return {out = text, warning = sync_after(w, paths)}
	}
	return refuse("missing dependency")
}

@(private)
remove :: proc(w: ^Work, o: Options, paths: Paths) -> Result {
	if o.target == "" {return refuse("expected one package name")}
	pending := journal_pending(paths)
	lock, lock_problem := read_lockfile(paths.lock_root)
	if lock_problem != "" {return refuse(lock_problem)}
	old, installed := find_entry(lock, o.target)
	nodes, nodes_err := make([]store.Node, len(lock.entries))
	if nodes_err != nil {return refuse(OUT_OF_MEMORY)}
	for e, i in lock.entries {nodes[i] = {e.name, e.dependencies}}
	outcome, reason := store.decide({verb = .Remove, lock_valid = true, pending = pending, installed = installed, has_dependents = store.has_dependents(nodes, o.target)})
	if outcome != .Committed {
		#partial switch reason {
		case .Pending_Transaction: return refuse("package store has an interrupted transaction")
		case .Has_Dependents: return refuse(fmt.aprintf("package %s is required by another installed package", o.target))
		}
		return refuse(fmt.aprintf("package %s is not installed", o.target))
	}
	text := report(o, "remove", "removed", {old})
	if failed := commit(w, paths, {before = lock, removal = old.name}); failed != "" {return refuse(failed)}
	return {out = text, warning = sync_after(w, paths)}
}

// Never the store, a lock root or anything that contains them.
@(private)
destination_allowed :: proc(env: Env, paths: Paths, destination: string) -> bool {
	if within(paths.store_root, destination) || within(destination, paths.store_root) {return false}
	if within(destination, paths.lock_root) || within(join(env.cwd, USER_ROOT_DIRECTORY), destination) {return false}
	if env.home != "" && within(join(env.home, USER_ROOT_DIRECTORY), destination) {return false}
	return true
}

// The destination judged by the opened directories, so a link, a different
// letter case or another alias cannot reach a protected tree. parent is the open
// destination directory and existing the current object at leaf.
@(private)
destination_contained :: proc(env: Env, paths: Paths, parent: i32, leaf: string, existing: Meta, found: bool) -> bool {
	protected := [4]string{paths.store_root, paths.lock_root, join(env.cwd, USER_ROOT_DIRECTORY), ""}
	if env.home != "" {protected[3] = join(env.home, USER_ROOT_DIRECTORY)}
	above: [DEPTH_LIMIT]Identity
	depth := ancestry(parent, above[:])
	if depth == 0 {return false}
	chain: [DEPTH_LIMIT]Identity
	for root, index in protected {
		if root == "" {continue}
		fd, state := open_dir(root)
		if state == .Absent {continue}
		if state != .Found {return false}
		count := ancestry(fd, chain[:])
		close_fd(fd)
		if count == 0 {return false}
		// Not inside the store or a user root. The project root itself is the
		// lock root, where ordinary children are allowed.
		if index != 1 {
			for id in above[:depth] {
				if id == chain[0] {return false}
			}
		}
		// Replacing an ancestor would take the protected tree with it.
		if found {
			for id in chain[:count] {
				if id == existing.id {return false}
			}
		}
		// The lockfile names stay free even while the files are absent.
		if index == 1 && above[0] == chain[0] &&
		   (strings.equal_fold(leaf, LOCKFILE_NAME) || strings.equal_fold(leaf, LEGACY_LOCKFILE_NAME)) {
			return false
		}
	}
	// The project lockfile names stay free in the user scope too.
	if strings.equal_fold(leaf, LOCKFILE_NAME) || strings.equal_fold(leaf, LEGACY_LOCKFILE_NAME) {
		fd, state := open_dir(env.cwd)
		if state != .Found {return false}
		id, ok := identity_of(fd)
		close_fd(fd)
		if !ok || id == above[0] {return false}
	}
	// A user root that does not exist yet is reserved under any letter case.
	if strings.equal_fold(leaf, USER_ROOT_DIRECTORY) {
		for root in ([]string{env.cwd, env.home}) {
			if root == "" {continue}
			fd, state := open_dir(root)
			if state != .Found {continue}
			id, ok := identity_of(fd)
			close_fd(fd)
			if !ok || id == above[0] {return false}
		}
	}
	return true
}

@(private)
RESTORE_LEG :: 1 // the probe index of the checkout restoration; setting aside is 0

// kept claims where the previous destination is, so it is used only while the
// backup name is seen to hold that object. Both texts exist already.
@(private = "file")
recovery_text :: proc(parent: i32, backup: string, id: Identity, kept, unsure: string) -> string {
	m, found := stat_at(parent, backup)
	return kept if found == .Found && m.id == id else unsure
}

@(private)
checkout :: proc(w: ^Work, o: Options, paths: Paths) -> Result {
	if o.target == "" {return refuse("expected one package name")}
	lock, lock_problem := read_lockfile(paths.lock_root)
	if lock_problem != "" {return refuse(lock_problem)}
	e, installed := find_entry(lock, o.target)
	if !installed {return refuse(fmt.aprintf("package %s is not installed", o.target))}
	damaged := w.services.verify_scope(w.services.ctx, paths.scope)
	outcome, _ := store.decide({verb = .Checkout, lock_valid = true, pending = journal_pending(paths), installed = true, pin_matches = damaged == ""})
	if outcome != .Admitted {
		return refuse(damaged if damaged != "" else "package store has an interrupted transaction")
	}

	key := view.installed_key(e.name)
	typed := o.destination if o.destination != "" else key
	destination := lexical(w.env.cwd, typed)
	if !complete(w) || key == "" || destination == "" {return refuse(OUT_OF_MEMORY)}
	if !destination_allowed(w.env, paths, destination) {return refuse("unsafe checkout destination")}
	parent_path, leaf := parent_of(destination)
	parent, found := open_dir(parent_path)
	if found != .Found || leaf == "" {return refuse("destination parent is missing or unsafe")}
	defer close_fd(parent)
	m, existing := stat_at(parent, leaf)
	if existing == .Failed || existing == .Found && !is_dir(m) {return refuse("unsafe checkout destination")}
	if existing == .Found && !o.overwrite {return refuse("destination exists; use --overwrite")}

	guard, present, problem := guard_take(paths, false)
	if problem != "" {return refuse(problem)}
	if !present {return refuse("incomplete installation evidence: store guard")}
	defer guard_release(&guard)
	if journal_pending(paths) {return refuse("package store has an interrupted transaction")}
	if changed := lock_unchanged(paths, lock); changed != "" {return refuse(changed)}
	if !destination_contained(w.env, paths, parent, leaf, m, existing == .Found) {return refuse("unsafe checkout destination")}

	stage := fmt.aprintf(".noko-checkout-%d", posix.getpid())
	backup := fmt.aprintf(".noko-checkout-old-%d", posix.getpid())
	trash := fmt.aprintf(".noko-checkout-trash-%d", posix.getpid())
	if stage == "" || backup == "" || trash == "" {return refuse(OUT_OF_MEMORY)}
	if strings.equal_fold(leaf, stage) || strings.equal_fold(leaf, backup) || strings.equal_fold(leaf, trash) {
		return refuse("unsafe checkout destination")
	}
	for name in ([]string{stage, backup, trash}) {
		if !absent_at(parent, name) {return refuse("checkout staging already exists")}
	}
	// The result text exists before the destination changes.
	text: string
	if !o.json {
		text = fmt.aprintf("checked out %s to %s\n", e.name, destination)
	} else {
		root := make(json.Object)
		root["command"] = json.String("checkout")
		root["name"] = json.String(e.name)
		root["destination"] = json.String(destination)
		text = strings.concatenate({canonical(root), "\n"})
	}
	source := join(paths.store_root, key)
	staged_path := join(parent_path, stage)
	// Every refusal that names what to recover exists before the destination moves.
	backup_path := join(parent_path, backup)
	kept := fmt.aprintf("publishing the checkout failed; recovery required: the previous destination is kept at %s", backup_path)
	unsure := fmt.aprintf("publishing the checkout failed; recovery required: check %s and %s for the previous destination", destination, backup_path)
	if backup_path == "" || kept == "" || unsure == "" || !complete(w) {return refuse(OUT_OF_MEMORY)}

	stage_id: Identity
	owned_stage := false
	defer if owned_stage {_ = remove_owned(parent, stage, stage_id, trash)}
	copied_ok: bool
	stage_id, owned_stage, copied_ok = copy_into(w, source, parent, stage, staged_path)
	if !copied_ok {return refuse("copying the package failed")}
	copied, refused := w.services.validate(w.services.ctx, staged_path)
	if refused != "" {return refuse(refused)}
	if copied.digest != e.digest {return refuse("package digest mismatch")}
	if !complete(w) {return refuse(OUT_OF_MEMORY)}
	if !proceed(w, .Checkout_Publish) {return refuse("publishing the checkout failed")}
	if existing == .Found {
		switch move_owned(parent, leaf, backup, m.id, .Set_Aside, w, .Inspect_Checkout, .Reverse_Checkout) {
		case .Moved:
		case .None: return refuse("replacing the destination failed")
		case .Stranded, .Unresolved:
			w.recovery = true
			return refuse(recovery_text(parent, backup, m.id, kept, unsure))
		}
	}
	// Only the validated stage directory is accepted as the destination.
	published := move_owned(parent, stage, leaf, stage_id, .Transfer)
	if published != .Moved {
		// An unverified transfer may have left anything at the destination.
		if published != .None {w.recovery = true}
		if existing == .Found {
			// Whatever a failed transfer left at the destination is not replaced.
			switch move_owned(parent, backup, leaf, m.id, .Restore, w, .Inspect_Checkout, .Reverse_Checkout, RESTORE_LEG) {
			case .Moved:
			case .None, .Stranded, .Unresolved:
				w.recovery = true
				return refuse(recovery_text(parent, backup, m.id, kept, unsure))
			}
		}
		return refuse("publishing the checkout failed" if published == .None else "publishing the checkout failed; recovery required: the destination is unverified")
	}
	owned_stage = false
	w.committed = true
	warning := ""
	if existing == .Found && !remove_owned(parent, backup, m.id, trash) {
		warning = "package: checked out; removing the previous destination failed\n"
	}
	return {out = text, warning = warning}
}

// JSON failures of sync are data on stdout, matching the historical command.
@(private)
sync_all :: proc(w: ^Work, o: Options) -> (code: int, out, err: string) {
	scope := o.scope if o.scope != "" else SCOPE_ALL
	if scope != SCOPE_ALL && scope != SCOPE_USER && scope != SCOPE_PROJECT {
		return 1, "", "scope must be user, project, or all"
	}
	// User stores are reconciled first.
	names := [2]string{SCOPE_USER, SCOPE_PROJECT}
	text := strings.builder_make()
	reports := make(json.Array)
	for name in names {
		if scope != SCOPE_ALL && scope != name {continue}
		// Without a home there is no user store to reconcile.
		if name == SCOPE_USER && w.env.home == "" && scope == SCOPE_ALL {continue}
		paths, problem := scope_paths(w.env, name)
		if problem != "" {return 1, "", problem}
		result, failed := sync_scope(w, paths)
		if failed != "" {
			if !o.json {return 1, strings.to_string(text), failed}
			detail := make(json.Object)
			detail["scope"] = json.String(name)
			detail["reason"] = json.String(failed)
			root := make(json.Object)
			root["ok"] = json.Boolean(false)
			root["error"] = detail
			return 1, strings.concatenate({canonical(root), "\n"}), ""
		}
		if !result.present {continue}
		d := result.delta
		fmt.sbprintf(&text, "synced %s (%s): packages=%d inserted=%d updated=%d unchanged=%d pruned=%d\n", name, paths.store_root, result.packages, d.inserted, d.updated, d.unchanged, d.pruned)
		item := make(json.Object)
		item["scope"] = json.String(name)
		item["storeRoot"] = json.String(paths.store_root)
		item["packages"] = json.Integer(result.packages)
		item["inserted"] = json.Integer(d.inserted)
		item["updated"] = json.Integer(d.updated)
		item["unchanged"] = json.Integer(d.unchanged)
		item["pruned"] = json.Integer(d.pruned)
		append(&reports, item)
	}
	if o.json {
		root := make(json.Object)
		root["ok"] = json.Boolean(true)
		root["scopes"] = reports
		return 0, strings.concatenate({canonical(root), "\n"}), ""
	}
	if len(reports) == 0 {return 0, "no package stores found to sync\n", ""}
	return 0, strings.to_string(text), ""
}

@(private)
execute_run :: proc(w: ^Work, o: Options, paths: Paths) -> (code: int, err: string) {
	if o.target == "" {return 1, "expected one package argument"}
	path := lexical(w.env.cwd, o.target)
	m, found := path_kind(path)
	if path == "" {return 1, OUT_OF_MEMORY}
	ephemeral := o.verb == .Temp_Run
	// An existing package directory or archive runs without being installed.
	if !ephemeral && found == .Found {
		if is_reg(m) {
			ephemeral = strings.has_suffix(path, ARCHIVE_SUFFIX)
		} else if is_dir(m) {
			_, marker := read_manifest(path)
			ephemeral = marker == ""
		}
	}
	if ephemeral {
		source, problem := ephemeral_definition(w, path)
		if problem != "" {return 1, problem}
		return start(w, o, paths, source, "")
	}
	source, digest, problem := installed_definition(w, paths, o.target)
	if problem != "" {return 1, problem}
	return start(w, o, paths, source, digest)
}

@(private)
dispatch :: proc(w: ^Work, o: Options) -> (code: int, out, err: string) {
	if o.verb == .Sync {
		if o.authorize_registry {return 1, "", "package: sync does not accept a registry grant\n"}
		status, text, problem := sync_all(w, o)
		if problem != "" {return status, text, fmt.aprintf("package: %s\n", problem)}
		return status, text, ""
	}
	paths, scope_problem := scope_paths(w.env, o.scope if o.scope != "" else SCOPE_PROJECT)
	if scope_problem != "" {return 1, "", fmt.aprintf("package: %s\n", scope_problem)}
	if o.authorize_registry {
		if (o.verb != .Install && o.verb != .Ci && o.verb != .Update) || w.observed != nil ||
		   !view.valid_package_name(o.target) || o.local_path != "" || o.registry_url != "" ||
		   (o.verb == .Install && !o.locked && o.registry == "") || !begin_release(w) {
			return 1, "", "package: registry acquisition requires a named package and an authorized registry\n"
		}
	}
	result: Result
	switch o.verb {
	case .Install:
		// A locked install is a pin replay of the same source selectors.
		if o.locked {
			replay := o
			replay.target = ""
			replay.source = o.target
			if o.authorize_registry {
				replay.target, replay.source = o.target, ""
			} else if o.target != "" && view.valid_package_name(o.target) {
				_, found := path_kind(lexical(w.env.cwd, o.target))
				if found != .Found {replay.target, replay.source = o.target, ""}
			}
			result = ci(w, replay, paths, !o.no_dependencies)
		} else {
			result = install(w, o, paths, "install")
		}
	case .Ci: result = ci(w, o, paths, false)
	case .Update: result = update(w, o, paths)
	case .Remove: result = remove(w, o, paths)
	case .Checkout:
		// An address is installed; a name is copied out of the store.
		if !remote_source(o.target) {
			result = checkout(w, o, paths)
		} else if o.destination != "" {
			result = refuse("--destination needs the name of an installed package")
		} else {
			result = install(w, o, paths, "checkout")
		}
	case .Run, .Temp_Run:
		status, problem := execute_run(w, o, paths)
		if problem != "" {return status, "", fmt.aprintf("package: %s\n", problem)}
		return status, "", ""
	case .Sync:
	}
	if result.err != "" {return 1, "", fmt.aprintf("package: %s\n", result.err)}
	return 0, result.out, result.warning
}

// One command with every allocation from context.allocator, which the caller
// resets afterwards.
@(private)
execute :: proc(w: ^Work, o: Options) -> (code: int, out, err: string) {
	w.strict.backing = context.allocator
	context.allocator = strict_allocator(&w.strict)
	context.temp_allocator = context.allocator
	defer work_destroy(w)
	code, out, err = dispatch(w, o)
	if w.residual.left {
		kept := string(w.residual.path[:w.residual.length])
		code = max(code, 1)
		err = fmt.aprintf("%s; an unverified directory was left at %s\n", strings.trim_suffix(err, "\n"), kept)
		if err == "" {return code, out, LOST_RECOVERY}
	}
	// A result assembled from a lost allocation is not reported as success. A
	// change that already happened keeps its own report.
	// A run has already written its own report.
	// A diagnosis made around a lost allocation may be cut, so the recovery it
	// has to report is spelled out.
	if w.recovery && !complete(w) {return max(code, 1), out, LOST_RECOVERY}
	ran := o.verb == .Run || o.verb == .Temp_Run
	if code == 0 && !ran && !complete(w) && !w.committed {return 1, "", "package: " + OUT_OF_MEMORY + "\n"}
	return
}

// Execute one parsed command. Run verbs write their report directly.
run :: proc(o: Options, env: Env, services: Services, allocator := context.allocator) -> Outcome {
	return run_command(o, nil, env, services, allocator)
}

// Install the package the client saw, or refuse before anything changes. o is an
// unlocked install whose target is the observed name; its registry selectors apply
// as usual. Dependencies are resolved independently with their own versions.
install_observed :: proc(o: Options, observed: Observed_Offer, env: Env, services: Services, allocator := context.allocator) -> Outcome {
	if o.verb != .Install || o.locked || o.target != observed.name || !view.valid_package_name(o.target) {
		return owned(1, "", "package: a guarded install names the observed package\n", allocator)
	}
	observed := observed
	return run_command(o, &observed, env, services, allocator)
}

// probe is for tests; production passes none.
@(private)
run_command :: proc(o: Options, observed: ^Observed_Offer, env: Env, services: Services, allocator: runtime.Allocator, probe := Probe{}) -> Outcome {
	arena: vmem.Arena
	if vmem.arena_init_growing(&arena) != nil {return Outcome{code = 1, err = LOST_REPLY, lost = true}}
	defer vmem.arena_destroy(&arena)
	context.allocator = vmem.arena_allocator(&arena)
	context.temp_allocator = context.allocator
	// lifetime: observed belongs to the caller, which outlives w.
	w := Work{env = env, services = services, observed = observed, probe = probe}
	code, out, err := execute(&w, o)
	return owned(code, out, err, allocator, w.committed, w.unsynced, w.recovery)
}

// Copies the streams to the caller. A change that already happened keeps its code
// when a copy is refused; without one the command failed. A pending recovery
// outranks every other fallback and fails the command.
@(private)
owned :: proc(code: int, out, err: string, allocator: runtime.Allocator, committed := false, unsynced := false, recovery := false) -> Outcome {
	result := Outcome{code = code, committed = committed, unsynced = unsynced, recovery = recovery}
	o, failed := strings.clone(out, allocator)
	if failed == nil {result.out = o}
	d, again := strings.clone(err, allocator)
	// An empty diagnosis of a pending recovery was lost while it was made.
	if failed == nil && again == nil && !(recovery && d == "") {
		result.err = d
		return result
	}
	if again == nil {delete(d, allocator)}
	result.lost = true
	switch {
	case recovery:
		result.code = 1
		result.err = LOST_RECOVERY
	case !committed:
		result.code = max(code, 1)
		result.err = LOST_REPLY
	case code != 0: result.err = LOST_PARTIAL
	case unsynced: result.err = LOST_UNSYNCED
	case: result.err = LOST_COMMITTED
	}
	return result
}

outcome_destroy :: proc(o: ^Outcome, allocator := context.allocator) {
	delete(o.out, allocator)
	if !o.lost {delete(o.err, allocator)}
	o^ = {}
}
