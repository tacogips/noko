package aicli

import "core:slice"
import policy "../agentpolicy"
import "../cliargs"
import "../httpturns"
import "../providers"

@(private)
Decision_Arg :: enum {
 Authorize, Stdin, Loopback, Provider, Grant_Provider, Model, Grant_Model,
 Route, Grant_Route, Endpoint, Grant_Endpoint, Workspace, Generation, Digest, Deadline, Revoke,
 Authorize_Public, Credential, Grant_Credential,
}

@(private, rodata)
DECISION_OPTIONS := [Decision_Arg]cliargs.Option_Spec{
 .Authorize = {long = "authorize-decision", arity = .Flag},
 .Stdin = {long = "request-stdin", arity = .Flag},
 .Loopback = {long = "test-loopback", arity = .Flag},
 .Provider = {long = "provider", arity = .Value},
 .Grant_Provider = {long = "grant-provider", arity = .Value},
 .Model = {long = "model", arity = .Value},
 .Grant_Model = {long = "grant-model", arity = .Value},
 .Route = {long = "route", arity = .Value},
 .Grant_Route = {long = "grant-route", arity = .Value},
 .Endpoint = {long = "endpoint", arity = .Value},
 .Grant_Endpoint = {long = "grant-endpoint", arity = .Value},
 .Workspace = {long = "workspace-id", arity = .Value},
 .Generation = {long = "generation", arity = .Value},
 .Digest = {long = "grant-sha256", arity = .Value},
 .Deadline = {long = "deadline-ms", arity = .Value},
 .Revoke = {long = "revoke-fd", arity = .Value},
 .Authorize_Public = {long = "authorize-public-decision", arity = .Flag},
 .Credential = {long = "credential-fd", arity = .Value},
 .Grant_Credential = {long = "grant-credential-fd", arity = .Value},
}

@(private)
Decision_Args :: struct {
 request, grant: policy.Decision_Destination,
 workspace, generation, budget: u64,
 digest: [32]u8,
 fd, credential_fd: i32,
}

@(private)
PUBLIC_DECISION_DEADLINE_MS :: 60000

@(private)
Decision_Syntax :: enum { Invalid, Execute, Help, Consent, Denied, Unknown_Provider, Unsupported }

@(private)
positive_u64 :: proc(s: string) -> (u64, bool) {
 if len(s) == 0 || len(s) > 20 || s[0] == '0' { return 0, false }
 value: u64
 for i in 0 ..< len(s) {
  digit := s[i]
  if digit < '0' || digit > '9' { return 0, false }
  n := u64(digit - '0')
  if value > (max(u64) - n) / 10 { return 0, false }
  value = value * 10 + n
 }
 return value, true
}

@(private)
decision_digest_arg :: proc(s: string) -> ([32]u8, bool) {
 result: [32]u8
 if len(s) != 64 { return {}, false }
 for i in 0 ..< len(s) {
  byte := s[i]
  value: u8
  switch byte {
  case '0' ..= '9': value = byte - '0'
  case 'a' ..= 'f': value = byte - 'a' + 10
  case: return {}, false
  }
  result[i/2] = result[i/2] * 16 + value
 }
 return result, true
}

@(private)
decision_engine :: proc(name: string) -> (policy.Decision_Provider, providers.Driver) {
 driver, _ := providers.driver_parse(name)
 #partial switch driver {
 case .OpenRouter: return .OpenRouter, driver
 case .TypeSafe: return .TypeSafe, driver
 case: return .Unspecified, .None
 }
}

@(private)
decision_operation :: proc(name: string) -> policy.Decision_Operation {
 switch name {
 case "decisions": return .Decisions
 case "extractions": return .Extractions
 }
 return .Invalid
}

