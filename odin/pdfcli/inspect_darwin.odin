#+build darwin
package pdfcli

import "../pdfinspect"

// The real host of the inspection verbs. The native library is asked only
// after strict preflight and descriptor 2 is silenced around the call. Its
// answer counts only when descriptor 2 was restored.
@(private)
host_agree :: proc(ctx: rawptr, bytes: []u8, pages: int) -> bool {
	return agree_guarded(real_quiet_calls(), real_native_calls(), bytes, pages)
}

real_inspect_host :: proc() -> Inspect_Host {
	return Inspect_Host{base = real_host(), fs = pdfinspect.real_fs(), agree = host_agree}
}
