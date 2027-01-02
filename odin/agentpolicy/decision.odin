package agentpolicy

Decision_Operation :: enum u8 { Invalid, Decisions, Extractions }
Decision_Family :: enum u8 { Other, Perplexity, TypeSafeJev }
Decision_Mode :: enum u8 { Public, Loopback }

Decision_Destination :: struct {
 engine: Decision_Provider,
 operation: Decision_Operation,
 mode: Decision_Mode,
 family: Decision_Family,
 service, model, base, target: string,
 revision: u64,
}

Decision_Clock :: struct { ctx: rawptr, now_ms: proc(rawptr) -> u64 }
Decision_Probe :: struct { ctx: rawptr, requested: proc(rawptr) -> bool }
// Stable, immutable source binding for a synchronous run. Policy compares
// its identity without invoking any of the trusted host callbacks.
Decision_Source :: struct {
 clock: Decision_Clock,
 cancel, revoke: Decision_Probe,
 cleanup_ctx: rawptr,
 cleanup: proc(rawptr) -> bool,
}

// The trusted host keeps reader_identity stable through settlement. Policy
// compares this opaque identity and never dereferences it or reads credentials.
Public_Decision_Authority :: struct {
 consent: bool,
 credential_source_id, generation: u64,
 reader_identity: rawptr,
}

Decision_Binding :: struct {
 destination: Decision_Destination,
 ticket: Ticket,
 workspace_id: u64,
 start_ms, expiry_ms: u64,
 control: ^Control,
 source: ^Decision_Source,
 digest: [32]u8,
 public_authority: Public_Decision_Authority,
}
Decision_Request :: struct {
 binding: Decision_Binding,
 size: u64,
}

Decision_Permission :: struct {
 binding: Decision_Binding,
 // Exact byte count sealed along with the digest at issuance.
 exact_size: u64,
 operations: Operations,
 ceilings: Limits,
}

Decision_Policy :: struct {
 permit: Decision_Permission,
 consent: bool,
 revision, launcher_id, launcher_revision, workspace_revision: u64,
}
Decision_Launcher :: struct {
 permit: Decision_Permission,
 id, revision: u64,
 restricted, allow_launch: bool,
}
Decision_Workspace :: struct {
 permit: Decision_Permission,
 id, revision, launcher_id: u64,
 isolated, allow_launch, allow_read: bool,
}
Decision_Route :: struct {
 request: Decision_Request,
 policy: Decision_Policy,
 launcher: Decision_Launcher,
 workspace: Decision_Workspace,
 limits: Limits,
}
Decision_Reason :: enum u8 { None, Invalid, Unknown_Provider, Unsupported, Denied }

decision_paths :: proc "contextless" (engine: Decision_Provider, operation: Decision_Operation) -> (base, suffix: string) {
 switch engine {
 case .OpenRouter:
  switch operation {
  case .Decisions: return "/api", "/alpha/decisions"
  case .Extractions: return "/api", "/alpha/extractions"
  case .Invalid:
  }
 case .TypeSafe:
  if operation == .Decisions { return "/v1", "/systemone" }
 case .Unspecified:
 }
 return "", ""
}

@(private)
decision_destination_bounded :: proc(d: Decision_Destination) -> bool {
 return len(d.service) > 0 && len(d.service) <= 64 && len(d.model) <= 256 &&
        len(d.base) > 0 && len(d.base) <= 64 && len(d.target) <= 80
}

@(private)
decision_permits :: proc(p: Decision_Permission, r: Decision_Request, limits: Limits) -> bool {
 issued, requested := p.binding, r.binding
 return decision_destination_bounded(issued.destination) &&
        issued.destination == requested.destination &&
        issued.ticket.attempt.generation == requested.ticket.attempt.generation &&
        issued.ticket.attempt.run == requested.ticket.attempt.run &&
        issued.ticket.attempt.owner == requested.ticket.attempt.owner &&
        issued.ticket.attempt.execution == requested.ticket.attempt.execution &&
        issued.ticket.attempt.step == requested.ticket.attempt.step &&
        issued.ticket.attempt.node == requested.ticket.attempt.node &&
        issued.ticket.serial == requested.ticket.serial &&
        issued.workspace_id == requested.workspace_id &&
        issued.start_ms == requested.start_ms && issued.expiry_ms == requested.expiry_ms &&
        issued.control == requested.control && issued.source == requested.source &&
        issued.digest == requested.digest &&
        issued.public_authority == requested.public_authority &&
        p.exact_size == r.size &&
        p.operations == {.Decision} && valid_limits(p.ceilings) && within(limits, p.ceilings)
}

