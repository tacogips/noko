#+build darwin
package deliverylocal

import dd ".."

// Synchronous, veto-only progress. The caller keeps data and any input bytes
// alive and stable through the call. A tick returning a non-None error stops
// forward work. This callback carries no release lease or authority.
Read_Progress :: struct {
	data: rawptr,
	tick: proc(rawptr, u64, bool) -> dd.Error,
}

// One operation owns the check and lends it to nested helpers. The first
// callback or local error stops all further ticks, including on unwind.
@(private)
Read_Progress_Check :: struct {
	progress: Read_Progress,
	primary: dd.Error,
}

@(private)
read_progress_begin :: proc(progress: Read_Progress) -> Read_Progress_Check {
	if progress.data == nil || progress.tick == nil do return {primary = .Invalid}
	return {progress = progress}
}

@(private)
read_progress_fail :: proc(check: ^Read_Progress_Check, err: dd.Error) {
	if check != nil && check.primary == .None do check.primary = err
}

@(private)
read_progress_ready :: proc(check: ^Read_Progress_Check) -> bool {
	if check == nil || check.primary != .None do return false
	if check.progress.data == nil || check.progress.tick == nil {
		read_progress_fail(check, .Invalid)
		return false
	}
	return true
}

@(private)
read_progress_tick :: proc(check: ^Read_Progress_Check, units: u64, force := false) -> bool {
	if !read_progress_ready(check) do return false
	read_progress_fail(check, check.progress.tick(check.progress.data, units, force))
	return check.primary == .None
}

// Validate the same executable format as release_valid_image. A local rule
// refusal returns Image. A progress veto returns the callback's exact error.
release_valid_image_checked :: proc(bytes: []u8, progress: Read_Progress) -> (bool, dd.Error) {
	check := read_progress_begin(progress)
	if check.primary != .None do return false, check.primary
	ok := valid_image_impl(bytes, &check, true)
	return ok, check.primary
}
