// Root manifest admission, canonical digest metadata and loop advice.
package pkgcli

import "core:fmt"
import "core:strings"
import view "../pkgview"

@(private)
Manifest :: struct {
	name, version: string,
	digest:        string, // pinned lower-case v1 digest
	meta:          string,
	selections:    []string, // package-relative workflow directories, "" is root
	dependencies:  []view.Dependency,
}

@(private)
invalid :: proc(reason: string) -> string {
	return fmt.aprintf("INVALID_MANIFEST: %s", reason)
}

@(private)
dependency_list :: proc(manifest: Value, own: string) -> (deps: []view.Dependency, err: string) {
	list, ok := get(manifest, "dependencies")
	if !ok {return nil, ""}
	out := make([dynamic]view.Dependency)
	for x in list.items {
		d: view.Dependency
		if x.kind == .String {
			d.name = x.s
		} else {
			d = {text_of(x, "packageId"), text_of(x, "kind"), text_of(x, "registry"), text_of(x, "branch")}
			if _, pinned := get(x, "plugins"); pinned {return nil, "unsupported dependency plugin pins"}
		}
		if !view.valid_package_name(d.name) || d.name == own {return nil, invalid("invalid dependency")}
		for prior in out {
			if prior.name == d.name {return nil, invalid("duplicate dependency")}
		}
		if _, failed := append(&out, d); failed != nil {return nil, "out of memory"}
	}
	return out[:], ""
}

@(private)
selection_paths :: proc(manifest: Value) -> (paths: []string, err: string) {
	base := ""
	if dir, ok := get(manifest, "workflowDirectory"); ok {
		if !view.safe_relative(dir.s, true) {return nil, invalid("unsafe package-relative path")}
		if dir.s != "." {base = dir.s}
	}
	out := make([dynamic]string)
	add :: proc(out: ^[dynamic]string, base: string, x: Value) -> string {
		if x.kind != .String {return ""}
		if !view.safe_relative(x.s, true) {return invalid("unsafe package-relative path")}
		p := "" if x.s == "." else x.s
		if p == "workflow.json" {
			p = ""
		} else if strings.has_suffix(p, "/workflow.json") {
			p = strings.trim_suffix(p, "/workflow.json")
		}
		joined := p
		if p == "" {
			joined = base
		} else if base != "" {
			full, failed := strings.concatenate({base, "/", p})
			if failed != nil {return "out of memory"}
			joined = full
		}
		for have in out^ {
			if have == joined {return ""}
		}
		if _, failed := append(out, joined); failed != nil {return "out of memory"}
		return ""
	}
	if one, ok := get(manifest, "workflow"); ok {
		if e := add(&out, base, one); e != "" {return nil, e}
	}
	if many, ok := get(manifest, "workflows"); ok {
		for x in many.items {
			if e := add(&out, base, x); e != "" {return nil, e}
		}
	}
	// Every listed selection was collected, so an empty list means none was listed.
	if len(out) == 0 {
		if _, failed := append(&out, base); failed != nil {return nil, "out of memory"}
	}
	return out[:], ""
}

// A present integrity field, even null, must name its algorithm.
@(private)
lacks_algorithm :: proc(raw: Value) -> bool {
	integrity, has := get(raw, "integrity")
	if !has {return false}
	_, a := get(integrity, "algorithm")
	_, b := get(integrity, "digestAlgorithm")
	return !a && !b
}

