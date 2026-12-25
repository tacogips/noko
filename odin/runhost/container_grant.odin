package runhost

// The container grant: the flag `--containers` beside `--authorize-launch`
// (docs/migration/noko-container-steps.md section 8). Pure.

import fr "../flowrun"

CONTAINER_GRANT_TAG :: "noko-container-grant-1"

@(private)
CONTAINER_ENDPOINT_BYTES :: 1024

// Removes the flag. When neither --claude nor --commands remains to take it,
// exactly one --authorize-launch must remain and is removed too; otherwise the
// later parser takes it. Without the flag out is rest itself.
strip_containers :: proc(rest: []string, buf: ^[32]string) -> (out: []string, found, ok: bool) {
	flags := 0
	for token in rest {
		if token == "--containers" {flags += 1}
	}
	if flags == 0 {return rest, false, true}
	if flags != 1 || len(rest) > len(buf) {return nil, false, false}
	other := false
	authorized := 0
	for token in rest {
		if token == "--claude" || token == "--commands" {other = true}
		if token == "--authorize-launch" {authorized += 1}
	}
	if !other && authorized != 1 {return nil, false, false}
	n := 0
	for token in rest {
		if token == "--containers" || !other && token == "--authorize-launch" {continue}
		buf[n] = token
		n += 1
	}
	return buf[:n], true, true
}

// The modes a run with container steps never combines with, as for commands.
container_request_ok :: proc(req: Request) -> bool {
	return (req.op == .Run || req.op == .Resume) && !req.pause_uncertain && !req.profile_mode &&
		!req.progress.enabled && !req.has_snapshot && req.inputs.n_pairs == 0 && req.inputs.n_dependencies == 0 &&
		!req.durable_window && req.prompt == {} && len(req.allow_model) == 0
}

// Seals the engine endpoint with the command directory and the agent grant: a
// resume through another engine would find no container and call that absent.
container_fingerprint :: proc(endpoint, command_dir: string, commands, has_grant: bool, grant: fr.Grant) -> [32]u8 {
	buf: [len(CONTAINER_GRANT_TAG) + 4 + CONTAINER_ENDPOINT_BYTES + 32]u8
	n := copy(buf[:], CONTAINER_GRANT_TAG)
	// The endpoint was admitted at most this long (containercli.step_endpoint).
	length := min(len(endpoint), CONTAINER_ENDPOINT_BYTES)
	put_le(buf[n:n + 4], u64(length))
	n += 4
	n += copy(buf[n:], endpoint[:length])
	inner := command_fingerprint(command_dir, has_grant, grant) if commands else grant_fingerprint(has_grant, grant)
	n += copy(buf[n:], inner[:])
	return sha256(buf[:n])
}
