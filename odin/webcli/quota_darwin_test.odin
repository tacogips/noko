#+test
#+build darwin
package webcli

import "core:testing"

@(test)
quota_serve_parser_accepts_only_the_explicit_partition_launch :: proc(t: ^testing.T) {
	ok, why := parse({"--port=0", "--graphql-quota-fd", "2147483647",
		"--host=127.0.0.1", "--profile", "local", "--profile-dir=/private/catalog"})
	testing.expect_value(t, why, "")
	testing.expect_value(t, ok.quota_fd, max(i32))
	testing.expect_value(t, ok.port, u16(0))
	testing.expect_value(t, ok.profile, "local")
	testing.expect_value(t, ok.profile_dir, "/private/catalog")

	for tail in ([?][]string{
		{"--graphql-quota-fd=3", "--profile-dir=/private/catalog"},
		{"--graphql-quota-fd=3", "--profile=local"},
		{"--graphql-quota-fd=2", "--profile=local", "--profile-dir=/private/catalog"},
		{"--graphql-quota-fd=03", "--profile=local", "--profile-dir=/private/catalog"},
		{"--graphql-quota-fd=2147483648", "--profile=local", "--profile-dir=/private/catalog"},
		{"--graphql-quota-fd=", "--profile=local", "--profile-dir=/private/catalog"},
		{"--graphql-quota-fd=-3", "--profile=local", "--profile-dir=/private/catalog"},
		{"--graphql-quota-fd=3", "--profile=local", "--profile-dir=relative"},
		{"--graphql-quota-fd=3", "--profile=local", "--profile-dir=/private/../catalog"},
		{"--graphql-quota-fd=3", "--profile=local", "--profile-dir=/private/catalog", "--port=65536"},
		{"--graphql-quota-fd=3", "--profile=local", "--profile-dir=/private/catalog", "--host=localhost"},
	}) {
		_, reason := parse(tail)
		testing.expect(t, reason != "")
	}
}

@(test)
quota_serve_parser_refuses_every_other_grant_and_duplicate :: proc(t: ^testing.T) {
	for extra in ([?]string{
		"--graphql-public", "--graphql-write", "--store=/root", "--scope=user", "--editor-root=/root",
		"--editor-write", "--auth-root=/root", "--auth-origin=http://localhost", "--graphql-runs=/root",
		"--graphql-catalog=/root", "--graphql-console", "--console-source=/file", "--graphql-provider=list",
		"--graphql-config=configuration", "--profile=local", "--profile-dir=/catalog",
		"--graphql-quota-fd=3", "--host=127.0.0.1", "--port=0", "--help", "-h",
	}) {
		_, reason := parse({extra, "--profile=local", "--profile-dir=/catalog",
			"--graphql-quota-fd=3", "--host=127.0.0.1", "--port=0"})
		testing.expect(t, reason != "")
	}
}

@(test)
quota_serve_help_is_an_exact_effect_free_form :: proc(t: ^testing.T) {
	request, reason := parse({"--help", "--quota"})
	testing.expect_value(t, reason, "")
	testing.expect_value(t, request.command, Command.Help)
	testing.expect_value(t, request.help, string(QUOTA_HELP))
	for tail in ([?][]string{
		{"-h", "--quota"}, {"--quota", "--help"}, {"--help", "--quota", "--quota"},
		{"--help", "--quota", "--port=0"}, {"--help", "--quota="}, {"graphql", "--help", "--quota"},
	}) {
		_, rejected := parse(tail)
		testing.expect(t, rejected != "")
	}
	ordinary, why := parse({"--help"})
	testing.expect_value(t, why, "")
	testing.expect_value(t, ordinary.help, string(HELP))
}
