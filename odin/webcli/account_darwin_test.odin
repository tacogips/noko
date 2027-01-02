#+test
#+build darwin
package webcli

import "core:testing"

@(private = "file")
account_cli_test_imports :: proc() {
	_ = testing.fail
}

// Keep the existing package test inventories. Slice A selects these explicitly.
when #config(WEB_ACCOUNT_CLI_TESTS, false) {
	@(test)
	account_cli_parser_preserves_launch_arguments :: proc(t: ^testing.T) {
		options, result := parse_account({
			"--auth-origin", "http://localhost:65535", "--auth-root", "/fixture/account root", "--port", "65535",
		})
		testing.expect(t, result == .parsed)
		testing.expect_value(t, options.port, u16(65535))
		testing.expect_value(t, options.raw_port, "65535")
		testing.expect_value(t, options.root, "/fixture/account root")
		testing.expect_value(t, options.origin, "http://localhost:65535")
	}

	@(test)
	account_cli_entry_accepts_standalone_help :: proc(t: ^testing.T) {
		testing.expect_value(t, process_main({"--account-console", "--help"}), 0)
		testing.expect_value(t, process_main({"--account-console", "-h"}), 0)
		testing.expect_value(t, process_main({"--help"}), 0)
		testing.expect_value(t, process_main({"client", "--help"}), 0)
		testing.expect_value(t, process_main({"--help", "--quota"}), 0)
	}

	@(test)
	account_cli_entry_refuses_invalid_and_mixed_modes :: proc(t: ^testing.T) {
		// Even if a grammar check regresses, the relative root is unsafe for serve.
		refused := [?][]string{
			{"--account-console"},
			{"--account-console=yes"},
			{"--port", "4100", "--account-console"},
			{"--account-console", "--help", "client"},
			{"client", "--account-console"},
			{"--account-console", "--help", "--quota"},
			{"--account-console", "--help", "--graphql-quota-fd", "3"},
			{"--account-console", "--before-snapshot=1", "--help"},
			{"--account-console", "--auth-root", "relative", "--port", "4100", "--port", "4100"},
			{"--account-console", "--auth-root", "relative", "--port=4100", "--auth-origin", "http://localhost:4100"},
			{"--account-console", "--auth-root", "relative", "--port", "04100", "--auth-origin", "http://localhost:4100"},
			{"--account-console", "--auth-root", "relative", "--port", "4100", "--auth-origin", "http://127.0.0.1:4100"},
			{"--account-console", "--auth-root", "relative", "--port", "4100", "--auth-origin", "http://localhost:4101"},
			{
				"--account-console", "--auth-root", "relative", "--port", "4100", "--auth-origin", "http://localhost:4100",
				"--account-scope", "user",
			},
		}
		for args in refused {
			testing.expect_value(t, process_main(args), 2)
		}
	}
}
