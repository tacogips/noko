#+build darwin
#+test
package main

// A reserved word really refuses a plugin. These cases run the real loader over a
// private on-disk service root, on top of the portable word checks in
// service_serve_test.odin.

import sm "../../servicemanifest"
import local "../../servicemanifest/local"
import "core:fmt"
import "core:strings"
import "core:sys/posix"
import "core:testing"

@(private = "file")
ROOT_DIRS := [?]string{"pkg", "pkg/bin", "local", "local/bin"}

@(private = "file")
ROOT_FILES := [?]string{sm.INDEX_NAME, sm.PINS_NAME, "pkg/noko-plugin.toml", "pkg/bin/fetch", "local/noko-plugin.toml", "local/bin/run"}

@(private = "file")
root_path :: proc(root, rel: string) -> cstring {
	return fmt.ctprintf("%s/%s", root, rel)
}

@(private = "file")
root_put :: proc(t: ^testing.T, root, rel, text: string) {
	fd := posix.open(root_path(root, rel), {.WRONLY, .CREAT, .TRUNC}, transmute(posix.mode_t)u16(0o600))
	testing.expectf(t, fd >= 0, "cannot create %q", rel)
	if fd < 0 {return}
	defer posix.close(fd)
	testing.expect(t, int(posix.write(fd, raw_data(text), uint(len(text)))) == len(text))
}

@(private = "file")
root_remove :: proc(root: string) {
	for rel in ROOT_FILES {posix.unlink(root_path(root, rel))}
	#reverse for rel in ROOT_DIRS {posix.rmdir(root_path(root, rel))}
	posix.rmdir(fmt.ctprintf("%s", root))
}

// One package action and one local command with the case's spellings.
@(private = "file")
root_render :: proc(t: ^testing.T, root, command, alias, workflow: string) {
	INDEX_HEAD :: `{"version":1,"package_root":"pkg","local_root":"local","sources":[` +
	`{"key":"pkg","kind":"package","dir":"pkg","id":"acme","version":"1.2.0","operations":[{"kind":"action","name":"fetch","input":"a","output":"b"}]},` +
	`{"key":"local","kind":"local","dir":"local","id":"local","version":"0.1.0","operations":[{"kind":"command","name":"`
	INDEX_TAIL :: `","input":"a","output":"b"}]}]}`
	index := strings.concatenate({INDEX_HEAD, command, INDEX_TAIL}, context.temp_allocator)

	package_text := "id = \"acme\"\nversion = \"1.2.0\"\n\n[[actions]]\nname = \"fetch\"\nentrypoint = \"bin/fetch\"\nscopes = [\"read\"]\n"
	if workflow != "" {package_text = fmt.tprintf("%sworkflows = [\"%s\"]\n", package_text, workflow)}
	local_text := fmt.tprintf("id = \"local\"\nversion = \"0.1.0\"\n\n[[commands]]\nname = \"%s\"\nentrypoint = \"bin/run\"\nscopes = [\"read\"]\n", command)
	if alias != "" {local_text = fmt.tprintf("%saliases = [\"%s\"]\n", local_text, alias)}

	root_put(t, root, sm.INDEX_NAME, index)
	root_put(t, root, "pkg/noko-plugin.toml", package_text)
	root_put(t, root, "pkg/bin/fetch", "fetch")
	root_put(t, root, "local/noko-plugin.toml", local_text)
	root_put(t, root, "local/bin/run", "run")
}

// The host pin map with the package digest of the material on disk.
@(private = "file")
root_pin :: proc(t: ^testing.T, root: string, digest: sm.Digest) {
	HEAD :: `{"version":1,"sources":[{"key":"local","kind":"local","dir":"local"},` +
	`{"key":"pkg","kind":"package","dir":"pkg","id":"acme","version":"1.2.0","digest":"`
	digits := "0123456789abcdef"
	hex: [2 * len(sm.Digest)]u8
	for v, i in digest {
		hex[2 * i] = digits[v >> 4]
		hex[2 * i + 1] = digits[v & 15]
	}
	root_put(t, root, sm.PINS_NAME, strings.concatenate({HEAD, string(hex[:]), `"}]}`}, context.temp_allocator))
}

@(private = "file")
Root_Case :: struct {
	command, alias, workflow: string,
	code:                     string,
	err:                      sm.Source_Error,
	detail:                   sm.Error,
}

@(private = "file")
expect_root_case :: proc(t: ^testing.T, root: string, c: Root_Case) {
	root_render(t, root, c.command, c.alias, c.workflow)
	root_pin(t, root, {})

	opened, rerr := local.open_root(root)
	testing.expect_value(t, rerr, sm.Source_Error.None)
	if rerr != .None {return}
	defer local.close_root(&opened)

	// A workflow collision refuses at load, so only a loadable set gets its real pin.
	loaded, lerr := sm.load(local.fs(&opened), SERVICE_RESERVED[:])
	if lerr == .None {
		digest, found := sm.source_digest_of(loaded.sources, "pkg")
		testing.expect(t, found)
		sm.close_loaded(&loaded)
		root_pin(t, root, digest)
	}

	direct, err, detail := sm.open_service(local.fs(&opened), .Darwin, SERVICE_RESERVED[:])
	testing.expectf(t, err == c.err && detail == c.detail, "%v gave %v %v", c, err, detail)
	if err == .None {sm.close_service(&direct)}

	svc: sm.Service
	code := service_serve_load(root, &svc)
	testing.expectf(t, code == c.code, "%v gave code %q", c, code)
	if code == "" {sm.close_service(&svc)}
}

// The shipped-command coverage test runs these too, so the existing named test
// selections exercise the refusals.
expect_reservation_refusals :: proc(t: ^testing.T) {
	base := posix.getenv("TMPDIR")
	if base == nil {base = "/tmp"}
	// The root opener refuses links, so resolve the base once up front.
	resolved: [posix.PATH_MAX + 1]u8
	if posix.realpath(base, raw_data(resolved[:])) == nil {testing.fail_now(t, "cannot resolve the temporary directory")}
	template: [posix.PATH_MAX + 1]u8
	fmt.bprintf(template[:posix.PATH_MAX], "%s/noko-reserved.XXXXXX", cstring(raw_data(resolved[:])))
	if posix.mkdtemp(raw_data(template[:])) == nil {testing.fail_now(t, "cannot create the private service root")}
	root := string(cstring(raw_data(template[:])))
	defer root_remove(root)
	for rel in ROOT_DIRS {
		testing.expect(t, posix.mkdir(root_path(root, rel), transmute(posix.mode_t)u16(0o700)) == .OK)
	}

	cases := [?]Root_Case {
		{command = "collect", alias = "gather", workflow = "tidy", code = "", err = .None, detail = .None},
		{command = "worker", code = "compile", err = .Compile, detail = .Reserved_Alias},
		{command = "collect", alias = "send", code = "compile", err = .Compile, detail = .Reserved_Alias},
		{command = "collect", workflow = "routine", code = "source", err = .Duplicate, detail = .None},
		{command = "collect", workflow = "hook", code = "source", err = .Duplicate, detail = .None},
	}
	for c in cases {expect_root_case(t, root, c)}
}

@(test)
service_reservations_join_every_shipped_route :: proc(t: ^testing.T) {
	expect_reserved_words(t)
	expect_reservation_refusals(t)
}
