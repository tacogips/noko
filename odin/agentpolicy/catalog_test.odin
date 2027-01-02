#+test
package agentpolicy

import "core:testing"
import agent "../../vendor/miko/agent"

@(test)
catalog_boundary :: proc(t: ^testing.T) {
 ids := [?]string{"claude-code", "codex", "cursor", "cursor-acp", "kiro-acp", "opencode-acp", "muse-acp", "pi-rpc", "antigravity", "cursor-api", "openai", "anthropic", "gemini", "openrouter"}
 transports := [?]Transport{.Local_CLI, .App_Server, .Local_CLI, .ACP, .ACP, .ACP, .ACP, .RPC, .Local_CLI, .HTTP, .HTTP, .HTTP, .HTTP, .HTTP}
 sources := [?]Sources{{.CLI_Stdio, .OAuth}, {.CLI_Stdio, .OAuth, .Session_Fallback}, {}, {}, {.CLI_Text}, {}, {.CLI_JSON}, {}, {.CLI_JSON}, {}, {}, {}, {.CLI_JSON}, {}}
 for id, i in ids {
  c, reason := capabilities(id)
  testing.expect_value(t, reason, Reason.None)
  testing.expect_value(t, c.catalog.id, id)
  testing.expect_value(t, c.vendor, agent.vendor_all()[i])
  testing.expect_value(t, c.transport, transports[i])
  testing.expect_value(t, c.sources, sources[i])
  expected_operations: Operations
  expected_outputs: Outputs
  if i < 2 { expected_operations = {.Turn}; expected_outputs = {.Text} }
  if i == 1 { expected_outputs = {.Text, .Approved} }
  testing.expect_value(t, c.operations, expected_operations)
  testing.expect_value(t, c.outputs, expected_outputs)
 }
 bad_ids := [?]string{"", "Claude-code", "claude", "open-ai", "codex ", " codex", "CODEX", "codex\x00", "cursor-cli", "gemini/"}
 for id in bad_ids {
  _, reason := capabilities(id)
  testing.expect_value(t, reason, Reason.Unknown_Vendor)
 }
}
