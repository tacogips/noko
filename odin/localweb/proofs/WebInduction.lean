-- Unbounded induction over the exact step alternatives of web.qnt.
-- Reviewed targets:
-- theorem initial_inv : Inv initial
-- theorem preserve (x y : PairState) (h : Inv x) (e : Step x y) : Inv y
-- theorem web_safe (x : PairState) (h : Reach x) : Safe x

import Lean

namespace WebInduction

-- BEGIN generated from web.qnt
structure State where
  phase : String
  requested : Int
  port : Int
  generation : Int
  record : Int
  inventory : String
  profile : String
  status : Int
  code : String

structure Input where
  op : String
  requested : Int
  assigned : Int
  ok : Bool
  method : String
  path : String
  hostPort : Int
  token : Int
  announced : Int
  accumulated : Int
  elapsed : Int
  inventory : String
  mounted : Bool
  navigation : Bool

structure Reply where
  status : Int
  code : String

structure PairState where
  s : State
  inp : Input

def successor : Int :=
  99

def noInput : Input :=
  { op := "init", requested := 0, assigned := 0, ok := true, method := "GET", path := "/healthz", hostPort := 0, token := (-1), announced := 0, accumulated := 0, elapsed := 0, inventory := "empty", mounted := false, navigation := false }

abbrev rootRequestPath (path : String) : Prop :=
  (((path = "/") ∨ (path = "/?x")) ∨ (path = "/nope"))

def capOf (path : String) : Int :=
  (if ((path = "/healthz") ∨ (path = "/overview")) then 0 else (if (path = "/api/v1/auth/status") then 65536 else (if (rootRequestPath path) then 0 else 2097152)))

def expected (state : State) (input : Input) : Reply :=
  (if (input.hostPort ≠ state.port) then { status := 403, code := "invalid_host" } else (if ((input.method ≠ "GET") ∧ ((input.path = "/healthz") ∨ (input.path = "/overview"))) then { status := 405, code := "method_not_allowed" } else (if (((rootRequestPath input.path) ∧ (input.method ≠ "GET")) ∧ (input.method ≠ "HEAD")) then { status := 405, code := "method_not_allowed" } else (if (input.announced > (capOf input.path)) then { status := 413, code := "body_too_large" } else (if (((input.method = "POST") ∧ (input.token ≥ 0)) ∧ (input.token ≠ state.generation)) then { status := 403, code := "invalid_csrf" } else (if (input.path = "/healthz") then { status := 200, code := "health" } else (if (input.path = "/overview") then (if (state.inventory = "empty") then { status := 200, code := "empty" } else { status := 503, code := "unavailable" }) else (if (input.path = "/api/v1/auth/status") then { status := 503, code := "service_unavailable" } else (if ((input.path = "/api/v1/bootstrap") ∧ (input.method = "GET")) then { status := 200, code := "bootstrap" } else (if ((((input.path = "/") ∧ (input.method = "GET")) ∧ (input.mounted = true)) ∧ (input.navigation = true)) then { status := 200, code := "console_html" } else { status := 404, code := "not_found" }))))))))))

def initial : PairState :=
  { s := { phase := "stopped", requested := 0, port := 0, generation := 1, record := 0, inventory := "empty", profile := "default", status := 0, code := "" }, inp := noInput }

def guard_bind (s : State) (_inp : Input) (_wanted : Int) (_assigned : Int) (_ok : Bool) : Prop :=
  ((s.phase = "stopped"))

def input_bind (_s : State) (_inp : Input) (wanted : Int) (assigned : Int) (ok : Bool) : Input :=
  { { { { noInput with op := "bind" } with requested := wanted } with assigned := assigned } with ok := ok }

def action_bind (s : State) (inp : Input) (wanted : Int) (assigned : Int) (ok : Bool) : PairState :=
  { s := ({ { { { { s with phase := (if (ok = true) then "bound" else "stopped") } with requested := wanted } with port := (if (¬ (ok = true)) then 0 else (if (wanted = 0) then assigned else wanted)) } with status := 0 } with code := (if (ok = true) then "" else "bind_failed") }), inp := input_bind s inp wanted assigned ok }

def guard_publish (s : State) (_inp : Input) (_ok : Bool) : Prop :=
  ((s.phase = "bound"))

def input_publish (_s : State) (_inp : Input) (ok : Bool) : Input :=
  { { noInput with op := "publish" } with ok := ok }

def action_publish (s : State) (inp : Input) (ok : Bool) : PairState :=
  { s := ({ { { { { s with phase := (if (ok = true) then "published" else "stopped") } with port := (if (ok = true) then s.port else 0) } with record := (if (ok = true) then s.generation else s.record) } with status := 0 } with code := (if (ok = true) then "" else "publish_failed") }), inp := input_publish s inp ok }

def guard_send (s : State) (_inp : Input) (_method : String) (_path : String) (_hostPort : Int) (_token : Int) (_announced : Int) : Prop :=
  (((s.phase = "published") ∨ (s.phase = "replaced")))

def input_send (s : State) (_inp : Input) (method : String) (path : String) (hostPort : Int) (token : Int) (announced : Int) : Input :=
  let input := { { { { { { noInput with op := "request" } with method := method } with path := path } with hostPort := hostPort } with token := token } with announced := announced }; let _reply := (expected s input); input

def action_send (s : State) (inp : Input) (method : String) (path : String) (hostPort : Int) (token : Int) (announced : Int) : PairState :=
  { s := (let input := { { { { { { noInput with op := "request" } with method := method } with path := path } with hostPort := hostPort } with token := token } with announced := announced }; let reply := (expected s input); { { s with status := reply.status } with code := reply.code }), inp := input_send s inp method path hostPort token announced }

def guard_stream (s : State) (_inp : Input) (_path : String) (_accumulated : Int) (_incoming : Int) : Prop :=
  ((s.phase = "published"))

def input_stream (_s : State) (_inp : Input) (path : String) (accumulated : Int) (incoming : Int) : Input :=
  { { { { noInput with op := "stream" } with path := path } with accumulated := accumulated } with announced := incoming }

def action_stream (s : State) (inp : Input) (path : String) (accumulated : Int) (incoming : Int) : PairState :=
  { s := ({ { s with status := (if ((accumulated + incoming) ≤ (capOf path)) then 0 else 413) } with code := (if ((accumulated + incoming) ≤ (capOf path)) then "" else "body_too_large") }), inp := input_stream s inp path accumulated incoming }

def guard_send_root (s : State) (_inp : Input) (_method : String) (_path : String) (_hostPort : Int) (_announced : Int) (_mounted : Bool) (_navigation : Bool) : Prop :=
  (((s.phase = "published") ∨ (s.phase = "replaced")))

def input_send_root (s : State) (_inp : Input) (method : String) (path : String) (hostPort : Int) (announced : Int) (mounted : Bool) (navigation : Bool) : Input :=
  let input := { { { { { { { noInput with op := "request" } with method := method } with path := path } with hostPort := hostPort } with announced := announced } with mounted := mounted } with navigation := navigation }; let _reply := (expected s input); input

def action_send_root (s : State) (inp : Input) (method : String) (path : String) (hostPort : Int) (announced : Int) (mounted : Bool) (navigation : Bool) : PairState :=
  { s := (let input := { { { { { { { noInput with op := "request" } with method := method } with path := path } with hostPort := hostPort } with announced := announced } with mounted := mounted } with navigation := navigation }; let reply := (expected s input); { { s with status := reply.status } with code := reply.code }), inp := input_send_root s inp method path hostPort announced mounted navigation }

def guard_stream_root (s : State) (_inp : Input) (_incoming : Int) : Prop :=
  ((s.phase = "published"))

def input_stream_root (s : State) (_inp : Input) (incoming : Int) : Input :=
  let fits := (incoming ≤ (capOf "/")); letI : Decidable fits := inferInstanceAs (Decidable (incoming ≤ (capOf "/"))); { { { { { noInput with op := "stream" } with method := "GET" } with path := "/" } with hostPort := s.port } with announced := incoming }

def action_stream_root (s : State) (inp : Input) (incoming : Int) : PairState :=
  { s := (let fits := (incoming ≤ (capOf "/")); letI : Decidable fits := inferInstanceAs (Decidable (incoming ≤ (capOf "/"))); { { s with status := (if fits then 0 else 413) } with code := (if fits then "" else "body_too_large") }), inp := input_stream_root s inp incoming }

def guard_expire (s : State) (_inp : Input) (_elapsed : Int) : Prop :=
  ((s.phase = "published"))

def input_expire (_s : State) (_inp : Input) (elapsed : Int) : Input :=
  { { noInput with op := "expire" } with elapsed := elapsed }

def action_expire (s : State) (inp : Input) (elapsed : Int) : PairState :=
  { s := ({ { s with status := (if (elapsed ≥ 15000) then 408 else 0) } with code := (if (elapsed ≥ 15000) then "read_timeout" else "") }), inp := input_expire s inp elapsed }

def guard_change (_s : State) (_inp : Input) (_found : String) : Prop :=
  True

def input_change (_s : State) (_inp : Input) (found : String) : Input :=
  { { noInput with op := "inventory" } with inventory := found }

def action_change (s : State) (inp : Input) (found : String) : PairState :=
  { s := ({ { { s with inventory := found } with status := 0 } with code := "" }), inp := input_change s inp found }

def guard_probe (_s : State) (_inp : Input) : Prop :=
  True

def input_probe (_s : State) (_inp : Input) : Input :=
  { noInput with op := "probe" }

def action_probe (s : State) (inp : Input) : PairState :=
  { s := ((if (s.record = 0) then { { s with status := 0 } with code := "no_state" } else (if ((s.phase = "published") ∧ (s.record = s.generation)) then { { s with status := 200 } with code := "health" } else { { s with status := 0 } with code := "refused" }))), inp := input_probe s inp }