decision_model_valid :: proc(model: string) -> bool { return valid_model(model) }

@(private)
decision_loopback_authority_valid :: proc(base_without_path: string) -> bool {
 prefix :: "http://127.0.0.1:"
 if len(base_without_path) <= len(prefix) || base_without_path[:len(prefix)] != prefix { return false }
 port := base_without_path[len(prefix):]
 if len(port) > 5 || port[0] == '0' { return false }
 value := 0
 for i in 0 ..< len(port) {
  if port[i] < '0' || port[i] > '9' { return false }
  value = value * 10 + int(port[i] - '0')
 }
 return value <= 65535
}

resolve_decision :: proc(r: Decision_Request, p: Decision_Policy, l: Decision_Launcher, w: Decision_Workspace, limits: Limits) -> (Decision_Route, Decision_Reason) {
 return resolve_decision_bound(r, p, l, w, limits, .Loopback, {})
}

resolve_public_decision :: proc(r: Decision_Request, p: Decision_Policy, l: Decision_Launcher, w: Decision_Workspace, limits: Limits, authority: Public_Decision_Authority) -> (Decision_Route, Decision_Reason) {
 return resolve_decision_bound(r, p, l, w, limits, .Public, authority)
}

@(private)
resolve_decision_bound :: proc(r: Decision_Request, p: Decision_Policy, l: Decision_Launcher, w: Decision_Workspace, limits: Limits, mode: Decision_Mode, authority: Public_Decision_Authority) -> (Decision_Route, Decision_Reason) {
 b := r.binding
 d := b.destination
 if d.engine != .OpenRouter && d.engine != .TypeSafe { return {}, .Unknown_Provider }
 path, suffix := decision_paths(d.engine, d.operation)
 if suffix == "" || d.mode != mode || d.family > .TypeSafeJev ||
    (d.family != .Other && (d.engine != .OpenRouter || d.operation != .Decisions)) {
  return {}, .Unsupported
 }
 if !decision_destination_bounded(d) || !valid_model(d.model) || d.revision == 0 ||
    !ticket_valid(b.ticket) || b.workspace_id == 0 || b.control == nil || b.source == nil ||
    b.expiry_ms <= b.start_ms || r.size == 0 || r.size > 65536 || !valid_limits(limits) ||
    b.expiry_ms - b.start_ms != limits.deadline_ms {
  return {}, .Invalid
 }
 if len(d.base) <= len(path) || d.base[len(d.base)-len(path):] != path ||
    len(d.target) != len(d.base) + len(suffix) ||
    d.target[:len(d.base)] != d.base || d.target[len(d.base):] != suffix {
  return {}, .Invalid
 }
 if mode == .Public {
  base := "https://openrouter.ai/api" if d.engine == .OpenRouter else "https://api.typesafe.ai/v1"
  if d.base != base || limits.deadline_ms > 60000 { return {}, .Invalid }
  if !authority.consent || authority.credential_source_id == 0 || authority.reader_identity == nil ||
     authority.generation != b.ticket.attempt.generation {
   return {}, .Denied
  }
 } else if !decision_loopback_authority_valid(d.base[:len(d.base)-len(path)]) {
  return {}, .Invalid
 }
 if b.public_authority != authority { return {}, .Denied }
 if !p.consent || p.revision == 0 || l.id == 0 || l.revision == 0 || w.revision == 0 ||
    p.launcher_id != l.id || p.launcher_revision != l.revision || p.workspace_revision != w.revision ||
    w.launcher_id != l.id || w.id != b.workspace_id ||
    !l.restricted || l.allow_launch || !w.isolated || w.allow_launch || w.allow_read ||
    !decision_permits(p.permit, r, limits) || !decision_permits(l.permit, r, limits) ||
    !decision_permits(w.permit, r, limits) {
  return {}, .Denied
 }
 return {r, p, l, w, limits}, .None
}