@(private)
decode_manifest :: proc(data: []u8) -> (m: Manifest, err: string) {
	raw, ok := parse_json(data)
	if !ok {return m, invalid("malformed JSON")}
	if lacks_algorithm(raw) {return m, invalid("missing integrity algorithm")}
	v, shaped := normalize_object(raw, MANIFEST_FIELDS)
	if !shaped {return m, invalid("unsupported or malformed field")}
	m.name = text_of(v, "name")
	if !view.valid_package_name(m.name) {return m, invalid("invalid package name")}
	version, has_version := get(v, "version")
	if !has_version {return m, invalid("missing package version")}
	if strings.trim_space(version.s) == "" {return m, invalid("empty package version")}
	m.version = version.s
	integrity, has_integrity := get(v, "integrity")
	if !has_integrity {return m, invalid("missing integrity")}
	digest := text_of(integrity, "digest")
	// Only the prefix is case sensitive. Hex digits normalize to lower case.
	if strings.has_prefix(digest, "sha256:") {
		digest = strings.concatenate({"sha256:", strings.to_lower(digest[7:])})
	}
	if text_of(integrity, "algorithm") != "sha256" || text_of(integrity, "format") != "noko-pkg-sha256-v1" || !view.valid_sha256(digest) {
		return m, invalid("invalid integrity")
	}
	m.digest = digest
	if text_of(v, "kind") == "plugin" {return m, "unsupported package kind: plugin"}
	// The shared schema admits plugin metadata for `workflow manifest validate`.
	// A package refuses the list, even empty. Aliases are already canonical.
	if _, listed := get(v, "plugins"); listed {return m, "unsupported top level plugin list"}

	// The digest metadata is the typed manifest serialized again.
	keys := make([dynamic]string)
	items := make([dynamic]Value)
	for k, i in v.keys {
		if k == "integrity" || k == "checksum" || k == "checksumAlgorithm" {continue}
		if _, failed := append(&keys, k); failed != nil {return m, "out of memory"}
		if _, failed := append(&items, v.items[i]); failed != nil {return m, "out of memory"}
	}
	cloned, cloned_ok := object(keys[:], items[:])
	typed, typed_ok := with_default(cloned, "kind", str("workflow"))
	wrapped, wrapped_ok := object({"packageShape", "workflowManifest"}, {str("workflow"), typed})
	if !cloned_ok || !typed_ok || !wrapped_ok {return m, "out of memory"}
	m.meta = encode_json(wrapped)
	m.selections, err = selection_paths(v)
	if err != "" {return}
	m.dependencies, err = dependency_list(v, m.name)
	return
}

@(private)
present_text :: proc(v: Value, key: string) -> bool {
	return text_of(v, key) != ""
}

@(private)
present_list :: proc(v: Value, key: string) -> bool {
	x, ok := get(v, key)
	return ok && x.kind == .Array && len(x.items) > 0
}

@(private)
flag_true :: proc(v: Value, key: string) -> bool {
	x, ok := get(v, key)
	return ok && x.kind == .Bool && x.b
}

// Ordered LOOP_READINESS paths of a required loop and advisory portability
// paths. Channels are reported and never invoked.
@(private)
loop_issues :: proc(definition: Value) -> (required, advisory: [dynamic]string) {
	loop, ok := get(definition, "loop")
	if !ok || loop.kind != .Object {return}
	if notifications, has := get(loop, "notifications"); has {
		if channels, some := get(notifications, "channels"); some {
			for c, i in channels.items {
				if text_of(c, "type") == "command" {
					append(&advisory, fmt.aprintf("workflow.loop.notifications.channels[%d]", i))
				}
			}
		}
	}
	if !flag_true(loop, "required") {return}
	need :: proc(list: ^[dynamic]string, ready: bool, path: string) {
		if !ready {append(list, path)}
	}
	evidence, _ := get(loop, "evidence")
	need(&required, flag_true(evidence, "required"), "workflow.loop.evidence.required")
	need(&required, text_of(evidence, "artifactRootPolicy") == "runtime-owned", "workflow.loop.evidence.artifactRootPolicy")
	need(&required, present_list(loop, "gates"), "workflow.loop.gates")
	plan, _ := get(loop, "implementationPlan")
	need(&required, flag_true(plan, "required"), "workflow.loop.implementationPlan.required")
	need(&required, present_text(plan, "pathPattern"), "workflow.loop.implementationPlan.pathPattern")
	policies, _ := get(loop, "policies")
	mutation, has_mutation := get(policies, "mutation")
	if !has_mutation || mutation.kind == .Null {
		need(&required, false, "workflow.loop.policies.mutation")
	} else {
		need(&required, present_list(mutation, "allowedWriteRoots"), "workflow.loop.policies.mutation.allowedWriteRoots")
		need(&required, present_text(mutation, "scratchRoot"), "workflow.loop.policies.mutation.scratchRoot")
		need(&required, present_text(mutation, "commit"), "workflow.loop.policies.mutation.commit")
		need(&required, present_text(mutation, "push"), "workflow.loop.policies.mutation.push")
	}
	process, has_process := get(policies, "process")
	if !has_process || process.kind == .Null {
		need(&required, false, "workflow.loop.policies.process")
	} else {
		need(&required, present_text(process, "nestedRiela") || present_text(process, "nestedNoko"), "workflow.loop.policies.process.nestedRiela")
		need(&required, present_text(process, "nestedCodex"), "workflow.loop.policies.process.nestedCodex")
		need(&required, present_list(process, "allowedBackends"), "workflow.loop.policies.process.allowedBackends")
	}
	return
}
