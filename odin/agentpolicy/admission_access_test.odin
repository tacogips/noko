#+test
package agentpolicy

import "core:testing"
import agent "../../vendor/miko/agent"
import "../turnprofile"

@(private = "file")
CAPS :: Limits{300000, 1048576, 65536, 4096}

@(private = "file")
local_base :: proc(vendor: string) -> (r: Request, p: Policy, l: Launcher, w: Workspace) {
 r = {attempt = {1, 2, 3, 4, 5, 6}, vendor = vendor, model = "model-1", prompt = "hello", workspace_id = 10, operation = .Turn, output = .Text, permission = .Deny_All}
 codex_home := "/work/codex" if vendor == "codex" else ""
 l = {id = 20, revision = 3, vendor = r.vendor, model = r.model, executable = "/bin/agent", restricted_profile = true, operations = {.Turn}, outputs = {.Text}, ceilings = CAPS}
 w = {id = 10, revision = 4, launcher_id = 20, cwd = "/work", home = "/work/home", codex_home = codex_home, isolated = true, allow_launch = true, allow_read = true, operations = {.Turn}, outputs = {.Text}, ceilings = CAPS}
 p = {consent = true, revision = 1, request = r, launcher_id = 20, launcher_revision = 3, workspace_revision = 4, executable = l.executable, cwd = w.cwd, home = w.home, codex_home = w.codex_home, operations = {.Turn}, outputs = {.Text}, ceilings = CAPS}
 return
}

// T18. Every permission and level byte pair on a Claude, a Codex and an HTTP
// turn, and each level on Fetch and Decision. The expectations are the table of
// docs/migration/noko-full-access.md section 5.6.
@(test)
admission_access_pairs :: proc(t: ^testing.T) {
 for permission in 0 ..= 3 {
  for level in 0 ..= 4 {
   // 1 is Deny_All, 2 is Node_Access; levels 0 to 3 are known.
   for vendor in ([]string{"claude-code", "codex"}) {
    r, p, l, w := local_base(vendor)
    r.permission, r.access = Permission(permission), agent.Access_Level(level)
    p.request = r
    want := Reason.Unsupported_Feature
    if permission == 3 || level > 3 || permission == 0 {
     want = .Invalid_Request
    } else if permission == 1 && level == 0 || permission == 2 && level > 0 && vendor == "claude-code" {
     want = .None
    }
    _, reason := resolve(r, p, l, w, CAPS)
    testing.expectf(t, reason == want, "%s permission %d level %d gave %v, want %v", vendor, permission, level, reason, want)
   }
  }
 }
}

@(test)
admission_access_http_and_other_operations :: proc(t: ^testing.T) {
 caps := Limits{300000, 1048576, 65536, 4096}
 for level in 0 ..= 3 {
  r, p, l, w := local_base("claude-code")
  r.operation, r.output, r.model, r.prompt, r.permission = .Decision, .Invalid, "", "", .Invalid
  r.decision, r.access = .TypeSafe, agent.Access_Level(level)
  p.request = r
  _, reason := resolve(r, p, l, w, caps)
  testing.expect_value(t, reason, Reason.Unsupported_Decision if level == 0 else Reason.Invalid_Request)
  r.operation, r.decision = .Subscription_Fetch, .Unspecified
  p.request = r
  _, reason = resolve(r, p, l, w, caps)
  testing.expect_value(t, reason, Reason.Unsupported_Fetch if level == 0 else Reason.Invalid_Request)
 }
 base := turnprofile.base_of(turnprofile.profile_of("openai"))
 permit := Http_Permit{true, base}
 r := Request{attempt = {1, 2, 3, 4, 5, 6}, vendor = "openai", model = "model-1", prompt = "hello", workspace_id = 10, operation = .Turn, output = .Text, permission = .Deny_All, endpoint = base}
 http_caps := Limits{10000, 8192, 4096, 20}
 for level in 0 ..= 3 {
  r.access = agent.Access_Level(level)
  l := Launcher{id = 20, revision = 3, vendor = r.vendor, model = r.model, restricted_profile = true, operations = {.Turn}, outputs = {.Text}, ceilings = http_caps, http = permit}
  w := Workspace{id = 10, revision = 4, launcher_id = 20, isolated = true, operations = {.Turn}, outputs = {.Text}, ceilings = http_caps, http = permit}
  p := Policy{consent = true, revision = 1, request = r, launcher_id = 20, launcher_revision = 3, workspace_revision = 4, operations = {.Turn}, outputs = {.Text}, ceilings = http_caps, http = permit}
  _, reason := resolve(r, p, l, w, http_caps)
  testing.expectf(t, reason == (Reason.None if level == 0 else Reason.Unsupported_Feature), "http level %d gave %v", level, reason)
 }
}