def guard_replace (s : State) (_inp : Input) : Prop :=
  ((s.phase = "published"))

def input_replace (_s : State) (_inp : Input) : Input :=
  { noInput with op := "replace" }

def action_replace (s : State) (inp : Input) : PairState :=
  { s := ({ { { { s with phase := "replaced" } with record := successor } with status := 0 } with code := "" }), inp := input_replace s inp }

def guard_stop (s : State) (_inp : Input) : Prop :=
  (((s.phase = "published") ∨ (s.phase = "replaced")))

def input_stop (_s : State) (_inp : Input) : Input :=
  { noInput with op := "stop" }

def action_stop (s : State) (inp : Input) : PairState :=
  { s := ({ { { { s with phase := "stopping" } with record := (if (s.record = s.generation) then 0 else s.record) } with status := 0 } with code := "" }), inp := input_stop s inp }

def guard_exit_host (s : State) (_inp : Input) : Prop :=
  ((s.phase = "stopping"))

def input_exit_host (_s : State) (_inp : Input) : Input :=
  { noInput with op := "exit" }

def action_exit_host (s : State) (inp : Input) : PairState :=
  { s := ({ { { { { s with phase := "stopped" } with port := 0 } with generation := (s.generation + 1) } with status := 0 } with code := "" }), inp := input_exit_host s inp }

inductive Label where
  | bind : Int → Bool → Label
  | publish : Bool → Label
  | send : String → String → Int → Int → Int → Label
  | stream : Int → Int → Label
  | send_root : String → String → Int → Int → Bool → Bool → Label
  | stream_root : Int → Label
  | expire : Int → Label
  | change : String → Label
  | probe : Label
  | replace : Label
  | stop : Label
  | exit_host : Label

def Choices : Label → Prop
  | .bind wanted ok => (wanted = 0 ∨ wanted = 8787) ∧ (ok = true ∨ ok = false)
  | .publish ok => (ok = true ∨ ok = false)
  | .send method path offset token announced => (method = "GET" ∨ method = "POST") ∧ (path = "/healthz" ∨ path = "/overview" ∨ path = "/api/v1/bootstrap" ∨ path = "/api/v1/auth/status" ∨ path = "/api/v1/x") ∧ (offset = 0 ∨ offset = 1) ∧ (token = (-1) ∨ token = 1 ∨ token = 2) ∧ (announced = 0 ∨ announced = 1 ∨ announced = 65536 ∨ announced = 65537 ∨ announced = 2097152 ∨ announced = 2097153)
  | .stream accumulated incoming => (accumulated = 0 ∨ accumulated = 65535 ∨ accumulated = 65536) ∧ (incoming = 0 ∨ incoming = 1 ∨ incoming = 2)
  | .send_root method path offset announced mounted navigation => (method = "GET" ∨ method = "HEAD" ∨ method = "POST") ∧ (path = "/" ∨ path = "/?x" ∨ path = "/nope") ∧ (offset = 0 ∨ offset = 1) ∧ (announced = 0 ∨ announced = 1) ∧ (mounted = false ∨ mounted = true) ∧ (navigation = false ∨ navigation = true)
  | .stream_root incoming => (incoming = 0 ∨ incoming = 1)
  | .expire elapsed => (elapsed = 0 ∨ elapsed = 14999 ∨ elapsed = 15000)
  | .change found => (found = "empty" ∨ found = "present" ∨ found = "unreadable")
  | .probe => True
  | .replace => True
  | .stop => True
  | .exit_host => True

def enabled (x : PairState) : Label → Prop :=
  let s := x.s; let inp := x.inp
  fun
    | .bind wanted ok => guard_bind s inp wanted 4100 ok
    | .publish ok => guard_publish s inp ok
    | .send method path offset token announced => guard_send s inp method path (s.port + offset) token announced
    | .stream accumulated incoming => guard_stream s inp "/api/v1/auth/status" accumulated incoming
    | .send_root method path offset announced mounted navigation => guard_send_root s inp method path (s.port + offset) announced mounted navigation
    | .stream_root incoming => guard_stream_root s inp incoming
    | .expire elapsed => guard_expire s inp elapsed
    | .change found => guard_change s inp found
    | .probe => guard_probe s inp
    | .replace => guard_replace s inp
    | .stop => guard_stop s inp
    | .exit_host => guard_exit_host s inp

def advance (x : PairState) : Label → PairState :=
  let s := x.s; let inp := x.inp
  fun
    | .bind wanted ok => action_bind s inp wanted 4100 ok
    | .publish ok => action_publish s inp ok
    | .send method path offset token announced => action_send s inp method path (s.port + offset) token announced
    | .stream accumulated incoming => action_stream s inp "/api/v1/auth/status" accumulated incoming
    | .send_root method path offset announced mounted navigation => action_send_root s inp method path (s.port + offset) announced mounted navigation
    | .stream_root incoming => action_stream_root s inp incoming
    | .expire elapsed => action_expire s inp elapsed
    | .change found => action_change s inp found
    | .probe => action_probe s inp
    | .replace => action_replace s inp
    | .stop => action_stop s inp
    | .exit_host => action_exit_host s inp

inductive Edge (x : PairState) : Label → PairState → Prop where
  | bind {wanted : Int} {ok : Bool} {y : PairState} : Choices (.bind wanted ok) → enabled x (.bind wanted ok) →
      y = advance x (.bind wanted ok) → Edge x (.bind wanted ok) y
  | publish {ok : Bool} {y : PairState} : Choices (.publish ok) → enabled x (.publish ok) →
      y = advance x (.publish ok) → Edge x (.publish ok) y
  | send {method : String} {path : String} {offset : Int} {token : Int} {announced : Int} {y : PairState} : Choices (.send method path offset token announced) → enabled x (.send method path offset token announced) →
      y = advance x (.send method path offset token announced) → Edge x (.send method path offset token announced) y
  | stream {accumulated : Int} {incoming : Int} {y : PairState} : Choices (.stream accumulated incoming) → enabled x (.stream accumulated incoming) →
      y = advance x (.stream accumulated incoming) → Edge x (.stream accumulated incoming) y
  | send_root {method : String} {path : String} {offset : Int} {announced : Int} {mounted : Bool} {navigation : Bool} {y : PairState} : Choices (.send_root method path offset announced mounted navigation) → enabled x (.send_root method path offset announced mounted navigation) →
      y = advance x (.send_root method path offset announced mounted navigation) → Edge x (.send_root method path offset announced mounted navigation) y
  | stream_root {incoming : Int} {y : PairState} : Choices (.stream_root incoming) → enabled x (.stream_root incoming) →
      y = advance x (.stream_root incoming) → Edge x (.stream_root incoming) y
  | expire {elapsed : Int} {y : PairState} : Choices (.expire elapsed) → enabled x (.expire elapsed) →
      y = advance x (.expire elapsed) → Edge x (.expire elapsed) y
  | change {found : String} {y : PairState} : Choices (.change found) → enabled x (.change found) →
      y = advance x (.change found) → Edge x (.change found) y
  | probe {y : PairState} : Choices .probe → enabled x .probe →
      y = advance x .probe → Edge x .probe y
  | replace {y : PairState} : Choices .replace → enabled x .replace →
      y = advance x .replace → Edge x .replace y
  | stop {y : PairState} : Choices .stop → enabled x .stop →
      y = advance x .stop → Edge x .stop y
  | exit_host {y : PairState} : Choices .exit_host → enabled x .exit_host →
      y = advance x .exit_host → Edge x .exit_host y

def Step (x y : PairState) : Prop := ∃ label, Edge x label y

inductive Reach : PairState → Prop where
  | init : Reach initial
  | next {x y : PairState} : Reach x → Step x y → Reach y

def Safe (x : PairState) : Prop :=
  let s := x.s; let inp := x.inp
  ((s.phase = "stopped") ∨ (s.port > 0)) ∧
  (((s.status ≠ 200) ∨ (s.code ≠ "empty")) ∨ (s.inventory = "empty")) ∧
  ((s.phase ≠ "published") ∨ (s.record = s.generation)) ∧
  (((((s.phase = "published") ∨ (s.phase = "replaced")) ∧ (inp.op = "request")) ∧ (rootRequestPath inp.path)) → (((s.status = 200) ∧ (s.code = "console_html")) ↔ ((((((inp.path = "/") ∧ (inp.method = "GET")) ∧ (inp.hostPort = s.port)) ∧ (inp.announced = 0)) ∧ (inp.mounted = true)) ∧ (inp.navigation = true))))

