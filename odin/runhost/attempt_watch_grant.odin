package runhost

import "core:crypto/sha2"
import fr "../flowrun"

@(private)
Watch_Grant_Args :: struct {
	authorized, trusted: bool,
	executable, workdir, home, model: string,
}

@(private)
watch_codex_grant_valid :: proc(g: fr.Grant, trusted: bool) -> bool {
	expected, ok := fr.watch_codex_grant(g.executable, g.working_dir, g.home, g.model, true, trusted)
	return ok && expected == g
}

// Commit every launch-affecting field. Access comes from the admitted node,
// so equal launch grants for different access levels still differ.
@(private)
watch_grant_commitment :: proc(g: fr.Grant, trusted: bool, access: u8) -> (result: [32]u8) {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	domain := "noko-attempt-watch/grant/v1"
	sha2.update(&ctx, transmute([]u8)domain)
	flags := [?]u8{u8(g.route), u8(trusted), u8(g.effort_medium), u8(g.child_per_dispatch), access}
	sha2.update(&ctx, flags[:])
	fields := [?]string{g.executable, g.model, g.working_dir, g.home}
	for field in fields {
		size: [8]u8
		put_le(size[:], u64(len(field)))
		sha2.update(&ctx, size[:])
		sha2.update(&ctx, transmute([]u8)field)
	}
	sha2.final(&ctx, result[:])
	return
}