// The target buffer lives through execution. Both targets are independently
// derived, and both must match the catalog selection before any input read.
@(private)
parse_decision_args :: proc(args: []string, target_buf: ^[2][80]u8, mode := policy.Decision_Mode.Loopback) -> (Decision_Args, Decision_Syntax) {
 if len(args) == 1 && (args[0] == "--help" || args[0] == "-h") { return {}, .Help }
 for arg in args { if arg == "--" || arg == "--help" || arg == "-h" { return {}, .Invalid } }
 items: [len(DECISION_OPTIONS)]cliargs.Item
 parsed := cliargs.parse(args, {options = slice.enumerated_array(&DECISION_OPTIONS), max_positionals = 0}, items[:])
 if parsed.outcome != .Dispatch || parsed.target != .Local || parsed.has_terminator { return {}, .Invalid }
 values: [Decision_Arg]string
 present: bit_set[Decision_Arg]
 for it in parsed.items {
  opt := Decision_Arg(it.opt)
  values[opt] = it.value
  present += {opt}
 }
 required := bit_set[Decision_Arg]{.Stdin, .Provider, .Grant_Provider, .Model, .Grant_Model, .Route,
                                 .Grant_Route, .Endpoint, .Grant_Endpoint, .Workspace, .Generation, .Digest}
 if mode == .Public {
  if present & {.Authorize, .Loopback} != {} { return {}, .Invalid }
  if .Authorize_Public not_in present { return {}, .Consent }
  required += {.Credential, .Grant_Credential}
 } else {
  if present & {.Authorize_Public, .Credential, .Grant_Credential} != {} { return {}, .Invalid }
  if .Authorize not_in present { return {}, .Consent }
 }
 if required - present != {} { return {}, .Invalid }
 engine, driver := decision_engine(values[.Provider])
 grant_engine, grant_driver := decision_engine(values[.Grant_Provider])
 if engine == .Unspecified || grant_engine == .Unspecified { return {}, .Unknown_Provider }
 operation, grant_operation := decision_operation(values[.Route]), decision_operation(values[.Grant_Route])
 path, suffix := policy.decision_paths(engine, operation)
 grant_path, grant_suffix := policy.decision_paths(grant_engine, grant_operation)
 if suffix == "" || grant_suffix == "" { return {}, .Unsupported }
 if mode == .Public {
  if values[.Provider] != providers.driver_id(driver) || values[.Grant_Provider] != providers.driver_id(grant_driver) ||
     !public_decision_base(engine, values[.Endpoint]) || !public_decision_base(grant_engine, values[.Grant_Endpoint]) {
   return {}, .Invalid
  }
 } else {
  if .Loopback not_in present { return {}, .Unsupported }
  if !httpturns.loopback_base_valid(values[.Endpoint], path) ||
     !httpturns.loopback_base_valid(values[.Grant_Endpoint], grant_path) { return {}, .Invalid }
 }
 if !providers.valid_model(values[.Model]) || !providers.valid_model(values[.Grant_Model]) ||
    !policy.decision_model_valid(values[.Model]) || !policy.decision_model_valid(values[.Grant_Model]) {
  return {}, .Invalid
 }
 workspace, wok := positive_u64(values[.Workspace])
 generation, gok := positive_u64(values[.Generation])
 digest, dok := decision_digest_arg(values[.Digest])
 if !wok || !gok || !dok { return {}, .Invalid }
 ceiling := u64(PUBLIC_DECISION_DEADLINE_MS) if mode == .Public else u64(policy.TURN_DEADLINE_MS)
 budget := u64(PUBLIC_DECISION_DEADLINE_MS) if mode == .Public else u64(DEFAULT_DEADLINE_MS)
 if .Deadline in present {
  ok: bool
  budget, ok = parse_deadline(values[.Deadline])
  if !ok || budget > ceiling { return {}, .Invalid }
 }
 fd: i32 = -1
 if .Revoke in present {
  ok: bool
  fd, ok = parse_fd(values[.Revoke])
  if !ok { return {}, .Invalid }
 }
 credential_fd: i32 = -1
 if mode == .Public {
  credential, valid := parse_fd(values[.Credential])
  granted, grant_valid := parse_fd(values[.Grant_Credential])
  if !valid || !grant_valid || credential == fd { return {}, .Invalid }
  if credential != granted { return {}, .Denied }
  credential_fd = credential
 }
 records := [1]providers.Decision_Service{{
  enabled = true, id = providers.driver_id(grant_driver), driver = grant_driver,
  model = values[.Grant_Model], base = values[.Grant_Endpoint], revision = 1,
 }}
 service, found := providers.select_decision(records[:], providers.driver_id(driver), values[.Model])
 if !found || operation != grant_operation || values[.Endpoint] != service.base { return {}, .Denied }
 n := copy(target_buf[0][:], values[.Endpoint])
 n += copy(target_buf[0][n:], suffix)
 m := copy(target_buf[1][:], values[.Grant_Endpoint])
 m += copy(target_buf[1][m:], grant_suffix)
 request := policy.Decision_Destination{
  engine = engine, operation = operation, mode = mode, family = policy.Decision_Family(service.family),
  service = service.id, model = values[.Model], base = values[.Endpoint],
  target = string(target_buf[0][:n]), revision = service.revision,
 }
 grant := policy.Decision_Destination{
  engine = grant_engine, operation = grant_operation, mode = mode, family = policy.Decision_Family(service.family),
  service = records[0].id, model = records[0].model, base = records[0].base,
  target = string(target_buf[1][:m]), revision = records[0].revision,
 }
 if request != grant { return {}, .Denied }
 return {request, grant, workspace, generation, budget, digest, fd, credential_fd}, .Execute
}

@(private)
public_decision_base :: proc(engine: policy.Decision_Provider, base: string) -> bool {
 switch engine {
 case .OpenRouter: return base == "https://openrouter.ai/api"
 case .TypeSafe: return base == "https://api.typesafe.ai/v1"
 case .Unspecified: return false
 }
 return false
}