-- up ["then",["call","bind",[["literal",0],["literal",4100],["literal",true]]],[["call","publish",[["literal",true]]]]]
-- bindFailure_run ["expect",["then",["then",["name","init"],[["call","bind",[["literal",8787],["literal",0],["literal",false]]]]],[["name","probe"]]],[["and",["==",["field",["name","s"],"phase"],["literal","stopped"]],["==",["field",["name","s"],"code"],["literal","no_state"]]]]]
-- publicationRollback_run ["expect",["then",["then",["then",["name","init"],[["call","bind",[["literal",0],["literal",4100],["literal",true]]]]],[["call","publish",[["literal",false]]]]],[["name","probe"]]],[["and",["==",["field",["name","s"],"record"],["literal",0]],["==",["field",["name","s"],"phase"],["literal","stopped"]]]]]
-- repeatedReads_run ["expect",["then",["then",["then",["then",["then",["then",["then",["then",["then",["name","init"],[["call","bind",[["literal",8787],["literal",0],["literal",true]]]]],[["call","publish",[["literal",true]]]]],[["call","send",[["literal","GET"],["literal","/healthz"],["literal",8787],["literal",-1],["literal",0]]]]],[["call","send",[["literal","GET"],["literal","/healthz"],["literal",8787],["literal",-1],["literal",0]]]]],[["call","send",[["literal","GET"],["literal","/api/v1/bootstrap"],["literal",8787],["literal",-1],["literal",0]]]]],[["call","send",[["literal","POST"],["literal","/api/v1/bootstrap"],["literal",8787],["literal",-1],["literal",0]]]]],[["call","send",[["literal","GET"],["literal","/api/v1/auth/status"],["literal",8787],["literal",-1],["literal",65536]]]]],[["call","send",[["literal","POST"],["literal","/healthz"],["literal",8787],["literal",-1],["literal",0]]]]],[["name","probe"]]],[["==",["field",["name","s"],"code"],["literal","health"]]]]
-- inventoryChange_run ["expect",["then",["then",["then",["then",["then",["then",["then",["then",["then",["name","init"],[["call","bind",[["literal",0],["literal",4100],["literal",true]]]]],[["call","publish",[["literal",true]]]]],[["call","send",[["literal","GET"],["literal","/overview"],["literal",4100],["literal",-1],["literal",0]]]]],[["call","change",[["literal","present"]]]]],[["call","send",[["literal","GET"],["literal","/overview"],["literal",4100],["literal",-1],["literal",0]]]]],[["call","change",[["literal","unreadable"]]]]],[["call","send",[["literal","GET"],["literal","/overview"],["literal",4100],["literal",-1],["literal",0]]]]],[["call","change",[["literal","empty"]]]]],[["call","send",[["literal","GET"],["literal","/overview"],["literal",4100],["literal",-1],["literal",0]]]]],[["==",["field",["name","s"],"status"],["literal",200]]]]
-- badAuthority_run ["expect",["then",["then",["then",["name","init"],[["call","bind",[["literal",0],["literal",4100],["literal",true]]]]],[["call","publish",[["literal",true]]]]],[["call","send",[["literal","GET"],["literal","/healthz"],["literal",4101],["literal",-1],["literal",0]]]]],[["==",["field",["name","s"],"status"],["literal",403]]]]
-- oversizedInput_run ["expect",["then",["then",["then",["then",["then",["then",["then",["name","init"],[["call","bind",[["literal",0],["literal",4100],["literal",true]]]]],[["call","publish",[["literal",true]]]]],[["call","send",[["literal","POST"],["literal","/api/v1/x"],["literal",4100],["literal",-1],["literal",2097152]]]]],[["call","send",[["literal","POST"],["literal","/api/v1/x"],["literal",4100],["literal",-1],["literal",2097153]]]]],[["call","send",[["literal","GET"],["literal","/healthz"],["literal",4100],["literal",-1],["literal",1]]]]],[["call","stream",[["literal","/api/v1/auth/status"],["literal",65535],["literal",1]]]]],[["call","stream",[["literal","/api/v1/auth/status"],["literal",65536],["literal",1]]]]],[["==",["field",["name","s"],"status"],["literal",413]]]]
-- expiry_run ["expect",["then",["then",["then",["then",["name","init"],[["call","bind",[["literal",0],["literal",4100],["literal",true]]]]],[["call","publish",[["literal",true]]]]],[["call","expire",[["literal",14999]]]]],[["call","expire",[["literal",15000]]]]],[["==",["field",["name","s"],"status"],["literal",408]]]]
-- staleCsrf_run ["expect",["then",["then",["then",["then",["then",["then",["then",["name","init"],[["call","bind",[["literal",0],["literal",4100],["literal",true]]]]],[["call","publish",[["literal",true]]]]],[["call","send",[["literal","POST"],["literal","/api/v1/x"],["literal",4100],["literal",1],["literal",0]]]]],[["name","stop"]]],[["name","exit_host"]]],[["name","up"]]],[["call","send",[["literal","POST"],["literal","/api/v1/x"],["literal",4100],["literal",1],["literal",0]]]]],[["==",["field",["name","s"],"code"],["literal","invalid_csrf"]]]]
-- refusedProbe_run ["expect",["then",["then",["then",["then",["name","init"],[["call","bind",[["literal",0],["literal",4100],["literal",true]]]]],[["call","publish",[["literal",true]]]]],[["name","replace"]]],[["name","probe"]]],[["==",["field",["name","s"],"code"],["literal","refused"]]]]
-- successorPreservation_run ["expect",["then",["then",["then",["then",["then",["then",["name","init"],[["call","bind",[["literal",0],["literal",4100],["literal",true]]]]],[["call","publish",[["literal",true]]]]],[["name","replace"]]],[["name","stop"]]],[["name","exit_host"]]],[["name","probe"]]],[["==",["field",["name","s"],"record"],["name","successor"]]]]
-- consoleEntry_run ["expect",["then",["expect",["then",["expect",["then",["expect",["then",["then",["name","init"],[["name","up"]]],[["call","send_root",[["literal","GET"],["literal","/"],["literal",4100],["literal",0],["literal",true],["literal",false]]]]],[["and",["==",["field",["name","s"],"status"],["literal",404]],["==",["field",["name","s"],"code"],["literal","not_found"]]]]],[["call","send_root",[["literal","GET"],["literal","/"],["literal",4100],["literal",0],["literal",true],["literal",true]]]]],[["and",["==",["field",["name","s"],"status"],["literal",200]],["==",["field",["name","s"],"code"],["literal","console_html"]]]]],[["call","send_root",[["literal","GET"],["literal","/?x"],["literal",4100],["literal",0],["literal",true],["literal",true]]]]],[["and",["==",["field",["name","s"],"status"],["literal",404]],["==",["field",["name","s"],"code"],["literal","not_found"]]]]],[["call","send_root",[["literal","GET"],["literal","/nope"],["literal",4100],["literal",0],["literal",true],["literal",true]]]]],[["and",["==",["field",["name","s"],"status"],["literal",404]],["==",["field",["name","s"],"code"],["literal","not_found"]]]]]
-- consoleRefusal_run ["expect",["then",["expect",["then",["expect",["then",["expect",["then",["expect",["then",["expect",["then",["then",["name","init"],[["name","up"]]],[["call","send_root",[["literal","GET"],["literal","/"],["literal",4100],["literal",0],["literal",false],["literal",true]]]]],[["and",["==",["field",["name","s"],"status"],["literal",404]],["==",["field",["name","s"],"code"],["literal","not_found"]]]]],[["call","send_root",[["literal","GET"],["literal","/"],["literal",4101],["literal",0],["literal",true],["literal",true]]]]],[["and",["==",["field",["name","s"],"status"],["literal",403]],["==",["field",["name","s"],"code"],["literal","invalid_host"]]]]],[["call","send_root",[["literal","HEAD"],["literal","/"],["literal",4100],["literal",0],["literal",true],["literal",true]]]]],[["and",["==",["field",["name","s"],"status"],["literal",404]],["==",["field",["name","s"],"code"],["literal","not_found"]]]]],[["call","send_root",[["literal","POST"],["literal","/"],["literal",4100],["literal",0],["literal",true],["literal",true]]]]],[["and",["==",["field",["name","s"],"status"],["literal",405]],["==",["field",["name","s"],"code"],["literal","method_not_allowed"]]]]],[["call","send_root",[["literal","GET"],["literal","/"],["literal",4100],["literal",1],["literal",true],["literal",true]]]]],[["and",["==",["field",["name","s"],"status"],["literal",413]],["==",["field",["name","s"],"code"],["literal","body_too_large"]]]]],[["call","stream_root",[["literal",1]]]]],[["and",["==",["field",["name","s"],"status"],["literal",413]],["==",["field",["name","s"],"code"],["literal","body_too_large"]]]]]
-- consoleRestart_run ["expect",["then",["expect",["then",["then",["then",["then",["then",["then",["name","init"],[["name","up"]]],[["name","stop"]]],[["name","exit_host"]]],[["call","bind",[["literal",0],["literal",4101],["literal",true]]]]],[["call","publish",[["literal",true]]]]],[["call","send_root",[["literal","GET"],["literal","/"],["literal",4100],["literal",0],["literal",true],["literal",true]]]]],[["and",["==",["field",["name","s"],"status"],["literal",403]],["==",["field",["name","s"],"code"],["literal","invalid_host"]]]]],[["call","send_root",[["literal","GET"],["literal","/"],["literal",4101],["literal",0],["literal",true],["literal",true]]]]],[["and",["==",["field",["name","s"],"status"],["literal",200]],["==",["field",["name","s"],"code"],["literal","console_html"]]]]]
-- END generated from web.qnt

def Inventory (v : String) : Prop :=
  v = "empty" ∨ v = "present" ∨ v = "unreadable"

def LivePort (port : Int) : Prop := port = 4100 ∨ port = 8787

def Ports (phase : String) (port : Int) : Prop :=
  (phase = "stopped" → port = 0) ∧ (phase ≠ "stopped" → LivePort port)

def PhaseRecord (phase : String) (g record : Int) : Prop :=
  (phase = "published" ∧ record = g) ∨
  (phase = "replaced" ∧ record = 99) ∨
  ((phase = "stopped" ∨ phase = "bound" ∨ phase = "stopping") ∧ (record = 0 ∨ record = 99))

def Shape (s : State) : Prop :=
  0 < s.generation ∧ Inventory s.inventory ∧ Ports s.phase s.port ∧
  PhaseRecord s.phase s.generation s.record

def Inv (x : PairState) : Prop := Safe x ∧ Shape x.s

def Serving (phase : String) : Prop := phase = "published" ∨ phase = "replaced"

def EmptyReply (status : Int) (code inventory : String) : Prop :=
  (status ≠ 200 ∨ code ≠ "empty") ∨ inventory = "empty"

def ConsoleReply (status : Int) (code : String) : Prop :=
  status = 200 ∧ code = "console_html"

def ConsoleInput (input : Input) (port : Int) : Prop :=
  ((((input.path = "/" ∧ input.method = "GET") ∧ input.hostPort = port) ∧
    input.announced = 0) ∧ input.mounted = true) ∧ input.navigation = true

