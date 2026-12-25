#+build darwin
// `package publish`: admit the request, then publish into a pinned and locked
// local registry. publish.decide_commit gates every stage and a failure after
// the first write is rolled back.
package pkgcli

import "core:strings"
import publish "../pkgpublish"
import publocal "../pkgpublish/local"
import reg "../pkgregistry"
import view "../pkgview"

// The record of one publication with both its texts, built before any side
// effect. ok is false when a part could not be held whole.
@(private)
prepare_record :: proc(name, registry_id, digest: string) -> (record: publish.Publication_Record, compact, staged: string, ok: bool) {
	// lifetime: latch is this frame; every container using it dies with the call.
	latch := Latch{backing = context.allocator}
	context.allocator = latch_allocator(&latch)
	context.temp_allocator = context.allocator
	record = publish.make_record(name, registry_id, digest)
	v := record_value(record)
	compact = strings.concatenate({encode_json(v, false, true), "\n"})
	staged = strings.concatenate({encode_json(v, true, true), "\n"})
	if latch.failed {return {}, "", "", false}
	return record, compact, staged, true
}

@(private)
record_value :: proc(r: publish.Publication_Record) -> Value {
	f: Fields
	field(&f, "packageName", str(r.package_name))
	field(&f, "registryId", str(r.registry_id))
	field(&f, "sourcePath", str(r.source_path))
	field(&f, "checksum", str(r.checksum))
	return ordered(f)
}

@(private)
refuse_publication :: proc(d: publish.Decision) -> (int, string, string) {
	return failure(publish.refusal_message(d))
}

// The publication is refused when the registry and the source contain each other.
@(private)
disjoint :: proc(source, registry: string) -> bool {
	a, found_a := open_dir(source)
	b, found_b := open_dir(registry)
	defer close_fd(a)
	defer close_fd(b)
	if found_a != .Found || found_b != .Found {return false}
	source_meta, known_a := fd_meta(a)
	registry_meta, known_b := fd_meta(b)
	return known_a && known_b && !inside(a, registry_meta) && !inside(b, source_meta)
}

@(private)
Publication_Plan :: struct {
	record:       publish.Publication_Record,
	staged:       string, // the record text placed beside the package
	source, root: string,
	branch:       string,
	url:          string,
}

// The live publication below the lock. "" means the publication is in place.
@(private)
publish_locked :: proc(r: ^publocal.Registry, p: Publication_Plan, attempt: publish.Attempt) -> string {
	a := attempt
	problem: string
	a.dirty_checkout, problem = publocal.dirty(r)
	if problem != "" {return problem}
	if d := publish.decide_commit(a); d != .Commit {return publish.refusal_message(d)}
	if problem = publocal.switch_branch(r, p.branch); problem != "" {return problem}

	key := strings.trim_prefix(p.record.source_path, publish.PACKAGES_FOLDER + "/")
	a.destination_exists, problem = publocal.occupied(r, key)
	if problem != "" {return problem}
	if d := publish.decide_commit(a); d != .Commit {return publish.refusal_message(d)}

	staged, stage_problem := publocal.stage(r, p.source, key)
	if stage_problem != "" {return stage_problem}
	staged_package, invalid_staged := validate_package(staged)
	a.staged = invalid_staged == "" && staged_package.digest == a.captured_digest
	problem = publocal.stage_record(r, p.staged)
	if problem != "" {return problem}
	a.flushed = true
	interrupt_point("publish")
	current, invalid_source := validate_package(p.source)
	a.current_digest = current.digest if invalid_source == "" else ""
	if d := publish.decide_commit(a); d != .Commit {return publish.refusal_message(d)}

	if problem = publocal.install(r); problem != "" {return problem}
	indexing := Indexing {
		root = p.root,
		id   = p.record.registry_id,
		url  = p.url,
		has_url = p.url != "",
	}
	if indexing.has_url {
		owner, repo, github := reg.github_parts(p.url)
		if github {indexing.release = {owner, repo, true}}
	}
	index, _, index_problem := generate_index(&indexing)
	if index_problem != "" {return index_problem}
	if problem = publocal.publish_index(r, index); problem != "" {return problem}
	return publocal.record_commit(r)
}

@(private)
run_publish :: proc(c: Command, cwd: string) -> (int, string, string) {
	if len(c.operands) != 1 {return failure("expected one package argument")}
	options := publish.Options {
		create_pr   = c.create_pr,
		dry_run     = c.dry_run,
		yes         = c.yes,
		branch      = c.branch,
		pr_base     = c.pr_base,
		has_branch  = c.has_branch,
		has_pr_base = c.has_pr_base,
	}
	attempt := publish.pending_attempt(options)
	if d := publish.decide_commit(attempt); !publish.may_continue(d) {return refuse_publication(d)}

	source, problem := typed_path(cwd, c.operands[0])
	if problem != "" {return failure(problem)}
	captured, invalid_source := validate_package(source)
	if invalid_source != "" {return failure(invalid_source)}
	attempt.captured_digest, attempt.current_digest = captured.digest, captured.digest
	attempt.package_id_match = !c.has_package_id || c.package_id == captured.manifest.name
	if d := publish.decide_commit(attempt); !publish.may_continue(d) {return refuse_publication(d)}

	stamp := strings.builder_make()
	rows, config_problem := read_config(cwd, &stamp)
	if config_problem != "" {return failure(config_problem)}
	selector := c.registry if c.has_registry else "local"
	row, found, missing := publish.select_registry(rows, selector)
	if missing != "" {return failure(missing)}
	id := row.id if found else selector
	attempt.valid_registry_id = view.valid_registry_id(id)

	local := c.registry_local_path if c.has_local_path else (row.local if found && row.has_local else "")
	attempt.has_local_path = local != ""
	if d := publish.decide_commit(attempt); !publish.may_continue(d) {return refuse_publication(d)}
	root, root_problem := typed_path(cwd, local)
	if root_problem != "" {return failure(root_problem)}

	record, output, staged, prepared := prepare_record(captured.manifest.name, id, captured.digest)
	if !prepared {return memory_failure()}
	plan := Publication_Plan {
		record = record,
		staged = staged,
		source = source,
		root   = root,
		branch = publish.effective_branch(options),
		url    = row.url if found else "",
	}
	if publish.decide_commit(attempt) == .Dry_Run {return 0, output, ""}

	registry, open_problem := publocal.open(root)
	defer publocal.close(&registry)
	if open_problem != "" {return failure(open_problem)}
	if !disjoint(source, root) {return failure("the registry and the package source overlap")}
	refused := publish_locked(&registry, plan, attempt)
	if refused != "" {
		if !publocal.rollback(&registry) {return failure(strings.concatenate({refused, " (rollback is incomplete)"}))}
		return failure(refused)
	}
	if push_problem := publocal.push(&registry, plan.url); push_problem != "" {return failure(push_problem)}
	return 0, output, ""
}
