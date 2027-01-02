#+build darwin
// The one commit of a checked plugin tree and its release evidence.
package pluginexec_local

import "core:strings"
import "core:sys/posix"
import px ".."

// Commit one checked tree into target_root, the store of home_root or of
// work_root. With a release, both of those stores and the serial are checked
// again under the transaction lock, and the watermark advances only after the
// record exists. A source install looks at its target alone.
@(private)
install :: proc(
	s: ^Session,
	target_root, home_root, work_root: string,
	files: []Tree_File,
	manifest: ^px.Manifest,
	source_uri: string,
	release: ^px.Release,
) -> int {
	// What does not depend on the stores is prepared before a lock or a change.
	scratch := scratch_of(s.env.fault)
	verified := release != nil && target_root == home_root
	facts, problem := install_facts(files, manifest, release != nil, scratch)
	if problem != "" {return fail(s, problem)}

	// The user store is reached without a link, also before anything of it is made.
	probe, reach := walk_dir(home_root)
	if reach == .Held {posix.close(probe)}
	if reach == .Failed {return fail(s, UNSAFE_STORE)}
	if !create_store(home_root) {return fail(s, UNSAFE_STORE)}
	home, reached_home := open_bound_dir(home_root)
	if !reached_home {return fail(s, UNSAFE_STORE)}
	defer posix.close(home)
	reached(s.env.fault, .Before_Transaction)
	transaction, taken := lock_at(home, TRANSACTION_LOCK)
	if !taken {return fail(s, "plugin store is busy")}
	defer unlock(transaction)
	// A project store that is not laid out is not made while an install recorded
	// for it is pending: reconciliation would find it empty and abandon it.
	if target_root != home_root {
		index_lock, placed := walk_path(target_root, INDEX_LOCK)
		if !placed {return fail(s, UNSAFE_STORE)}
		if presence(index_lock) != .Present {
			evidence, known := awaiting_store(home_root, home, target_root)
			if !known || evidence != "" {
				say(s, "catalog serial recovery kept an intent (its store is not there): ", evidence)
				return fail(s, UNRESOLVED_INSTALL)
			}
		}
		if !create_store(target_root) {return fail(s, UNSAFE_STORE)}
	}
	// Under the transaction lock and before the index locks: pending installs
	// are reconciled, so duplicates and serials are decided on what they left.
	target := home_root
	if target_root != home_root {
		resolved, found := canonical(target_root)
		if !found {return fail(s, UNSAFE_STORE)}
		target = resolved
	}
	wanted, joined := strings.concatenate({target, "/installed/", manifest.id})
	if joined != nil || len(wanted) != len(target) + len("/installed/") + len(manifest.id) {
		return fail(s, UNSAFE_STORE)
	}
	registry_id := release != nil ? release.registry_id : ""
	_, unresolved := pending_refusal(s, home_root, {registry_id = registry_id, root_path = wanted}, Locked_Store{home})
	if unresolved != "" {return fail(s, unresolved)}
	if !still_at(home_root, home) {return fail(s, UNSAFE_STORE)}

	// A catalog release is admitted against both scopes. The peer store is only
	// read: one that is not there holds nothing and is not made.
	peer, peer_path := "", ""
	if release != nil {
		other := work_root if target_root == home_root else home_root
		switch presence(other) {
		case .Unknown:
			return fail(s, LOOKUP_FAILED)
		case .Absent:
		case .Present:
			resolved, found := canonical(other)
			if !found {return fail(s, LOOKUP_FAILED)}
			if resolved != target {peer, peer_path = other, resolved}
		}
	}
	// Both index locks are taken in the order of the store paths.
	order := [2]string{target_root, peer}
	if peer != "" && peer_path < target {order = {peer, target_root}}
	index_locks := [2]posix.FD{-1, -1}
	defer for fd in index_locks {unlock(fd)}
	for root, i in order {
		if root == "" {continue}
		path := join(root, INDEX_LOCK)
		// A peer without a lock file has had no publication.
		if root == peer && presence(path) == .Absent {continue}
		locked: bool
		index_locks[i], locked = lock(path)
		if !locked {return fail(s, "plugin store is busy")}
	}

	// Its lock was just taken below it, so a root that is not found is a failed
	// lookup, not an empty store.
	store, loaded := load_store(target_root, s.env.fault != nil ? s.env.fault.locked_root : Lookup_Fault{})
	if !loaded || !store.present {return fail(s, UNSAFE_STORE)}
	_, duplicate := find_record(&store, manifest.id)
	if peer != "" {
		second, readable := load_store(peer)
		if !readable {return fail(s, UNSAFE_STORE)}
		if _, elsewhere := find_record(&second, manifest.id); elsewhere {duplicate = true}
	}
	// The next watermark, on disk before any tree changes and renamed only after
	// the index names the plugin.
	staged_serial: Staged_File
	defer close_staged(s, &staged_serial)
	if release != nil {
		serials, known := read_serials(home_root, scratch)
		if !known {return fail(s, "catalog serial state is unreadable")}
		refusal := px.decide_acquire({
			installed     = duplicate,
			build_hooks   = manifest.builds > 0,
			signature_ok  = true,
			serial        = release.catalog_serial,
			stored_serial = serials[release.registry_id],
		})
		if refusal != .None {return fail(s, px.acquire_refusal_text(refusal))}
		serial_text, rendered := render_serials(serials, release.registry_id, release.catalog_serial, scratch)
		if !rendered {return fail(s, "catalog serial state cannot be prepared; nothing was installed")}
		if !stage_file(&staged_serial, .Serial, home_root, SERIALS_NAME, serial_text, s.env.fault, scratch) || !same_object(staged_serial.home, home) {
			return fail(s, "catalog serial state cannot be staged; nothing was installed")
		}
	} else if duplicate {
		return fail(s, px.acquire_refusal_text(.Installed))
	}

	preparing := s.env.fault != nil && s.env.fault.paths.procedure != nil ? s.env.fault.paths : scratch
	paths, prepared := tree_paths(store.root, manifest.id, preparing)
	if !prepared {return fail(s, "plugin store paths cannot be prepared; nothing was installed")}
	installed, destination, stage, stage_name := paths.installed, paths.destination, paths.stage, paths.stage_name
	// What this install is about to do is durable before its first effect.
	intent_id: Object_Id
	if release != nil {
		intent := px.Serial_Intent {
			scope           = verified ? .User : .Project,
			registry_id     = release.registry_id,
			plugin_id       = manifest.id,
			version         = release.version,
			target          = release.target,
			archive_sha256  = release.archive_sha256,
			serial          = release.catalog_serial,
			root_path       = destination,
			manifest_sha256 = string(facts.manifest[:]),
			tree_sha256     = string(facts.tree[:]),
		}
		if !persist_intent(s, home_root, intent, &intent_id) {
			return fail(s, "the install intent cannot be recorded; nothing was installed")
		}
	}
	// Under the lock a tree without a record is debris of an interrupted install.
	if !clear_debris(s.env.fault, stage, paths.stage_c) || !clear_debris(s.env.fault, destination, paths.destination_c) {
		return fail(s, UNSAFE_STORE)
	}
	// Every later removal is of an object this call made, known by identity.
	// Another writer may take a public name at any time.
	tree_id, claimed := claim_dir(stage)
	if !claimed {return fail(s, "writing the plugin failed")}
	written := write_tree(stage, files)
	if s.env.fault != nil && s.env.fault.stage_write {written = false}
	moved := Publication.Unpublished
	if written {
		reached(s.env.fault, .Staged)
		moved = rename_in(installed, stage_name, manifest.id)
		if s.env.fault != nil && s.env.fault.tree_sync && moved == .Durable {moved = .Visible}
	}
	switch moved {
	case .Unpublished:
		discard(s, store.root, stage, tree_id)
		return fail(s, "writing the plugin failed")
	case .Visible:
		return fail(s, "plugin files are in place but not confirmed durable; they are kept: ", destination)
	case .Durable:
	}
	spelled := record_json({
		id              = manifest.id,
		root_path       = destination,
		source_uri      = source_uri,
		manifest_digest = string(facts.manifest[:]),
		executables     = manifest.executables,
		digests         = facts.digests,
		installed_at    = now_text(),
	})
	sidecar := paths.sidecar
	published := Publication.Unpublished
	sidecar_id: Object_Id
	// The evidence of the release is bound before the index can name the plugin:
	// the sidecar of a user install, a receipt that grants no trust otherwise.
	bound := true
	if verified {
		bound = write_verified(store.root, release, string(facts.tree[:]), spelled, &sidecar_id, s)
	} else if release != nil {
		bound = write_receipt(s, home_root, store.root, destination, release, string(facts.tree[:]), spelled)
	}
	if bound {
		reached(s.env.fault, .Before_Index)
		// A watermark that could not follow the record stops the publication.
		if release != nil && !file_staged(&staged_serial) {
			say(s, "the staged catalog serial was lost or replaced")
		} else {
			published = publish_record(&store, manifest.id, spelled, s.env.fault, s)
		}
	}
	// Files are removed only when the index certainly does not name them.
	if published == .Unpublished {
		if sidecar_id != {} {discard(s, store.root, sidecar, sidecar_id)}
		discard(s, store.root, destination, tree_id)
		return fail(s, "publishing the plugin record failed")
	}
	// Only after the index names the plugin, or may name it.
	recorded := Commit.Recorded
	if release != nil {
		reached(s.env.fault, .Serial_Published)
		refused := s.env.fault != nil && s.env.fault.serial_rename
		unsynced := s.env.fault != nil && s.env.fault.serial_sync
		recorded = commit_file(s, &staged_serial, refused, unsynced)
		switch recorded {
		case .Refused:
			say(s, "recording the catalog serial failed; the plugin is kept and the recorded serial is unchanged")
		case .Unsynced:
			say(s, "catalog serial written but not confirmed durable; the plugin is kept")
		case .Lost, .Unconfirmed:
			say(s, "the recorded catalog serial could not be confirmed; the plugin is kept, check: ", home_root, "/", SERIALS_NAME)
		case .Recorded:
		}
	}
	if published == .Visible {
		// Still under both locks: report what the index now shows.
		reread, readable := load_store(target_root)
		if readable {
			if _, present := find_record(&reread, manifest.id); present {
				return fail(s, "plugin record published but not confirmed durable; the plugin is kept")
			}
		}
		return fail(s, "plugin publication is uncertain; its files are kept")
	}
	if recorded != .Recorded {return EXIT_FAILURE}
	if release != nil {clear_persisted(s, home_root, destination, intent_id)}
	return EXIT_OK
}