private theorem assemble (x : PairState) (shape : Shape x.s)
    (empty : EmptyReply x.s.status x.s.code x.s.inventory)
    (root : ((Serving x.s.phase ∧ x.inp.op = "request") ∧ rootRequestPath x.inp.path) →
      (ConsoleReply x.s.status x.s.code ↔ ConsoleInput x.inp x.s.port)) : Inv x := by
  rcases shape with ⟨gen, inventory, ports, phase⟩
  refine ⟨⟨?_, empty, ?_, root⟩, ⟨gen, inventory, ports, phase⟩⟩
  · by_cases stopped : x.s.phase = "stopped"
    · exact Or.inl stopped
    · have live := ports.2 stopped
      exact Or.inr (by rcases live with h | h <;> omega)
  · by_cases published : x.s.phase = "published"
    · exact Or.inr (by simpa [PhaseRecord, published] using phase)
    · exact Or.inl published

private theorem quiet (x : PairState) (shape : Shape x.s)
    (reply : x.s.status ≠ 200 ∨ x.s.code ≠ "empty")
    (op : x.inp.op ≠ "request") : Inv x :=
  assemble x shape (Or.inl reply) (fun h => False.elim (op h.1.2))

theorem initial_inv : Inv initial := by
  apply quiet
  · simp [Shape, Ports, PhaseRecord, Inventory, initial]
  · simp [initial]
  · change "init" ≠ "request"
    decide

-- The two tables specify the reply without using the translated evaluator.
def ordinaryCap (path : String) : Int :=
  if path = "/healthz" ∨ path = "/overview" then 0
  else if path = "/api/v1/auth/status" then 65536
  else 2097152

def ordinaryReply (g : Int) (inventory method path : String)
    (offset token announced : Int) : Reply :=
  if offset ≠ 0 then ⟨403, "invalid_host"⟩
  else if method ≠ "GET" ∧ (path = "/healthz" ∨ path = "/overview") then
    ⟨405, "method_not_allowed"⟩
  else if announced > ordinaryCap path then ⟨413, "body_too_large"⟩
  else if method = "POST" ∧ (0 ≤ token ∧ token ≠ g) then ⟨403, "invalid_csrf"⟩
  else if path = "/healthz" then ⟨200, "health"⟩
  else if path = "/overview" then
    if inventory = "empty" then ⟨200, "empty"⟩ else ⟨503, "unavailable"⟩
  else if path = "/api/v1/auth/status" then ⟨503, "service_unavailable"⟩
  else if path = "/api/v1/bootstrap" ∧ method = "GET" then ⟨200, "bootstrap"⟩
  else ⟨404, "not_found"⟩

def rootReply (method path : String) (offset announced : Int) (mounted navigation : Bool) : Reply :=
  if offset ≠ 0 then ⟨403, "invalid_host"⟩
  else if method = "POST" then ⟨405, "method_not_allowed"⟩
  else if announced > 0 then ⟨413, "body_too_large"⟩
  else if ((path = "/" ∧ method = "GET") ∧ mounted = true) ∧ navigation = true then
    ⟨200, "console_html"⟩
  else ⟨404, "not_found"⟩

theorem ordinary_exact (x : PairState) (method path : String) (offset token announced : Int)
    (domain : Choices (.send method path offset token announced)) :
    expected x.s (input_send x.s x.inp method path (x.s.port + offset) token announced) =
      ordinaryReply x.s.generation x.s.inventory method path offset token announced := by
  have host : x.s.port + offset ≠ x.s.port ↔ offset ≠ 0 := by omega
  rcases domain with ⟨methods, paths, _, _, _⟩
  rcases methods with rfl | rfl <;>
    rcases paths with rfl | rfl | rfl | rfl | rfl <;>
    simp [expected, input_send, noInput, ordinaryReply, ordinaryCap, capOf, rootRequestPath, host]

theorem root_exact (x : PairState) (method path : String) (offset announced : Int)
    (mounted navigation : Bool) (domain : Choices (.send_root method path offset announced mounted navigation)) :
    expected x.s (input_send_root x.s x.inp method path (x.s.port + offset) announced mounted navigation) =
      rootReply method path offset announced mounted navigation := by
  have host : x.s.port + offset ≠ x.s.port ↔ offset ≠ 0 := by omega
  rcases domain with ⟨methods, paths, _, _, _, _⟩
  rcases methods with rfl | rfl | rfl <;>
    rcases paths with rfl | rfl | rfl <;>
    simp [expected, input_send_root, noInput, capOf, rootRequestPath, rootReply, host]

private theorem empty_if (guard : Prop) [Decidable guard] (yes no : Reply) (inventory : String)
    (onTrue : guard → EmptyReply yes.status yes.code inventory)
    (onFalse : ¬guard → EmptyReply no.status no.code inventory) :
    EmptyReply (if guard then yes else no).status (if guard then yes else no).code inventory := by
  by_cases holds : guard
  · rw [if_pos holds]
    exact onTrue holds
  · rw [if_neg holds]
    exact onFalse holds

private theorem ordinary_empty (g : Int) (inventory method path : String) (offset token announced : Int) :
    EmptyReply (ordinaryReply g inventory method path offset token announced).status
      (ordinaryReply g inventory method path offset token announced).code inventory := by
  unfold ordinaryReply
  repeat' (apply empty_if <;> intro)
  all_goals first | exact Or.inr (by assumption) | simp [EmptyReply]

private theorem root_never_empty (method path : String) (offset announced : Int)
    (mounted navigation : Bool) (inventory : String) :
    EmptyReply (rootReply method path offset announced mounted navigation).status
      (rootReply method path offset announced mounted navigation).code inventory := by
  unfold rootReply
  repeat' (apply empty_if <;> intro)
  all_goals simp [EmptyReply]

private theorem root_selects (x : PairState) (method path : String) (offset announced : Int)
    (mounted navigation : Bool) (domain : Choices (.send_root method path offset announced mounted navigation)) :
    ConsoleReply (rootReply method path offset announced mounted navigation).status
      (rootReply method path offset announced mounted navigation).code ↔
    ConsoleInput (input_send_root x.s x.inp method path (x.s.port + offset) announced mounted navigation) x.s.port := by
  have host : x.s.port + offset = x.s.port ↔ offset = 0 := by omega
  rcases domain with ⟨methods, _, offsets, sizes, _, _⟩
  rcases methods with rfl | rfl | rfl <;> rcases offsets with rfl | rfl <;> rcases sizes with rfl | rfl <;>
    simp [rootReply, ConsoleReply, ConsoleInput, input_send_root, noInput, host, and_assoc] <;>
    split <;> simp_all

theorem root_necessity (x : PairState) (method path : String) (offset announced : Int)
    (mounted navigation : Bool) (domain : Choices (.send_root method path offset announced mounted navigation)) :
    let y := advance x (.send_root method path offset announced mounted navigation)
    ConsoleReply y.s.status y.s.code → ConsoleInput y.inp y.s.port := by
  have table := root_exact x method path offset announced mounted navigation domain
  have select := root_selects x method path offset announced mounted navigation domain
  change ConsoleReply
    (expected x.s (input_send_root x.s x.inp method path (x.s.port + offset) announced mounted navigation)).status
    (expected x.s (input_send_root x.s x.inp method path (x.s.port + offset) announced mounted navigation)).code → _
  rw [table]
  exact select.mp

theorem root_sufficiency (x : PairState) (method path : String) (offset announced : Int)
    (mounted navigation : Bool) (domain : Choices (.send_root method path offset announced mounted navigation)) :
    let y := advance x (.send_root method path offset announced mounted navigation)
    ConsoleInput y.inp y.s.port → ConsoleReply y.s.status y.s.code := by
  have table := root_exact x method path offset announced mounted navigation domain
  have select := root_selects x method path offset announced mounted navigation domain
  change _ → ConsoleReply
    (expected x.s (input_send_root x.s x.inp method path (x.s.port + offset) announced mounted navigation)).status
    (expected x.s (input_send_root x.s x.inp method path (x.s.port + offset) announced mounted navigation)).code
  rw [table]
  exact select.mpr

-- The indexed edges expose both primed values, including all defaults and frames.
theorem edge_equations {x y : PairState} {label : Label} (e : Edge x label y) :
    Choices label ∧ enabled x label ∧
    y.s = (advance x label).s ∧ y.inp = (advance x label).inp := by
  cases e <;> rename_i domain guard updates <;>
    exact ⟨domain, guard, congrArg PairState.s updates, congrArg PairState.inp updates⟩

theorem edge_of {x : PairState} {label : Label}
    (domain : Choices label) (guard : enabled x label) : Edge x label (advance x label) := by
  cases label <;> first
    | exact .bind domain guard rfl
    | exact .publish domain guard rfl
    | exact .send domain guard rfl
    | exact .stream domain guard rfl
    | exact .send_root domain guard rfl
    | exact .stream_root domain guard rfl
    | exact .expire domain guard rfl
    | exact .change domain guard rfl
    | exact .probe domain guard rfl
    | exact .replace domain guard rfl
    | exact .stop domain guard rfl
    | exact .exit_host domain guard rfl

private theorem bind_inv (x : PairState) (wanted : Int) (ok : Bool)
    (shape : Shape x.s) (domain : Choices (.bind wanted ok)) (stopped : enabled x (.bind wanted ok)) :
    Inv (advance x (.bind wanted ok)) := by
  change x.s.phase = "stopped" at stopped
  obtain ⟨gen, inventory, _, record⟩ := shape
  have retained : x.s.record = 0 ∨ x.s.record = 99 := by
    simpa [PhaseRecord, stopped] using record
  obtain ⟨wantedDomain, _⟩ := domain
  rcases wantedDomain with rfl | rfl <;> cases ok <;> apply quiet <;>
    simp [advance, action_bind, input_bind, Shape, Ports, LivePort, PhaseRecord, gen, inventory, retained]

