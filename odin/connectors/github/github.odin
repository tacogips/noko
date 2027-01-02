// The download of one public repository snapshot (docs/migration/
// noko-package-github.md). The file is the `git archive` ZIP that GitHub
// serves, whose comment names the commit. No credential is sent, and no URL,
// header or body reaches a message.
package connector_github

import "core:fmt"
import "core:strings"
import "core:time"
import http "../../../vendor/odin-http-client/odin/http"
import reg "../../pkgregistry"
import registry "../registry"
import transport "../transport"

// GITHUB_MUTANT compiles one broken rule so a test case must reject it.
MUTANT :: #config(GITHUB_MUTANT, "")
MUTANT_HEADS_ONLY :: "heads_only"

ARCHIVE_LIMIT :: u64(1) << 30

Status :: enum u8 {
	Failed,
	Ok,
	Not_Found,
	Limited,
	Http,
	Refused,
	Network,
	Timeout,
	Tls,
	Too_Large,
	File,
	Cancelled,
	Memory,
	Unsupported,
}

Result :: struct {
	status:      Status,
	http_status: int,
	wait:        i64, // seconds before another try, -1 when unknown
	// A .File status only: the whole file has its name, but its folder was not
	// synced, so a crash may lose it.
	published:   bool,
}

// Fills c in place; do not move it. allocator must be thread safe. The client
// reaches the registry's hosts only, sends no credential and has no test setup.
// False leaves c zero; client_close ends it.
open_public :: proc(c: ^transport.Client, allocator := context.allocator) -> bool {
	family, found := registry.find("github")
	if !found {
		c^ = {}
		return false
	}
	return transport.client_open(c, {hosts = family.hosts}, allocator) == .None
}

// The parts need no escaping: the grammar allows only unreserved bytes.
@(private)
archive_url :: proc(s: reg.Github_Source, revision: string, tag: bool, allocator := context.allocator) -> string {
	ref := revision
	kind := ""
	if revision == "" {
		ref = "HEAD"
		if s.branch != "" {ref, kind = s.branch, "refs/tags/" if tag else "refs/heads/"}
	}
	text, err := strings.concatenate({"https://github.com/", s.owner, "/", s.repository, "/archive/", kind, ref, ".zip"}, allocator)
	return text if err == nil else ""
}

@(private)
result_of :: proc(code: transport.Code, status: int, retry_after: i64) -> Result {
	r := Result{http_status = status, wait = -1}
	switch code {
	case .None:
		switch status {
		case 200: r.status = .Ok
		case 404: r.status = .Not_Found
		case 429: r.status = .Limited
		case: r.status = .Http
		}
	case .Rate_Limited: r.status, r.wait = .Limited, retry_after
	case .Host_Refused, .Address_Refused, .Redirect_Refused, .Redirect_Limit: r.status = .Refused
	case .Resolution, .Connect, .Io: r.status = .Network
	case .Timeout: r.status = .Timeout
	case .Tls_Validation, .Tls_Protocol: r.status = .Tls
	case .Too_Large: r.status = .Too_Large
	case .File: r.status = .File
	case .Cancelled, .Stopped: r.status = .Cancelled
	case .Memory: r.status = .Memory
	case .Unsupported: r.status = .Unsupported
	case .Invalid_Request, .Protocol, .Encoding: r.status = .Failed
	}
	return r
}

// What a finished download means. status is the last HTTP status.
@(private)
outcome_of :: proc(status: int, failure: transport.Failure) -> Result {
	r := result_of(failure.code, status, failure.retry_after)
	r.published = r.status == .File && failure.published
	return r
}

@(private)
download :: proc(c: ^transport.Client, url, path: string, cancel: ^transport.Cancel) -> Result {
	headers := [2]http.Field{{"User-Agent", "noko-package/1"}, {"Accept", "*/*"}}
	request := transport.Request {
		method  = .GET,
		url     = url,
		headers = headers[:],
		cancel  = cancel,
		limits  = {
			body      = ARCHIVE_LIMIT,
			connect   = 10 * time.Second,
			head      = 60 * time.Second,
			idle      = 30 * time.Second,
			total     = 15 * time.Minute,
			redirects = 3,
			attempts  = 3,
		},
	}
	_, status, failure := transport.download(c, request, path)
	return outcome_of(status, failure)
}

// Writes one snapshot to the new file path. revision "" follows the branch,
// which may also be a tag. Any result but Ok leaves no file, except a published
// one: the whole snapshot is then at path, and it is neither fetched again nor
// removed here.
fetch :: proc(c: ^transport.Client, s: reg.Github_Source, revision, path: string, cancel: ^transport.Cancel = nil) -> Result {
	failed := Result{status = .Failed, wait = -1}
	if revision != "" && !reg.valid_revision(revision) {return failed}
	reference := reg.github_reference(s, context.temp_allocator)
	parsed, ok := reg.parse_github(reference)
	if !ok || parsed != s {return failed}

	url := archive_url(s, revision, false, context.temp_allocator)
	if url == "" {return {status = .Memory, wait = -1}}
	result := download(c, url, path, cancel)
	when MUTANT != MUTANT_HEADS_ONLY {
		// A 404 leaves no file, so the same path is free for the tag.
		if result.status == .Not_Found && revision == "" && s.branch != "" {
			tag := archive_url(s, revision, true, context.temp_allocator)
			if tag == "" {return {status = .Memory, wait = -1}}
			result = download(c, tag, path, cancel)
		}
	}
	return result
}

// Fixed text for a refusal, "" for Ok. The caller owns it.
message :: proc(r: Result, allocator := context.allocator) -> string {
	text := ""
	switch r.status {
	case .Ok: return ""
	case .Failed: text = "the GitHub download failed"
	case .Not_Found: text = "GitHub repository, branch or commit not found, or it is private"
	case .Limited:
		if r.wait >= 0 {return fmt.aprintf("GitHub is limiting requests; try again in %d seconds", r.wait, allocator = allocator)}
		text = "GitHub is limiting requests; try again later"
	case .Http: return fmt.aprintf("GitHub answered with HTTP %d", r.http_status, allocator = allocator)
	case .Refused: text = "GitHub sent an unexpected answer"
	case .Network: text = "cannot reach GitHub"
	case .Timeout: text = "the GitHub download took too long"
	case .Tls: text = "the connection to GitHub is not trusted"
	case .Too_Large: text = "the GitHub repository is too large"
	case .File:
		text = "cannot write the GitHub download"
		if r.published {text = "the GitHub download was saved but its folder was not synced; it may be lost in a crash"}
	case .Cancelled: text = "the GitHub download was cancelled"
	case .Memory: text = "out of memory"
	case .Unsupported: text = "GitHub packages need macOS"
	}
	owned, err := strings.clone(text, allocator)
	return owned if err == nil else ""
}
