package runhost

// The container grant: the flag `--containers` beside `--authorize-launch`
// (docs/migration/noko-container-steps.md section 8). Pure. The endpoint is
// sealed by odin/stepgrant.

// Removes the flag. When none of --claude, --commands and --plugins remains to
// take it, exactly one --authorize-launch must remain and is removed too;
// otherwise a later parser takes it. Without the flag out is rest itself.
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
		if token == "--claude" || token == "--commands" || token == "--plugins" {other = true}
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
	return step_modes_ok(req)
}