private theorem publish_inv (x : PairState) (ok : Bool)
    (shape : Shape x.s) (bound : enabled x (.publish ok)) :
    Inv (advance x (.publish ok)) := by
  change x.s.phase = "bound" at bound
  obtain ⟨gen, inventory, ports, record⟩ := shape
  have live : LivePort x.s.port := by simpa [Ports, bound] using ports
  have retained : x.s.record = 0 ∨ x.s.record = 99 := by
    simpa [PhaseRecord, bound] using record
  cases ok <;> apply quiet <;>
    simp [advance, action_publish, input_publish, Shape, Ports, PhaseRecord, gen, inventory, live, retained]

private theorem send_inv (x : PairState) (method path : String) (offset token announced : Int)
    (shape : Shape x.s) (domain : Choices (.send method path offset token announced)) :
    Inv (advance x (.send method path offset token announced)) := by
  have table := ordinary_exact x method path offset token announced domain
  apply assemble
  · exact shape
  · change EmptyReply
      (expected x.s (input_send x.s x.inp method path (x.s.port + offset) token announced)).status
      (expected x.s (input_send x.s x.inp method path (x.s.port + offset) token announced)).code x.s.inventory
    rw [table]
    exact ordinary_empty _ _ _ _ _ _ _
  · intro antecedent
    have pathIsRoot : rootRequestPath path := antecedent.2
    obtain ⟨_, paths, _, _, _⟩ := domain
    rcases paths with rfl | rfl | rfl | rfl | rfl <;> simp [rootRequestPath] at pathIsRoot

private theorem send_root_inv (x : PairState) (method path : String) (offset announced : Int)
    (mounted navigation : Bool) (shape : Shape x.s)
    (domain : Choices (.send_root method path offset announced mounted navigation)) :
    Inv (advance x (.send_root method path offset announced mounted navigation)) := by
  have table := root_exact x method path offset announced mounted navigation domain
  apply assemble
  · exact shape
  · change EmptyReply
      (expected x.s (input_send_root x.s x.inp method path (x.s.port + offset) announced mounted navigation)).status
      (expected x.s (input_send_root x.s x.inp method path (x.s.port + offset) announced mounted navigation)).code x.s.inventory
    rw [table]
    exact root_never_empty _ _ _ _ _ _ _
  · intro _
    exact ⟨root_necessity x method path offset announced mounted navigation domain,
      root_sufficiency x method path offset announced mounted navigation domain⟩

private theorem stream_inv (x : PairState) (accumulated incoming : Int) (shape : Shape x.s) :
    Inv (advance x (.stream accumulated incoming)) := by
  apply quiet
  · exact shape
  · change (if accumulated + incoming ≤ capOf "/api/v1/auth/status" then 0 else 413 : Int) ≠ 200 ∨ _
    left
    split <;> decide
  · change "stream" ≠ "request"
    decide

private theorem stream_root_inv (x : PairState) (incoming : Int) (shape : Shape x.s) :
    Inv (advance x (.stream_root incoming)) := by
  apply quiet
  · exact shape
  · change (if incoming ≤ capOf "/" then 0 else 413 : Int) ≠ 200 ∨ _
    left
    split <;> decide
  · change "stream" ≠ "request"
    decide

private theorem expire_inv (x : PairState) (elapsed : Int) (shape : Shape x.s) :
    Inv (advance x (.expire elapsed)) := by
  apply quiet
  · exact shape
  · change (if elapsed ≥ 15000 then 408 else 0 : Int) ≠ 200 ∨ _
    left
    split <;> decide
  · change "expire" ≠ "request"
    decide

private theorem change_inv (x : PairState) (found : String)
    (shape : Shape x.s) (domain : Choices (.change found)) :
    Inv (advance x (.change found)) := by
  obtain ⟨gen, _, ports, phase⟩ := shape
  apply quiet
  · exact ⟨gen, domain, ports, phase⟩
  · left
    change (0 : Int) ≠ 200
    decide
  · change "inventory" ≠ "request"
    decide

private theorem probe_inv (x : PairState) (shape : Shape x.s) : Inv (advance x .probe) := by
  by_cases absent : x.s.record = 0
  · apply quiet
    · simpa [advance, action_probe, absent, Shape] using shape
    · simp [advance, action_probe, absent]
    · change "probe" ≠ "request"
      decide
  · by_cases live : x.s.phase = "published" ∧ x.s.record = x.s.generation
    · apply quiet
      · simpa only [advance, action_probe, if_neg absent, if_pos live] using shape
      · have reply : (200 : Int) ≠ 200 ∨ "health" ≠ "empty" := Or.inr (by decide)
        simpa only [advance, action_probe, if_neg absent, if_pos live] using reply
      · change "probe" ≠ "request"
        decide
    · apply quiet
      · simpa [advance, action_probe, absent, live, Shape] using shape
      · simp [advance, action_probe, absent, live]
      · change "probe" ≠ "request"
        decide

private theorem replace_inv (x : PairState) (shape : Shape x.s) (published : enabled x .replace) :
    Inv (advance x .replace) := by
  change x.s.phase = "published" at published
  obtain ⟨gen, inventory, ports, _⟩ := shape
  have live : LivePort x.s.port := by simpa [Ports, published] using ports
  apply quiet <;>
    simp [advance, action_replace, input_replace, successor, Shape, Ports, PhaseRecord, gen, inventory, live]

private theorem stop_inv (x : PairState) (shape : Shape x.s) (serving : enabled x .stop) :
    Inv (advance x .stop) := by
  change Serving x.s.phase at serving
  obtain ⟨gen, inventory, ports, record⟩ := shape
  have live : LivePort x.s.port := ports.2 (by rcases serving with h | h <;> simp [h])
  have clearsOrRetains : (if x.s.record = x.s.generation then 0 else x.s.record) = 0 ∨
      (if x.s.record = x.s.generation then 0 else x.s.record) = 99 := by
    rcases serving with published | replaced
    · have same : x.s.record = x.s.generation := by simpa [PhaseRecord, published] using record
      simp [same]
    · have replacement : x.s.record = 99 := by simpa [PhaseRecord, replaced] using record
      by_cases same : x.s.record = x.s.generation
      · simp [same]
      · rw [if_neg same, replacement]
        exact Or.inr rfl
  apply quiet
  · refine ⟨gen, inventory, ?_, Or.inr (Or.inr ⟨Or.inr (Or.inr rfl), clearsOrRetains⟩)⟩
    change Ports "stopping" x.s.port
    simpa [Ports] using live
  · left
    change (0 : Int) ≠ 200
    decide
  · change "stop" ≠ "request"
    decide

private theorem exit_inv (x : PairState) (shape : Shape x.s) (stopping : enabled x .exit_host) :
    Inv (advance x .exit_host) := by
  change x.s.phase = "stopping" at stopping
  obtain ⟨gen, inventory, _, record⟩ := shape
  have retained : x.s.record = 0 ∨ x.s.record = 99 := by
    simpa [PhaseRecord, stopping] using record
  have next : 0 < x.s.generation + 1 := by omega
  apply quiet <;>
    simp [advance, action_exit_host, input_exit_host, Shape, Ports, PhaseRecord, next, inventory, retained]

theorem preserve (x y : PairState) (h : Inv x) (e : Step x y) : Inv y := by
  obtain ⟨label, edge⟩ := e
  cases edge <;> rename_i domain guard updates <;> rw [updates]
  · exact bind_inv _ _ _ h.2 domain guard
  · exact publish_inv _ _ h.2 guard
  · exact send_inv _ _ _ _ _ _ h.2 domain
  · exact stream_inv _ _ _ h.2
  · exact send_root_inv _ _ _ _ _ _ _ h.2 domain
  · exact stream_root_inv _ _ h.2
  · exact expire_inv _ _ h.2
  · exact change_inv _ _ h.2 domain
  · exact probe_inv _ h.2
  · exact replace_inv _ h.2 guard
  · exact stop_inv _ h.2 guard
  · exact exit_inv _ h.2 guard

theorem reach_inv (x : PairState) (h : Reach x) : Inv x := by
  induction h with
  | init => exact initial_inv
  | next _ edge ih => exact preserve _ _ ih edge

theorem web_safe (x : PairState) (h : Reach x) : Safe x :=
  (reach_inv x h).1

-- Arbitrarily many successful cycles are actual Reach prefixes.
private theorem extend {x : PairState} (reach : Reach x) (label : Label)
    (domain : Choices label) (guard : enabled x label) : Reach (advance x label) :=
  Reach.next reach ⟨label, edge_of domain guard⟩

def up (x : PairState) : PairState := advance (advance x (.bind 0 true)) (.publish true)

def cycle (x : PairState) : PairState := advance (advance (up x) .stop) .exit_host

private theorem up_reachable {x : PairState} (reach : Reach x) (stopped : x.s.phase = "stopped") :
    Reach (up x) := by
  have bound := extend reach (.bind 0 true) ⟨Or.inl rfl, Or.inl rfl⟩ stopped
  exact extend bound (.publish true) (Or.inl rfl) rfl

private theorem cycle_reachable {x : PairState} (reach : Reach x) (stopped : x.s.phase = "stopped") :
    Reach (cycle x) := by
  have published := up_reachable reach stopped
  have stopping := extend published .stop trivial (Or.inl rfl)
  exact extend stopping .exit_host trivial rfl

theorem successful_cycles (n : Nat) :
    ∃ x, Reach x ∧ x.s.phase = "stopped" ∧ x.s.port = 0 ∧
      x.s.generation = 1 + (n : Int) ∧ x.s.record = 0 := by
  induction n with
  | zero => exact ⟨initial, .init, rfl, rfl, by decide, rfl⟩
  | succ n ih =>
    obtain ⟨x, reached, stopped, _, generation, _⟩ := ih
    refine ⟨cycle x, cycle_reachable reached stopped, rfl, rfl, ?_, ?_⟩
    · change x.s.generation + 1 = 1 + (↑(n + 1) : Int)
      omega
    · simp [cycle, up, advance, action_bind, action_publish, action_stop, action_exit_host]

