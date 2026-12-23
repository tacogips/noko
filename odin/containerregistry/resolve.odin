package containerregistry

// Admitted `[sandbox.default_container]` settings. They apply only to an
// implicit or explicit default request.
Overrides :: struct {
	profile:     string,
	runtime:     string,
	image:       string,
	has_profile: bool,
	has_runtime: bool,
	has_image:   bool,
}

Resolution :: enum u8 {
	Ok,
	No_Default,
	Profile_Unavailable,
	Invalid_Profile,
	Invalid_Runtime,
	Invalid_Image,
	Runtime_Mismatch,
	Missing_Runtime,
	Missing_Image,
	Apple_Not_Admitted,
}

resolution_text :: proc(r: Resolution) -> string {
	switch r {
	case .Ok: return "ok"
	case .No_Default: return "no default container is configured"
	case .Profile_Unavailable: return "container profile unavailable"
	case .Invalid_Profile: return "invalid default container setting (profile)"
	case .Invalid_Runtime: return "invalid default container setting (runtime)"
	case .Invalid_Image: return "invalid default container setting (image)"
	case .Runtime_Mismatch: return "default container profile and runtime select different runtimes"
	case .Missing_Runtime: return "default container runtime is missing"
	case .Missing_Image: return "default container image is missing"
	case .Apple_Not_Admitted: return "Apple container runtime is not admitted"
	}
	return "container resolution failed"
}

@(private)
profile_target :: proc(snapshot: ^Snapshot, name: string) -> (Target, bool) {
	index, found := find(snapshot, name)
	if !found {return {}, false}
	return snapshot.profiles[index].target, true
}

// Decide the one target to check, before any probe. The result borrows the
// snapshot and the overrides.
resolve :: proc(snapshot: ^Snapshot, name: string, named: bool, overrides: Overrides) -> (target: Target, status: Resolution) {
	target, status = select_resolution(snapshot, name, named, overrides)
	if status == .Ok && target.runtime == .Apple_Container {return {}, .Apple_Not_Admitted}
	return
}

@(private)
select_resolution :: proc(snapshot: ^Snapshot, name: string, named: bool, overrides: Overrides) -> (Target, Resolution) {
	if named {
		target, found := profile_target(snapshot, name)
		return target, .Ok if found else .Profile_Unavailable
	}
	runtime: Runtime
	if overrides.has_runtime {
		parsed, ok := runtime_parse(overrides.runtime)
		if !ok {return {}, .Invalid_Runtime}
		runtime = parsed
	}
	if overrides.has_image && !valid_image(overrides.image, MAX_STORED_IMAGE_BYTES) {return {}, .Invalid_Image}
	if overrides.has_profile {
		if !valid_stored_name(overrides.profile) {return {}, .Invalid_Profile}
		target, found := profile_target(snapshot, overrides.profile)
		if !found {return {}, .Profile_Unavailable}
		if overrides.has_runtime && target.runtime != runtime {return {}, .Runtime_Mismatch}
		if overrides.has_image {target.image = overrides.image}
		return target, .Ok
	}
	stored: Target
	has_stored := false
	switch snapshot.selected.kind {
	case .None:
	case .Concrete:
		stored, has_stored = snapshot.selected.target, true
	case .Named:
		stored, has_stored = profile_target(snapshot, snapshot.selected.name)
		if !has_stored {return {}, .Profile_Unavailable}
	}
	if !overrides.has_runtime {
		if !has_stored {
			return {}, .Missing_Runtime if overrides.has_image else .No_Default
		}
		runtime = stored.runtime
	}
	same := has_stored && stored.runtime == runtime
	out := Target{runtime = runtime}
	if same {out = stored}
	if overrides.has_image {
		out.image = overrides.image
	} else if !same {
		return {}, .Missing_Image
	}
	return out, .Ok
}
