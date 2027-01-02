package agentpolicy

import agent "../../vendor/miko/agent"

// Catalog capabilities describe availability, not authority to execute.
Transport :: enum u8 { Invalid, Local_CLI, App_Server, ACP, RPC, HTTP }
Operation :: enum u8 { Invalid, Turn, Subscription_Fetch, Decision }
Output_Mode :: enum u8 { Invalid, Text, Approved }
Source :: enum u8 { Invalid, CLI_Stdio, OAuth, Session_Fallback, CLI_Text, CLI_JSON }
Operations :: bit_set[Operation; u8]
Outputs :: bit_set[Output_Mode; u8]
Sources :: bit_set[Source; u8]
Reason :: enum u8 { None, Unknown_Vendor, Invalid_Request, Unsupported_Decision, Unsupported_Fetch, Unsupported_Transport, Unsupported_Feature, Denied, Invalid_Input }

Capabilities :: struct {
 vendor: agent.Vendor,
 transport: Transport,
 operations: Operations,
 outputs: Outputs,
 sources: Sources,
 // Historical catalog facts do not grant executable rights.
 catalog: agent.Vendor_Info,
}

// IDs are canonical and compared by Miko without aliases or case folding.
capabilities :: proc(id: string) -> (c: Capabilities, reason: Reason) {
 v, ok := agent.parse_vendor(id)
 if !ok || !agent.vendor_valid(v) { return {}, .Unknown_Vendor }
 c.vendor = v
 c.catalog = agent.vendor_info(v)
 switch v {
 case .ClaudeCode:
  c.transport = .Local_CLI; c.operations = {.Turn}; c.outputs = {.Text}; c.sources = {.CLI_Stdio, .OAuth}
 case .Codex:
  c.transport = .App_Server; c.operations = {.Turn}; c.outputs = {.Text, .Approved}; c.sources = {.CLI_Stdio, .OAuth, .Session_Fallback}
 case .Cursor, .Antigravity:
  c.transport = .Local_CLI
  if v == .Antigravity { c.sources = {.CLI_JSON} }
 case .CursorAcp, .KiroAcp, .OpenCodeAcp, .MuseAcp:
  c.transport = .ACP
  if v == .KiroAcp { c.sources = {.CLI_Text} }
  if v == .MuseAcp { c.sources = {.CLI_JSON} }
 case .PiRpc: c.transport = .RPC
 case .CursorApi, .OpenAi, .Anthropic, .Gemini, .OpenRouter:
  c.transport = .HTTP
  if v == .Gemini { c.sources = {.CLI_JSON} }
 }
 return c, .None
}