def replacement (x : PairState) : PairState := advance (up x) .replace

private theorem replacement_reachable {x : PairState} (reach : Reach x) (stopped : x.s.phase = "stopped") :
    Reach (replacement x) :=
  extend (up_reachable reach stopped) .replace trivial rfl

theorem collision_99 :
    ∃ x, Reach x ∧ x.s.generation = 99 ∧ x.s.phase = "stopped" ∧
      let r := replacement x
      let p := advance r .probe
      let s := advance p .stop
      let e := advance s .exit_host
      Reach r ∧ Reach p ∧ Reach s ∧ Reach e ∧
      r.s.record = 99 ∧ p.s.status = 0 ∧ p.s.code = "refused" ∧
      s.s.record = 0 ∧ e.s.generation = 100 ∧ e.s.record = 0 := by
  obtain ⟨x, reached, stopped, _, gen, _⟩ := successful_cycles 98
  have g : x.s.generation = 99 := by omega
  have rr := replacement_reachable reached stopped
  have rp := extend rr .probe trivial trivial
  have rs := extend rp .stop trivial (Or.inr (by
    simp [advance, action_probe, replacement, action_replace, successor]))
  have re := extend rs .exit_host trivial rfl
  refine ⟨x, reached, g, stopped, rr, rp, rs, re, rfl, ?_⟩
  simp [replacement, up, advance, action_bind, action_publish, action_replace, action_probe,
    action_stop, action_exit_host, successor, g]

theorem survives_98_and_100 :
    ∃ x, Reach x ∧ x.s.generation = 98 ∧ x.s.phase = "stopped" ∧
      let r := replacement x
      let s := advance r .stop
      let e := advance s .exit_host
      let p := advance e .probe
      let n := advance (advance (advance (up p) .stop) .exit_host) .probe
      let t := advance (replacement n) .stop
      Reach r ∧ Reach s ∧ Reach e ∧ Reach p ∧ Reach n ∧ Reach (replacement n) ∧ Reach t ∧
      s.s.record = 99 ∧ e.s.generation = 99 ∧ e.s.record = e.s.generation ∧
      p.s.status = 0 ∧ p.s.code = "refused" ∧ n.s.generation = 100 ∧ t.s.record = 99 := by
  obtain ⟨x, reached, stopped, _, gen, _⟩ := successful_cycles 97
  have g : x.s.generation = 98 := by omega
  have rr := replacement_reachable reached stopped
  have rs := extend rr .stop trivial (Or.inr rfl)
  have re := extend rs .exit_host trivial rfl
  have rp := extend re .probe trivial trivial
  have stoppedProbe : (advance (advance (advance (replacement x) .stop) .exit_host) .probe).s.phase =
      "stopped" := by
    simp [replacement, up, advance, action_bind, action_publish, action_replace, action_stop,
      action_exit_host, action_probe, successor, g]
  have rn := extend (cycle_reachable rp stoppedProbe) .probe trivial trivial
  have stoppedNext : (advance (cycle (advance (advance (advance (replacement x) .stop) .exit_host) .probe)) .probe).s.phase =
      "stopped" := by
    simp [cycle, replacement, up, advance, action_bind, action_publish, action_replace, action_stop,
      action_exit_host, action_probe, successor, g]
  have rnext := replacement_reachable rn stoppedNext
  have rt := extend rnext .stop trivial (Or.inr rfl)
  refine ⟨x, reached, g, stopped, rr, rs, re, rp, rn, rnext, rt, ?_⟩
  simp [replacement, up, advance, action_bind, action_publish, action_replace, action_stop,
    action_exit_host, action_probe, successor, g]

theorem successorPreservation_witness :
    let r := replacement initial
    let p := advance (advance (advance r .stop) .exit_host) .probe
    Reach p ∧ p.s.record = successor := by
  have rr := replacement_reachable Reach.init rfl
  have rs := extend rr .stop trivial (Or.inr rfl)
  have re := extend rs .exit_host trivial rfl
  exact ⟨extend re .probe trivial trivial, by decide⟩

-- BEGIN finite row schema
def LifecycleGeneration (g : Int) : Prop := g = 1 ∨ g = 2 ∨ g = 3 ∨ g = 98 ∨ g = 99 ∨ g = 100

def OrdinaryGeneration (g : Int) : Prop := g = 1 ∨ g = 2 ∨ g = 3

def canonicalPair (phase : String) (g record : Int) (inventory : String) : PairState :=
  { s := { phase := phase, requested := 0, port := if phase = "stopped" then 0 else 4100,
            generation := g, record := record, inventory := inventory, profile := "default",
            status := 0, code := "" },
    inp := noInput }

def LifecycleBase (r : PairState) : Prop :=
  r = canonicalPair r.s.phase r.s.generation r.s.record "empty" ∧
    LifecycleGeneration r.s.generation ∧ PhaseRecord r.s.phase r.s.generation r.s.record

def FiniteRow (r : PairState) (label : Label) : Prop :=
  Choices label ∧ enabled r label ∧
    match label with
    | .send _ path _ _ _ =>
      r = canonicalPair "published" r.s.generation r.s.generation r.s.inventory ∧
        OrdinaryGeneration r.s.generation ∧
        (if path = "/overview" then Inventory r.s.inventory else r.s.inventory = "empty")
    | .send_root _ _ _ _ _ _ => r = canonicalPair "published" 1 1 "empty"
    | _ => LifecycleBase r
-- END finite row schema

def generationClass (g : Int) : Int :=
  if g = 1 then 1 else if g = 2 then 2 else if g ≤ 97 then 3
  else if g = 98 then 98 else if g = 99 then 99 else 100

def tokenClass (g : Int) : Int := if g = 1 then 1 else if g = 2 then 2 else 3

def representative (x : PairState) (label : Label) : PairState :=
  match label with
  | .send _ path _ _ _ =>
    canonicalPair "published" (tokenClass x.s.generation) (tokenClass x.s.generation)
      (if path = "/overview" then x.s.inventory else "empty")
  | .send_root _ _ _ _ _ _ => canonicalPair "published" 1 1 "empty"
  | _ =>
    let g := generationClass x.s.generation
    canonicalPair x.s.phase g (if x.s.phase = "published" then g else x.s.record) "empty"

private theorem classes (g : Int) (positive : 0 < g) :
    LifecycleGeneration (generationClass g) ∧ 0 < generationClass g ∧
    (generationClass g = 1 ↔ g = 1) ∧ (generationClass g = 2 ↔ g = 2) ∧
    (generationClass g = 99 ↔ g = 99) ∧
    (generationClass g + 1 = 99 ↔ g + 1 = 99) := by
  unfold generationClass LifecycleGeneration
  repeat' split <;> omega

private theorem token_classes (g : Int) :
    OrdinaryGeneration (tokenClass g) ∧ (tokenClass g = 1 ↔ g = 1) ∧ (tokenClass g = 2 ↔ g = 2) := by
  unfold tokenClass OrdinaryGeneration
  repeat' split <;> omega

private theorem lifecycle_record (s : State) (shape : Shape s) :
    let g := generationClass s.generation
    let record := if s.phase = "published" then g else s.record
    PhaseRecord s.phase g record ∧ (record = 0 ↔ s.record = 0) ∧
    (record = g ↔ s.record = s.generation) ∧
    (record = 99 ↔ s.record = 99) ∧ (record = g + 1 ↔ s.record = s.generation + 1) := by
  obtain ⟨_, positive, _, _, at99, next99⟩ := classes s.generation shape.1
  rcases shape.2.2.2 with ⟨published, own⟩ | ⟨replaced, successorRecord⟩ | ⟨phase, retained⟩
  · simp [PhaseRecord, published, own, at99]
    omega
  · simp [PhaseRecord, replaced, successorRecord, eq_comm, at99, next99] <;> omega
  · rcases phase with stopped | bound | stopping <;> rcases retained with zero | replacement <;>
      simp_all [PhaseRecord, eq_comm] <;> omega

private theorem representative_lifecycle (x : PairState) (shape : Shape x.s) :
    LifecycleBase (canonicalPair x.s.phase (generationClass x.s.generation)
      (if x.s.phase = "published" then generationClass x.s.generation else x.s.record) "empty") := by
  exact ⟨rfl, (classes x.s.generation shape.1).1, (lifecycle_record x.s shape).1⟩

theorem finite_row (x : PairState) (label : Label) (h : Inv x)
    (domain : Choices label) (guard : enabled x label) :
    FiniteRow (representative x label) label := by
  have base := representative_lifecycle x h.2
  have shape := h.2
  cases label with
  | send method path offset token announced =>
    refine ⟨domain, Or.inl rfl, ?_⟩
    refine ⟨rfl, (token_classes x.s.generation).1, ?_⟩
    change (if path = "/overview" then Inventory (if path = "/overview" then x.s.inventory else "empty")
      else (if path = "/overview" then x.s.inventory else "empty") = "empty")
    by_cases overview : path = "/overview" <;> simp [overview, shape.2.1]
  | send_root method path offset announced mounted navigation =>
    exact ⟨domain, Or.inl rfl, rfl⟩
  | bind wanted ok => exact ⟨domain, guard, base⟩
  | publish ok => exact ⟨domain, guard, base⟩
  | stream accumulated incoming => exact ⟨domain, guard, base⟩
  | stream_root incoming => exact ⟨domain, guard, base⟩
  | expire elapsed => exact ⟨domain, guard, base⟩
  | change found => exact ⟨domain, guard, base⟩
  | probe => exact ⟨domain, guard, base⟩
  | replace => exact ⟨domain, guard, base⟩
  | stop => exact ⟨domain, guard, base⟩
  | exit_host => exact ⟨domain, guard, base⟩

theorem row_initial : Inv initial := initial_inv

