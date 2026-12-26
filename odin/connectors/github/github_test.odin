#+test
package connector_github

import "core:slice"
import "core:testing"
import reg "../../pkgregistry"
import registry "../registry"
import transport "../transport"

@(test)
archive_addresses_name_one_ref :: proc(t: ^testing.T) {
	plain := reg.Github_Source{owner = "o", repository = "r"}
	branched := reg.Github_Source{"o", "r", "v1", "pkg"}
	pinned := "0123456789012345678901234567890123456789"
	Row :: struct {
		source:   reg.Github_Source,
		revision: string,
		tag:      bool,
		want:     string,
	}
	rows := []Row {
		{branched, pinned, false, "https://github.com/o/r/archive/0123456789012345678901234567890123456789.zip"},
		{plain, "", false, "https://github.com/o/r/archive/HEAD.zip"},
		{branched, "", false, "https://github.com/o/r/archive/refs/heads/v1.zip"},
		{branched, "", true, "https://github.com/o/r/archive/refs/tags/v1.zip"},
	}
	for row in rows {
		testing.expect_value(t, archive_url(row.source, row.revision, row.tag, context.temp_allocator), row.want)
	}
}

@(test)
every_failure_has_its_own_text :: proc(t: ^testing.T) {
	Row :: struct {
		code:   transport.Code,
		status: int,
		after:  i64,
		want:   string,
	}
	rows := []Row {
		{.None, 404, 0, "GitHub repository, branch or commit not found, or it is private"},
		{.None, 429, 0, "GitHub is limiting requests; try again later"},
		{.Rate_Limited, 429, 7, "GitHub is limiting requests; try again in 7 seconds"},
		{.None, 403, 0, "GitHub answered with HTTP 403"},
		{.None, 500, 0, "GitHub answered with HTTP 500"},
		{.Host_Refused, 302, 0, "GitHub sent an unexpected answer"},
		{.Redirect_Limit, 302, 0, "GitHub sent an unexpected answer"},
		{.Address_Refused, 0, 0, "GitHub sent an unexpected answer"},
		{.Resolution, 0, 0, "cannot reach GitHub"},
		{.Connect, 0, 0, "cannot reach GitHub"},
		{.Io, 200, 0, "cannot reach GitHub"},
		{.Timeout, 0, 0, "the GitHub download took too long"},
		{.Tls_Validation, 0, 0, "the connection to GitHub is not trusted"},
		{.Tls_Protocol, 0, 0, "the connection to GitHub is not trusted"},
		{.Too_Large, 200, 0, "the GitHub repository is too large"},
		{.File, 0, 0, "cannot write the GitHub download"},
		{.Cancelled, 0, 0, "the GitHub download was cancelled"},
		{.Memory, 0, 0, "out of memory"},
		{.Unsupported, 0, 0, "GitHub packages need macOS"},
		{.Protocol, 200, 0, "the GitHub download failed"},
	}
	for row in rows {
		result := result_of(row.code, row.status, row.after)
		testing.expectf(t, result.status != .Ok, "%v %d was Ok", row.code, row.status)
		testing.expect_value(t, message(result, context.temp_allocator), row.want)
	}
	testing.expect_value(t, result_of(.None, 200, 0).status, Status.Ok)
	testing.expect_value(t, message({status = .Ok}, context.temp_allocator), "")
	testing.expect_value(t, Result{}.status, Status.Failed)
}

@(test)
the_family_reaches_two_hosts_without_a_credential :: proc(t: ^testing.T) {
	family, found := registry.find("github")
	testing.expect(t, found)
	if !found {return}
	testing.expect(t, slice.equal(family.hosts, []string{"github.com", "codeload.github.com"}))
	testing.expect(t, len(family.credential_hosts) == 0 && family.credential_header == "" && family.credential_prefix == "")
	testing.expect(t, !family.any_host)

	// The production opener and the nil path give the same client: exactly the
	// registry's hosts, nothing else reachable and no test setup.
	public, legacy: transport.Client
	opened := open_public(&public, context.allocator)
	testing.expect_value(t, open(&legacy), opened)
	// Only macOS has a connector transport; elsewhere both refuse.
	testing.expect_value(t, opened, ODIN_OS == .Darwin)
	for client in ([]^transport.Client{&public, &legacy}) {
		testing.expect_value(t, client.ready, opened)
		if opened {
			testing.expect(t, slice.equal(client.options.hosts, []string{"github.com", "codeload.github.com"}))
		} else {
			testing.expect_value(t, len(client.options.hosts), 0)
		}
		testing.expect(t, client.options.test == nil && client.options.endpoint == nil && !client.options.any_host)
		transport.client_close(client)
		testing.expect(t, !client.ready && len(client.options.hosts) == 0)
	}
}
