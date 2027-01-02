package publication

import "core:encoding/json"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:time"

import auth "../../../../odin/connectors/auth"
import wrike "../../../../odin/connectors/wrike"
import rh "../../../../odin/runhost"

check_wrike_commit :: proc(raw: json.Value, d: Difference) -> bool {
	witness, ok := raw.(json.Object)
	if !ok || len(witness) != 14 do return false
	app, has_app := witness["app"].(json.String)
	source, has_source := witness["source"].(json.String)
	snapshot, has_snapshot := witness["snapshot"].(json.String)
	instance, has_instance := witness["instance"].(json.String)
	if !has_app || !has_source || !has_snapshot || !has_instance do return false
	dispatch := wrike.Workflow_Dispatch{
		preview = {source = string(source), snapshot = string(snapshot), instance = string(instance),
		           step = "invoke", owner = rh.NATIVE_CATALOG_OWNER},
	}
	variables: wrike.Intent_ID
	confirmation: wrike.Digest
	for field in ([?]struct {name: string, bytes: []u8}{
		{"id", variables[:]}, {"confirmation", confirmation[:]}, {"policy", dispatch.seal[:]},
	}) {
		s, text := witness[field.name].(json.String)
		if !text || !wrike.parse_hex(string(s), field.bytes) do return false
	}
	for field in ([?]struct {name: string, target: ^u64}{{"device", &dispatch.device}, {"inode", &dispatch.inode}, {"run", &dispatch.run}}) {
		s, text := witness[field.name].(json.String)
		n, parsed := strconv.parse_u64(string(s), 10)
		if !text || !parsed || n == 0 do return false
		field.target^ = n
	}
	for field in ([?]struct {name: string, target: ^u32}{{"step", &dispatch.step}, {"serial", &dispatch.serial}}) {
		n, present := witness[field.name].(json.Integer)
		if !present || n <= 0 || n > i64(max(u32)) do return false
		field.target^ = u32(n)
	}
	state, state_ok := witness["state"].(json.String)
	task, task_ok := witness["task"].(json.String)
	receipt: wrike.Receipt
	if !state_ok || !task_ok do return false
	switch state {
	case "accepted_pending":
		if task != "" do return false
		receipt.state = .Pending
	case "completed":
		if len(task) < 1 || len(task) > len(receipt.id) do return false
		receipt.state = .Completed
		receipt.id_size = copy(receipt.id[:], transmute([]u8)string(task))
	case:
		return false
	}
	path, safe := private_app(string(app), d)
	if !safe do return false
	encoded, alloc_err := strings.clone_to_cstring(path, d.arena)
	if alloc_err != nil do return false
	credentials, path_err := strings.concatenate({path, "/credentials"}, d.arena)
	if path_err != nil do return false
	fd := posix.open(encoded, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if fd < 0 do return false
	owner, owned := wrike.owner_of(fd)
	if !owned {
		_ = posix.close(fd)
		return false
	}
	store, opened := auth.open(credentials, false)
	if opened != .Ok {
		_ = posix.close(fd)
		return false
	}
	env := wrike.Env{root = fd, store = &store, owner = owner, deadline = time.tick_add(time.tick_now(), 10*time.Second)}
	matches := wrike.matches_dispatch(&env, variables, confirmation, dispatch, receipt)
	substituted := dispatch
	substituted.serial = 1 if dispatch.serial != 1 else 2
	refused := !wrike.matches_dispatch(&env, variables, confirmation, substituted, receipt)
	auth.close(&store)
	closed := posix.close(fd)
	return matches && refused && closed == .OK
}

private_app :: proc(app: string, d: Difference) -> (string, bool) {
	root := os.get_env("TMPDIR", d.arena)
	if root == "" || !filepath.is_abs(app) do return "", false
	path, path_err := filepath.clean(app, d.arena)
	if path_err != nil || path != app || !strings.has_prefix(path, root) ||
	   len(path) <= len(root) || path[len(root)] != '/' || filepath.base(path) != "nokoapp" {
		return "", false
	}
	return path, true
}
