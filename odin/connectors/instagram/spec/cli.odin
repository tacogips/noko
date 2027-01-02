package instagram_spec

import "core:strings"

Mode :: enum u8 {Invalid, Read, Preview, Apply, Status, Snapshot, Verify, Config, Doctor}
Command :: struct {
 mode: Mode,
 operation: ID,
 account: string,
 login: Login,
 operands: Operands,
 read_grant, body_grant, related_account, reader_account, reader_grant: string,
 intent, confirm, snapshot, step: string,
 issued, expires: i64,
 yes: bool,
 challenge_mode: string,
}

login_mode :: proc "contextless" (value: string) -> Login {
 if value == "facebook" {return .Facebook}
 if value == "instagram" {return .Instagram}
 return .Invalid
}

key_of :: proc(name: string) -> (Key, bool) {
 for key in Key {if KEY_NAMES[key] == name {return key, true}}
 return {}, false
}

selector :: proc(args: []string) -> (ID, int) {
 if len(args) == 0 {return .Invalid, 0}
 id := resolve(args[0])
 if id != .Invalid {return id, 1}
 matched, length := ID.Invalid, 0
 for alias in ALIASES {
  if len(alias.words) > len(args) || len(alias.words) <= length {continue}
  equal := true
  for word, i in alias.words {if word != args[i] {equal = false; break}}
  if equal {matched, length = alias.id, len(alias.words)}
 }
 return matched, length
}

parse :: proc(args: []string) -> (Command, bool) {
 if len(args) == 0 {return {}, false}
 if len(args) == 2 && args[0] == "config" && args[1] == "validate" {return {mode = .Config}, true}
 if len(args) == 2 && args[0] == "doctor" && args[1] == "--offline" {return {mode = .Doctor}, true}
 id, consumed := selector(args)
 if id == .Invalid {return {}, false}
 row := get(id)
 command := Command{operation = id}
 s: Selection
 grant, related_right: string
 planned, has_version, has_reader_grant: bool
 for i := consumed; i < len(args); i += 1 {
  flag := args[i]
  if flag == "--plan" {
   if planned {return {}, false}
   planned = true
   continue
  }
  if flag == "--yes" {
   if command.yes {return {}, false}
   command.yes = true
   continue
  }
  if !strings.has_prefix(flag, "--") || i+1 >= len(args) {return {}, false}
  i += 1
  value := args[i]
  if value == "" || strings.has_prefix(value, "--") {return {}, false}
  slot: ^string
  switch flag {
  case "--account": slot = &command.account
  case "--grant": slot = &grant
  case "--read-grant": slot = &command.read_grant
  case "--body-grant": slot = &command.body_grant
  case "--reader-account": slot = &command.reader_account
  case "--reader-grant":
   if has_reader_grant {return {}, false}
   has_reader_grant = true
   slot = &command.reader_grant
  case "--confirm": slot = &command.confirm
  case "--issued", "--expires":
   n, ok := decimal(value)
   if !ok || n == 0 || n > u64(max(i64)) {return {}, false}
   if flag == "--issued" {
    if command.issued != 0 {return {}, false}
    command.issued = i64(n)
   } else {
    if command.expires != 0 {return {}, false}
    command.expires = i64(n)
   }
   continue
  case "--apply", "--status":
   if command.mode != .Invalid {return {}, false}
   command.mode = .Apply if flag == "--apply" else .Status
   slot = &command.intent
  case "--snapshot": slot = &command.snapshot
  case "--step": slot = &command.step
  case "--mode": slot = &command.challenge_mode
  case "--api-version":
   if has_version || (value != API_VERSION && value != "v26.0") {return {}, false}
   has_version = true
   continue
  case "--login":
   if command.login != .Invalid {return {}, false}
   command.login = login_mode(value)
   if command.login == .Invalid {return {}, false}
   continue
  case "--related-grant":
   if command.related_account != "" {return {}, false}
   right, at, account := strings.partition(value, "@")
   if at == "" || !account_alias(account) {return {}, false}
   related_right, command.related_account = right, account
   continue
  case "--field":
   if int(s.field_count) == len(s.fields) {return {}, false}
   s.present += {.Fields}
   s.fields[s.field_count] = value
   s.field_count += 1
   continue
  case:
   name := flag[2:]
   if name == "cursor" {name = "after"}
   if name == "account-id" {name = "target-account"}
   key, ok := key_of(name)
   if !ok || key == .Fields || key in s.present {return {}, false}
   s.present += Keys{key}
   s.values[key] = value
   continue
  }
  if slot^ != "" {return {}, false}
  slot^ = value
 }
 if grant != row.name || !account_alias(command.account) {return {}, false}
 if command.related_account != "" {
  if id != .OEmbed || related_right != row.name || command.related_account == command.account {return {}, false}
 } else if id == .OEmbed {return {}, false}
 if command.snapshot != "" || command.step != "" {
  if !planned || command.snapshot == "" || command.step == "" || !saved(id) ||
     command.mode != .Invalid || command.login != .Invalid || command.yes || command.confirm != "" ||
     command.issued != 0 || command.expires != 0 || has_version || s.present != {} ||
     command.challenge_mode != "" {return {}, false}
  command.mode = .Snapshot
  return command, true
 }
 if command.login == .Invalid {return {}, false}
 if command.mode == .Status {
  if row.effect != .Mutation || planned || has_version || !hex_text(command.intent, 32) ||
     s.present != {.Target_Account} || !identifier(s.values[.Target_Account]) ||
     command.read_grant != "" || command.body_grant != "" || command.yes ||
     command.confirm != "" || command.issued != 0 || command.expires != 0 ||
     command.reader_account != "" || command.reader_grant != "" || command.challenge_mode != "" {return {}, false}
  command.operands = operands_for(id, command.login, s)
  return command, true
 }
 if row.effect == .Mutation {
  if planned && command.mode == .Invalid && !command.yes && command.confirm == "" &&
     command.issued == 0 && command.expires == 0 {command.mode = .Preview}
  else if planned || command.mode != .Apply || !command.yes ||
          !hex_text(command.intent, 32) || !hex_text(command.confirm, 64) ||
          ((command.issued != 0 || command.expires != 0) &&
           (command.issued <= 0 || command.expires <= command.issued || command.expires-command.issued != 300)) {
   return {}, false
  }
 } else {
  if planned || command.mode != .Invalid || command.yes || command.confirm != "" ||
     command.issued != 0 || command.expires != 0 {return {}, false}
  command.mode = .Read if row.effect == .Read else .Verify
 }
 if id == .Challenge {
  if command.challenge_mode != "subscribe" {return {}, false}
 } else if command.challenge_mode != "" {return {}, false}
 input := s.values[.Input]
 if id == .Decode {
  if command.body_grant != input || command.read_grant != "" {return {}, false}
 } else if command.read_grant != input || command.body_grant != "" {return {}, false}
 if id == .Upload || id == .Publish {
  if !account_alias(command.reader_account) || !predecessor_grant(id, command.reader_grant) {return {}, false}
  if id == .Upload && command.account == s.values[.Upload_Account] {return {}, false}
 } else if command.reader_account != "" || command.reader_grant != "" {return {}, false}
 command.operands = operands_for(id, command.login, s)
 if validate(id, command.operands) != .Ok {return {}, false}
 return command, true
}

predecessor_grant :: proc "contextless" (id: ID, right: string) -> bool {
 return (id == .Upload || id == .Publish) && (right == "publish.create" || right == "upload")
}