theorem row_guard (x : PairState) (label : Label) (guard : enabled x label) :
    enabled x label ↔ enabled (representative x label) label := by
  cases label <;> try rfl
  · exact ⟨fun _ => Or.inl rfl, fun _ => guard⟩
  · exact ⟨fun _ => Or.inl rfl, fun _ => guard⟩

theorem request_host_guard (port otherPort offset : Int) :
    (port + offset ≠ port ↔ otherPort + offset ≠ otherPort) ∧
    (port + offset = port ↔ offset = 0) := by
  constructor <;> omega

theorem ordinary_token_guard (g token : Int)
    (tokens : token = -1 ∨ token = 1 ∨ token = 2) :
    (0 ≤ token ∧ token ≠ tokenClass g) ↔ (0 ≤ token ∧ token ≠ g) := by
  obtain ⟨_, same1, same2⟩ := token_classes g
  rcases tokens with rfl | rfl | rfl <;> omega

theorem root_guard_tests (method : String) (announced : Int)
    (methods : method = "GET" ∨ method = "HEAD" ∨ method = "POST")
    (sizes : announced = 0 ∨ announced = 1) :
    (method ≠ "GET" ∧ method ≠ "HEAD" ↔ method = "POST") ∧
    (announced > 0 ↔ announced ≠ 0) := by
  constructor
  · rcases methods with rfl | rfl | rfl <;> simp
  · omega

private theorem ordinary_projects (x : PairState) (method path : String)
    (offset token announced : Int) (domain : Choices (.send method path offset token announced)) :
    let r := representative x (.send method path offset token announced)
    ordinaryReply x.s.generation x.s.inventory method path offset token announced =
      ordinaryReply r.s.generation r.s.inventory method path offset token announced := by
  obtain ⟨_, _, _, tokens, _⟩ := domain
  change ordinaryReply x.s.generation x.s.inventory method path offset token announced =
    ordinaryReply (tokenClass x.s.generation) (if path = "/overview" then x.s.inventory else "empty")
      method path offset token announced
  have csrf := ordinary_token_guard x.s.generation token tokens
  by_cases overview : path = "/overview" <;> simp [ordinaryReply, overview, csrf]

def replyOf (x : PairState) : Reply := ⟨x.s.status, x.s.code⟩

theorem row_reply (x : PairState) (label : Label) (shape : Shape x.s) (domain : Choices label) :
    replyOf (advance x label) = replyOf (advance (representative x label) label) := by
  cases label with
  | send method path offset token announced =>
    have lhs := ordinary_exact x method path offset token announced domain
    have rhs := ordinary_exact (representative x (.send method path offset token announced))
      method path offset token announced domain
    change Reply.mk (expected x.s (input_send x.s x.inp method path (x.s.port + offset) token announced)).status
      (expected x.s (input_send x.s x.inp method path (x.s.port + offset) token announced)).code =
      Reply.mk (expected _ _).status (expected _ _).code
    rw [lhs, rhs, ordinary_projects x method path offset token announced domain]
  | send_root method path offset announced mounted navigation =>
    have lhs := root_exact x method path offset announced mounted navigation domain
    have rhs := root_exact (representative x (.send_root method path offset announced mounted navigation))
      method path offset announced mounted navigation domain
    change Reply.mk (expected x.s (input_send_root x.s x.inp method path (x.s.port + offset)
        announced mounted navigation)).status
      (expected x.s (input_send_root x.s x.inp method path (x.s.port + offset)
        announced mounted navigation)).code = Reply.mk (expected _ _).status (expected _ _).code
    rw [lhs, rhs]
  | probe =>
    obtain ⟨_, absentEq, ownEq, _, _⟩ := lifecycle_record x.s shape
    change ((if x.s.phase = "published" then generationClass x.s.generation else x.s.record) = 0 ↔
      x.s.record = 0) at absentEq
    change ((if x.s.phase = "published" then generationClass x.s.generation else x.s.record) =
      generationClass x.s.generation ↔ x.s.record = x.s.generation) at ownEq
    by_cases absent : x.s.record = 0 <;>
      by_cases own : x.s.phase = "published" ∧ x.s.record = x.s.generation <;>
      simp [replyOf, advance, action_probe, representative, canonicalPair, absentEq, ownEq, absent, own]
  | bind wanted ok => rfl
  | publish ok => rfl
  | stream accumulated incoming => rfl
  | stream_root incoming => rfl
  | expire elapsed => rfl
  | change found => rfl
  | replace => rfl
  | stop => rfl
  | exit_host => rfl

-- The independently written field updates also cover frames and the complete
-- recorded input. In particular, request and stream labels do not collapse.
def frameState (s : State) (label : Label) (reply : Reply) : State :=
  let replied := { s with status := reply.status, code := reply.code }
  match label with
  | .bind wanted ok =>
    { replied with phase := if ok then "bound" else "stopped", requested := wanted,
      port := if ok then (if wanted = 0 then 4100 else wanted) else 0 }
  | .publish ok =>
    { replied with phase := if ok then "published" else "stopped",
      port := if ok then s.port else 0, record := if ok then s.generation else s.record }
  | .change found => { replied with inventory := found }
  | .replace => { replied with phase := "replaced", record := 99 }
  | .stop => { replied with phase := "stopping", record := if s.record = s.generation then 0 else s.record }
  | .exit_host => { replied with phase := "stopped", port := 0, generation := s.generation + 1 }
  | _ => replied

def recorded (port : Int) : Label → Input
  | .bind wanted ok => { noInput with op := "bind", requested := wanted, assigned := 4100, ok := ok }
  | .publish ok => { noInput with op := "publish", ok := ok }
  | .send method path offset token announced =>
    { noInput with op := "request", method := method, path := path, hostPort := port + offset,
      token := token, announced := announced }
  | .send_root method path offset announced mounted navigation =>
    { noInput with op := "request", method := method, path := path, hostPort := port + offset,
      announced := announced, mounted := mounted, navigation := navigation }
  | .stream accumulated incoming =>
    { noInput with op := "stream", path := "/api/v1/auth/status", accumulated := accumulated, announced := incoming }
  | .stream_root incoming =>
    { noInput with op := "stream", method := "GET", path := "/", hostPort := port, announced := incoming }
  | .expire elapsed => { noInput with op := "expire", elapsed := elapsed }
  | .change found => { noInput with op := "inventory", inventory := found }
  | .probe => { noInput with op := "probe" }
  | .replace => { noInput with op := "replace" }
  | .stop => { noInput with op := "stop" }
  | .exit_host => { noInput with op := "exit" }

def lifeReply (s : State) : Label → Reply
  | .bind _ ok => ⟨0, if ok then "" else "bind_failed"⟩
  | .publish ok => ⟨0, if ok then "" else "publish_failed"⟩
  | .stream accumulated incoming =>
    if accumulated + incoming ≤ 65536 then ⟨0, ""⟩ else ⟨413, "body_too_large"⟩
  | .stream_root incoming =>
    if incoming ≤ 0 then ⟨0, ""⟩ else ⟨413, "body_too_large"⟩
  | .expire elapsed =>
    if elapsed ≥ 15000 then ⟨408, "read_timeout"⟩ else ⟨0, ""⟩
  | .probe =>
    if s.record = 0 then ⟨0, "no_state"⟩
    else if s.phase = "published" ∧ s.record = s.generation then ⟨200, "health"⟩
    else ⟨0, "refused"⟩
  | _ => ⟨0, ""⟩

def decision (s : State) (label : Label) : Reply :=
  match label with
  | .send method path offset token announced =>
    ordinaryReply s.generation s.inventory method path offset token announced
  | .send_root method path offset announced mounted navigation =>
    rootReply method path offset announced mounted navigation
  | _ => lifeReply s label

theorem step_decision (x : PairState) (label : Label) (domain : Choices label) :
    replyOf (advance x label) = decision x.s label := by
  cases label with
  | send method path offset token announced =>
    have exactReply := ordinary_exact x method path offset token announced domain
    change Reply.mk
      (expected x.s (input_send x.s x.inp method path (x.s.port + offset) token announced)).status
      (expected x.s (input_send x.s x.inp method path (x.s.port + offset) token announced)).code = _
    rw [exactReply] <;> rfl
  | send_root method path offset announced mounted navigation =>
    have exactReply := root_exact x method path offset announced mounted navigation domain
    change Reply.mk
      (expected x.s (input_send_root x.s x.inp method path (x.s.port + offset) announced mounted navigation)).status
      (expected x.s (input_send_root x.s x.inp method path (x.s.port + offset) announced mounted navigation)).code = _
    rw [exactReply] <;> rfl
  | stream accumulated incoming =>
    by_cases fits : accumulated + incoming ≤ 65536 <;>
      simp [replyOf, decision, lifeReply, advance, action_stream, capOf, fits]
  | stream_root incoming =>
    by_cases fits : incoming ≤ 0 <;>
      simp [replyOf, decision, lifeReply, advance, action_stream_root, capOf, rootRequestPath, fits]
  | expire elapsed =>
    by_cases timeout : elapsed ≥ 15000 <;>
      simp [replyOf, decision, lifeReply, advance, action_expire, timeout]
  | probe =>
    by_cases absent : x.s.record = 0 <;> by_cases live : x.s.phase = "published" ∧ x.s.record = x.s.generation <;>
      simp [replyOf, decision, lifeReply, advance, action_probe, absent, live]
  | bind wanted ok => cases ok <;> rfl
  | publish ok => cases ok <;> rfl
  | change found => rfl
  | replace => rfl
  | stop => rfl
  | exit_host => rfl

theorem row_frame (x : PairState) (label : Label) :
    (advance x label).s = frameState x.s label (replyOf (advance x label)) ∧
    (advance x label).inp = recorded x.s.port label := by
  cases label with
  | bind wanted ok => cases ok <;> exact ⟨rfl, rfl⟩
  | publish ok => cases ok <;> exact ⟨rfl, rfl⟩
  | probe =>
    by_cases absent : x.s.record = 0 <;>
      by_cases live : x.s.phase = "published" ∧ x.s.record = x.s.generation <;>
      simp [advance, action_probe, input_probe, recorded, frameState, replyOf, absent, live]
  | _ => exact ⟨rfl, rfl⟩

