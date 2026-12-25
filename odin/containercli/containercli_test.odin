#+test
#+build darwin
package containercli

import "core:strings"
import "core:testing"
import reg "../containerregistry"

@(test)
grammar_accepts_interleaved_and_attached_values :: proc(t: ^testing.T) {
	cmd, message := parse({"register", "--image=i:1", "demo", "--replace", "--runtime", "docker", "--runner-path=/x/y"})
	testing.expect_value(t, message, "")
	testing.expect_value(t, cmd.name, "demo")
	testing.expect_value(t, cmd.runtime, reg.Runtime.Docker)
	testing.expect_value(t, cmd.image, "i:1")
	testing.expect_value(t, cmd.runner_path, "/x/y")
	testing.expect(t, .Replace in cmd.flags)
	for good in ([][]string{{"list"}, {"list", "--output=json"}, {"show"}, {"show", "--default", "--resolve"}, {"default", "x"}, {"default", "--clear"}, {"default", "--runtime=podman", "--image", "i"}, {"remove", "--force", "x"}}) {
		_, m := parse(good)
		testing.expectf(t, m == "", "%v refused with %s", good, m)
	}
}

@(test)
grammar_refuses_every_other_shape :: proc(t: ^testing.T) {
	cases := [][]string {
		{}, {"run"}, {"--help"}, {"list", "x"}, {"list", "--force"}, {"list", "-o", "json"},
		{"list", "--output"}, {"list", "--output="}, {"list", "--output", "yaml"}, {"list", "--output=json", "--output=json"},
		{"list", "--"}, {"register", "x", "--runtime", "docker"}, {"register", "--runtime=docker", "--image=i"},
		{"register", "x", "--runtime", "--image", "i"}, {"register", "x", "y", "--runtime=docker", "--image=i"},
		{"register", "x", "--runtime=docker", "--image=i", "--replace=true"}, {"register", "x", "--runtime=docker", "--image=i", "--output=json"},
		{"show", "x", "--default"}, {"show", "x", "y"}, {"default"}, {"default", "x", "--clear"},
		{"default", "x", "--runtime=podman", "--image=i"}, {"default", "--clear", "--image=i"}, {"default", "--image=i"},
		{"remove"}, {"remove", "x", "--replace"}, {"remove", "x", "--unknown"},
	}
	for bad in cases {
		_, message := parse(bad)
		testing.expectf(t, message != "", "%v admitted", bad)
	}
	_, message := parse({"register", "x", "--runtime=lxc", "--image=i"})
	testing.expect_value(t, message, RUNTIME_MESSAGE)
	_, message = parse({"register", "x", "--runtime=podman", "--image=i", "--runner-path", "bin/x"})
	testing.expect_value(t, message, PATH_MESSAGE)
}

@(test)
host_settings_extract_only_the_admitted_table :: proc(t: ^testing.T) {
	text := "title = \"x\"\nlist = [\n 1, # ]\n \"]\",\n]\nbig = \"\"\"\n[sandbox.default_container]\nimage = 'no'\n\"\"\"\n[sandbox]\nother = { a = 1 }\n[sandbox.default_container] # c\nprofile = \"p\"\nruntime = 'docker'\nimage = \"i:1\" # c\nignored = [1]\n[[more]]\nimage = 'no'\n"
	got, ok := parse_overrides(text)
	testing.expect(t, ok)
	testing.expect_value(t, got.profile, "p")
	testing.expect_value(t, got.runtime, "docker")
	testing.expect_value(t, got.image, "i:1")
	empty, none_ok := parse_overrides("[other]\nimage = 'x'\n")
	testing.expect(t, none_ok && !empty.has_image && !empty.has_profile && !empty.has_runtime)
	for bad in ([]string{
		"sandbox.default_container.image = 'x'\n",
		"sandbox = { default_container = { image = 'x' } }\n",
		"[sandbox]\ndefault_container = { image = 'x' }\n",
		"[sandbox]\ndefault_container.image = 'x'\n",
		"[sandbox.default_container]\nimage = 1\n",
		"[sandbox.default_container]\nimage = 'a'\nimage = 'b'\n",
		"[sandbox.default_container]\n[sandbox.default_container]\n",
		"[sandbox.default_container.image]\n",
		"[[sandbox.default_container]]\n",
		"[sandbox.default_container]\nimage = 'a' 'b'\n",
		"[sandbox.default_container]\nimage = \"a\\n\"\n",
		"a = [\n",
		"a = \"x\n",
		"[x\n",
	}) {
		_, admitted := parse_overrides(bad)
		testing.expectf(t, !admitted, "%q admitted", bad)
	}
}

@(test)
endpoints_must_be_local_sockets :: proc(t: ^testing.T) {
	testing.expect(t, valid_endpoint("unix:///run/engine.sock"))
	for bad in ([]string{"", "unix://", "unix://relative", "tcp://127.0.0.1:1", "ssh://host", "unix:///a b", "unix:///a\n"}) {
		testing.expectf(t, !valid_endpoint(bad), "%q admitted", bad)
	}
}

@(test)
rendering_escapes_and_orders_keys :: proc(t: ^testing.T) {
	b := strings.builder_make()
	defer strings.builder_destroy(&b)
	render_target(&b, reg.Target{runtime = .Podman, image = "i", runner_path = "/a\"\\b"}, true)
	testing.expect_value(t, strings.to_string(b), "{\"image\":\"i\",\"runner_path\":\"/a\\\"\\\\b\",\"runtime\":\"podman\"}\n")
	strings.builder_reset(&b)
	render_target(&b, reg.Target{runtime = .Docker, image = "i"}, false)
	testing.expect_value(t, strings.to_string(b), "image: i\nrunner path: null\nruntime: docker\n")
}