theorem previous_reply_irrelevant (x : PairState) (label : Label) (oldInput : Input)
    (oldStatus : Int) (oldCode : String) (domain : Choices label) :
    advance { s := { x.s with status := oldStatus, code := oldCode }, inp := oldInput } label =
      advance x label := by
  let before : PairState := { s := { x.s with status := oldStatus, code := oldCode }, inp := oldInput }
  change advance before label = advance x label
  have old := row_frame before label
  have new := row_frame x label
  have equalReply : replyOf (advance before label) = replyOf (advance x label) := by
    rw [step_decision before label domain, step_decision x label domain]
    cases label <;> rfl
  have stateEq : (advance before label).s = (advance x label).s := by
    rw [old.1, new.1, equalReply]
    cases label <;> rfl
  have inputEq : (advance before label).inp = (advance x label).inp := old.2.trans new.2.symm
  generalize advance before label = left at stateEq inputEq ⊢
  generalize advance x label = right at stateEq inputEq ⊢
  cases left
  cases right
  cases stateEq
  cases inputEq
  rfl

theorem lifecycle_tests (x : PairState) (label : Label) (shape : Shape x.s)
    (ordinary : ∀ m p o t a, label ≠ .send m p o t a)
    (root : ∀ m p o a u n, label ≠ .send_root m p o a u n) :
    let r := representative x label
    (r.s.record = 0 ↔ x.s.record = 0) ∧
      (r.s.record = r.s.generation ↔ x.s.record = x.s.generation) ∧
      (r.s.record = 99 ↔ x.s.record = 99) ∧
      (r.s.record = r.s.generation + 1 ↔ x.s.record = x.s.generation + 1) := by
  have facts := (lifecycle_record x.s shape).2
  cases label with
  | send m p o t a => exact False.elim (ordinary m p o t a rfl)
  | send_root m p o a u n => exact False.elim (root m p o a u n rfl)
  | _ => exact facts

theorem exit_arithmetic (x : PairState) (positive : 0 < x.s.generation) :
    (advance x .exit_host).s.generation = x.s.generation + 1 ∧
    0 < (advance x .exit_host).s.generation := by
  exact ⟨rfl, by change 0 < x.s.generation + 1; omega⟩

private theorem empty_from_row (x : PairState) (label : Label) (domain : Choices label)
    (same : replyOf (advance x label) = replyOf (advance (representative x label) label))
    (rowEmpty : EmptyReply (advance (representative x label) label).s.status
      (advance (representative x label) label).s.code (advance (representative x label) label).s.inventory) :
    EmptyReply (advance x label).s.status (advance x label).s.code (advance x label).s.inventory := by
  have table := step_decision x label domain
  change EmptyReply (replyOf (advance x label)).status (replyOf (advance x label)).code (advance x label).s.inventory
  cases label with
  | send method path offset token announced =>
    by_cases overview : path = "/overview"
    · have inventory : (advance (representative x (.send method path offset token announced))
          (.send method path offset token announced)).s.inventory = x.s.inventory := by
        change (if path = "/overview" then x.s.inventory else "empty") = x.s.inventory
        simp [overview]
      have status := congrArg Reply.status same
      have code := congrArg Reply.code same
      change EmptyReply (replyOf (advance x (.send method path offset token announced))).status
        (replyOf (advance x (.send method path offset token announced))).code x.s.inventory
      rw [status, code]
      simpa only [inventory] using rowEmpty
    · have table := step_decision x (.send method path offset token announced) domain
      have nonempty := ordinary_empty x.s.generation "present" method path offset token announced
      have irrelevant : ordinaryReply x.s.generation x.s.inventory method path offset token announced =
          ordinaryReply x.s.generation "present" method path offset token announced := by
        simp [ordinaryReply, overview]
      change EmptyReply (replyOf (advance x (.send method path offset token announced))).status
        (replyOf (advance x (.send method path offset token announced))).code x.s.inventory
      rw [table]
      change EmptyReply (ordinaryReply x.s.generation x.s.inventory method path offset token announced).status
        (ordinaryReply x.s.generation x.s.inventory method path offset token announced).code x.s.inventory
      rw [irrelevant]
      exact Or.inl (by simpa [EmptyReply] using nonempty)
  | send_root method path offset announced mounted navigation =>
    change EmptyReply (replyOf (advance x (.send_root method path offset announced mounted navigation))).status
      (replyOf (advance x (.send_root method path offset announced mounted navigation))).code x.s.inventory
    rw [table]
    exact root_never_empty _ _ _ _ _ _ _
  | change found =>
    have status := congrArg Reply.status same
    have code := congrArg Reply.code same
    change EmptyReply (replyOf (advance x (.change found))).status
      (replyOf (advance x (.change found))).code found
    rw [status, code]
    exact rowEmpty
  | _ =>
    rw [table]
    simp [decision, lifeReply, EmptyReply] <;> repeat' split <;> simp_all

private theorem original_shape (x : PairState) (label : Label) (shape : Shape x.s)
    (domain : Choices label) (guard : enabled x label) : Shape (advance x label).s := by
  cases label with
  | bind wanted ok => exact (bind_inv x wanted ok shape domain guard).2
  | publish ok => exact (publish_inv x ok shape guard).2
  | send m p o t a => exact shape
  | stream a i => exact shape
  | send_root m p o a u n => exact shape
  | stream_root i => exact shape
  | expire t => exact shape
  | change found =>
    obtain ⟨gen, _, ports, record⟩ := shape
    exact ⟨gen, domain, ports, record⟩
  | probe => exact (probe_inv x shape).2
  | replace => exact (replace_inv x shape guard).2
  | stop => exact (stop_inv x shape guard).2
  | exit_host => exact (exit_inv x shape guard).2

theorem row_lifting (x : PairState) (label : Label) (h : Inv x)
    (domain : Choices label) (guard : enabled x label)
    (rowPreserved : Inv (advance (representative x label) label)) : Inv (advance x label) := by
  have frame := (row_frame x label).2
  have same := row_reply x label h.2 domain
  have rowEmpty := rowPreserved.1.2.1
  have originalShape := original_shape x label h.2 domain guard
  apply assemble _ originalShape (empty_from_row x label domain same rowEmpty)
  intro rootGuard
  cases label with
  | send method path offset token announced =>
    obtain ⟨_, paths, _, _, _⟩ := domain
    have root : rootRequestPath path := rootGuard.2
    rcases paths with rfl | rfl | rfl | rfl | rfl <;> simp [rootRequestPath] at root
  | send_root method path offset announced mounted navigation =>
    let r := representative x (.send_root method path offset announced mounted navigation)
    let post := advance r (.send_root method path offset announced mounted navigation)
    have rowGuard : (Serving post.s.phase ∧ post.inp.op = "request") ∧ rootRequestPath post.inp.path :=
      ⟨⟨Or.inl rfl, rfl⟩, rootGuard.2⟩
    have selects := rowPreserved.1.2.2.2 rowGuard
    have host (port : Int) : port + offset = port ↔ offset = 0 := by omega
    have congruent :
        ConsoleInput post.inp post.s.port ↔
        ConsoleInput (advance x (.send_root method path offset announced mounted navigation)).inp
          (advance x (.send_root method path offset announced mounted navigation)).s.port := by
      change ConsoleInput (recorded r.s.port (.send_root method path offset announced mounted navigation)) r.s.port ↔
        ConsoleInput (recorded x.s.port (.send_root method path offset announced mounted navigation)) x.s.port
      simp [ConsoleInput, recorded, host]
    have status := congrArg Reply.status same
    have code := congrArg Reply.code same
    change ConsoleReply
      (replyOf (advance x (.send_root method path offset announced mounted navigation))).status
      (replyOf (advance x (.send_root method path offset announced mounted navigation))).code ↔ _
    rw [status, code]
    exact selects.trans congruent
  | _ =>
    have op := congrArg Input.op frame
    have request := rootGuard.1.2
    rw [request] at op
    simp [recorded] at op

theorem coverage (x y : PairState) (label : Label) (h : Inv x) (edge : Edge x label y) :
    ∃ row, FiniteRow row label ∧
      (enabled x label ↔ enabled row label) ∧ replyOf y = replyOf (advance row label) ∧
      y.s = frameState x.s label (replyOf (advance row label)) ∧
      y.inp = recorded x.s.port label ∧
      (Inv (advance row label) → Inv y) := by
  obtain ⟨domain, guard, _, _⟩ := edge_equations edge
  have successorEq : y = advance x label := by
    cases edge <;> rename_i updates <;> exact updates
  subst y
  have same := row_reply x label h.2 domain
  have frame := row_frame x label
  exact ⟨representative x label, finite_row x label h domain guard, row_guard x label guard,
    same, frame.1.trans (congrArg (frameState x.s label) same), frame.2,
    row_lifting x label h domain guard⟩

#print axioms initial_inv
#print axioms ordinary_exact
#print axioms root_exact
#print axioms root_necessity
#print axioms root_sufficiency
#print axioms edge_equations
#print axioms preserve
#print axioms web_safe
#print axioms successful_cycles
#print axioms collision_99
#print axioms survives_98_and_100
#print axioms successorPreservation_witness
#print axioms finite_row
#print axioms row_initial
#print axioms row_guard
#print axioms request_host_guard
#print axioms ordinary_token_guard
#print axioms root_guard_tests
#print axioms row_reply
#print axioms step_decision
#print axioms previous_reply_irrelevant
#print axioms lifecycle_tests
#print axioms exit_arithmetic
#print axioms row_frame
#print axioms row_lifting
#print axioms coverage

end WebInduction
