-- Formal contract for the pure decisions of `odin/configtoml`, ported from
-- `a5e62e1a:formal/NokoSpec/Foundation/ConfigPaths.lean` over `List Char`.
-- Core Lean only, no axioms. No-follow opens, atomic rename and fsync are OS
-- assumptions covered by the native Darwin tests.

namespace Configtoml

def splitChar (sep : Char) : List Char → List (List Char)
  | [] => [[]]
  | x :: xs =>
    let r := splitChar sep xs
    if x = sep then [] :: r
    else match r with
      | h :: t => (x :: h) :: t
      | [] => [[x]]

/-- Absolute, with no NUL, backslash or parent component. -/
def isValidAbsPath (p : List Char) : Bool :=
  match p with
  | '/' :: _ => !p.contains '\x00' && !p.contains '\\' && !(splitChar '/' p).contains ['.', '.']
  | _ => false

inductive LocateError where
  | invalidXdg | missingHome | invalidPath
  deriving DecidableEq, Repr

inductive Source where
  | xdg | home
  deriving DecidableEq, Repr

structure Location where
  path : List Char
  source : Source
  deriving DecidableEq, Repr

def joinPath (base suffix : List Char) : List Char :=
  if base.getLast? = some '/' then base ++ suffix else base ++ '/' :: suffix

def homeLocation (home : Option (List Char)) : Except LocateError Location :=
  match home with
  | none => .error .missingHome
  | some h =>
    if isValidAbsPath h then .ok ⟨joinPath h ".config/noko/config.toml".toList, .home⟩
    else .error .missingHome

def resolveConfigPath (xdg home : Option (List Char)) : Except LocateError Location :=
  match xdg with
  | none => homeLocation home
  | some x =>
    if x.isEmpty then homeLocation home
    else if isValidAbsPath x then .ok ⟨joinPath x "noko/config.toml".toList, .xdg⟩
    else .error .invalidXdg

theorem xdg_takes_precedence_over_home (xdg : List Char) (home : Option (List Char))
    (hne : xdg.isEmpty = false) (valid : isValidAbsPath xdg = true) :
    resolveConfigPath (some xdg) home = .ok ⟨joinPath xdg "noko/config.toml".toList, .xdg⟩ := by
  simp [resolveConfigPath, hne, valid]

theorem empty_or_none_xdg_uses_home (home : Option (List Char)) :
    resolveConfigPath none home = resolveConfigPath (some []) home := by
  rfl

theorem relative_xdg_fails_closed (xdg : List Char) (home : Option (List Char))
    (hne : xdg.isEmpty = false) (invalid : isValidAbsPath xdg = false) :
    resolveConfigPath (some xdg) home = .error .invalidXdg := by
  simp [resolveConfigPath, hne, invalid]

theorem missing_home_fails_closed :
    resolveConfigPath none none = .error .missingHome ∧
      resolveConfigPath (some []) none = .error .missingHome := by
  constructor <;> rfl

theorem invalid_home_fails_closed (home : List Char) (invalid : isValidAbsPath home = false) :
    resolveConfigPath none (some home) = .error .missingHome ∧
      resolveConfigPath (some []) (some home) = .error .missingHome := by
  simp [resolveConfigPath, homeLocation, invalid]

/- Catalog URL policy. -/

def forbiddenUrlChar (c : Char) : Bool :=
  let n := c.toNat
  c == '\\' || n ≤ 32 || (127 ≤ n && n ≤ 160) || n == 0x1680 ||
    (0x2000 ≤ n && n ≤ 0x200A) || n == 0x2028 || n == 0x2029 ||
    n == 0x202F || n == 0x205F || n == 0x3000

def digitsValue (p : List Char) : Nat :=
  p.foldl (fun a c => a * 10 + (c.toNat - '0'.toNat)) 0

def validIpv4 (s : List Char) : Bool :=
  let parts := splitChar '.' s
  parts.length == 4 && parts.all (fun p =>
    !p.isEmpty && p.length ≤ 3 && !(p.length > 1 && p.head? == some '0') &&
      p.all Char.isDigit && digitsValue p ≤ 255)

def validDnsHost (host : List Char) : Bool :=
  let trimmed := (host.reverse.dropWhile (· == '.')).reverse
  !host.isEmpty && host.length ≤ 253 && (splitChar '.' trimmed).all (fun label =>
    !label.isEmpty && label.length ≤ 63 && label.head? != some '-' &&
      label.getLast? != some '-' && label.all (fun c => c.isAlphanum || c == '-')) &&
    (!(host.all (fun c => c.isDigit || c == '.')) || validIpv4 host)

def validPort (p : List Char) : Bool :=
  !p.isEmpty && p.all Char.isDigit && digitsValue p ≤ 65535

def isHexChar (c : Char) : Bool :=
  c.isDigit || ('a' ≤ c && c ≤ 'f') || ('A' ≤ c && c ≤ 'F')

def hexValue (p : List Char) : Nat :=
  p.foldl (fun a c =>
    a * 16 + (if c.isDigit then c.toNat - '0'.toNat else c.toLower.toNat - 'a'.toNat + 10)) 0

def validGroup (s : List Char) : Bool :=
  !s.isEmpty && s.length ≤ 4 && s.all isHexChar

def ipv4Groups (s : List Char) : List Nat :=
  match (splitChar '.' s).map digitsValue with
  | [a, b, c, d] => [a * 256 + b, c * 256 + d]
  | _ => []

/-- One side of an IPv6 address. An IPv4 tail needs `tail`. -/
def ipv6Side (tail : Bool) (s : List Char) : Option (List Nat) :=
  if s.isEmpty then some [] else
    match (splitChar ':' s).reverse with
    | [] => some []
    | last :: rest =>
      if !rest.all validGroup then none
      else if last.contains '.' then
        if tail && validIpv4 last then some (rest.reverse.map hexValue ++ ipv4Groups last) else none
      else if validGroup last then some (rest.reverse.map hexValue ++ [hexValue last])
      else none

def findGap : List Char → Option (List Char × List Char)
  | ':' :: ':' :: rest => some ([], rest)
  | x :: xs => (findGap xs).map (fun p => (x :: p.1, p.2))
  | [] => none

def parseIpv6 (address : List Char) : Option (List Nat) :=
  match findGap address with
  | none =>
    match ipv6Side true address with
    | some parts => if parts.length == 8 then some parts else none
    | none => none
  | some (left, right) =>
    if (findGap right).isSome then none else
      match ipv6Side false left, ipv6Side true right with
      | some l, some r =>
        if l.length + r.length < 8 then some (l ++ List.replicate (8 - l.length - r.length) 0 ++ r)
        else none
      | _, _ => none

def loopbackHost (host : List Char) : Bool :=
  host == "127.0.0.1".toList || host.map Char.toLower == "localhost".toList

def validAuthority (secure : Bool) (authority : List Char) : Bool :=
  match authority with
  | '[' :: after =>
    match after.dropWhile (· != ']') with
    | ']' :: suffix =>
      let portOk := match suffix with
        | [] => true
        | ':' :: port => validPort port
        | _ => false
      match parseIpv6 (after.takeWhile (· != ']')) with
      | some parts => portOk && (secure || parts == [0, 0, 0, 0, 0, 0, 0, 1])
      | none => false
    | _ => false
  | _ =>
    let host := authority.takeWhile (· != ':')
    let portOk := match authority.dropWhile (· != ':') with
      | [] => true
      | _ :: port => validPort port
    validDnsHost host && portOk && (secure || loopbackHost host)

def validCatalogUrl (value : List Char) : Bool :=
  let secure := "https://".toList.isPrefixOf value
  let insecure := "http://".toList.isPrefixOf value
  let rest := value.drop (if secure then 8 else 7)
  let authority := rest.takeWhile (fun c => c != '/' && c != '?' && c != '#')
  !value.any forbiddenUrlChar && (secure || insecure) && !authority.isEmpty &&
    !authority.contains '@' && validAuthority secure authority

#guard validCatalogUrl "https://example.com/catalog".toList
#guard validCatalogUrl "https://[2001:db8::1]/".toList
#guard validCatalogUrl "https://[::ffff:192.0.2.1]/".toList
#guard validCatalogUrl "https://[1:2:3:4:5:6:192.0.2.1]/".toList
#guard validCatalogUrl "http://[::0.0.0.1]/".toList
#guard !validCatalogUrl "http://[::ffff:127.0.0.1]/".toList
#guard !validCatalogUrl "https://[192.0.2.1::]/".toList
#guard !validCatalogUrl "https://[::ffff:192.168.001.1]/".toList
#guard !validCatalogUrl "https://[::ffff:256.1.1.1]/".toList
#guard validCatalogUrl "http://localhost:8080/catalog".toList
#guard validCatalogUrl "http://127.0.0.1/catalog".toList
#guard validCatalogUrl "http://[::1]:8080/".toList
#guard !validCatalogUrl "http://example.com".toList
#guard !validCatalogUrl "http://localhost.evil".toList
#guard !validCatalogUrl "http://localhost@evil".toList
#guard !validCatalogUrl "https://".toList
#guard !validCatalogUrl "https://bad host".toList
#guard !validCatalogUrl "https://%".toList
#guard !validCatalogUrl "https://[::1".toList
#guard !validCatalogUrl "https://example.com:65536".toList
#guard !validCatalogUrl "https://999.0.0.1".toList
#guard !validCatalogUrl "https://example..com".toList

/- Runtime path validation. -/

structure ConfigFile where
  database : Option (List Char) := none
  artifactRoot : Option (List Char) := none
  eventRoot : Option (List Char) := none
  webAuthRoot : Option (List Char) := none
  gitExecutable : Option (List Char) := none
  voiceHelperPath : Option (List Char) := none
  deriving DecidableEq, Repr, Inhabited

def validOptionalPath (path : Option (List Char)) : Bool :=
  path.all isValidAbsPath

def resolveDatabase (home : List Char) (c : ConfigFile) : Except LocateError (List Char) :=
  if !isValidAbsPath home then .error .missingHome
  else if !(validOptionalPath c.database && validOptionalPath c.artifactRoot &&
      validOptionalPath c.eventRoot && validOptionalPath c.webAuthRoot &&
      validOptionalPath c.gitExecutable && validOptionalPath c.voiceHelperPath) then
    .error .invalidPath
  else .ok (c.database.getD (joinPath home ".noko/nokoapp/sessions/runtime-message-log.sqlite".toList))

/-- The resolver takes no environment, so ad hoc variables cannot change it. -/
theorem adhoc_env_noninterference (home : List Char) (cfg : ConfigFile)
    (_envA _envB : List (String × String)) :
    resolveDatabase home cfg = resolveDatabase home cfg := rfl

theorem relative_config_path_rejected (home : List Char) (cfg : ConfigFile)
    (validHome : isValidAbsPath home = true)
    (invalid : validOptionalPath cfg.database = false ∨
      validOptionalPath cfg.artifactRoot = false ∨ validOptionalPath cfg.eventRoot = false ∨
      validOptionalPath cfg.webAuthRoot = false ∨ validOptionalPath cfg.gitExecutable = false ∨
      validOptionalPath cfg.voiceHelperPath = false) :
    resolveDatabase home cfg = .error .invalidPath := by
  rcases invalid with h | h | h | h | h | h <;> simp [resolveDatabase, validHome, h]

/- Allowlist and clearing. -/

inductive Key where
  | database | artifactRoot | eventRoot | webAuthRoot | catalogUrl
  | gitExecutable | voiceHelperPath | containerProfile | containerRuntime | containerImage
  deriving DecidableEq, Repr

def Key.name : Key → String
  | .database => "paths.database"
  | .artifactRoot => "paths.artifact_root"
  | .eventRoot => "paths.event_root"
  | .webAuthRoot => "paths.web_auth_root"
  | .catalogUrl => "plugin.catalog.url"
  | .gitExecutable => "tools.git_executable"
  | .voiceHelperPath => "tools.voice_helper_path"
  | .containerProfile => "sandbox.default_container.profile"
  | .containerRuntime => "sandbox.default_container.runtime"
  | .containerImage => "sandbox.default_container.image"

def allKeys : List Key :=
  [.database, .artifactRoot, .eventRoot, .webAuthRoot, .catalogUrl,
    .gitExecutable, .voiceHelperPath, .containerProfile, .containerRuntime, .containerImage]

def parseKey (s : String) : Option Key :=
  allKeys.find? (fun k => k.name == s)

def Key.isRequiredPath : Key → Bool
  | .database | .artifactRoot | .eventRoot | .webAuthRoot => true
  | _ => false

def Key.clearable (k : Key) : Bool := !k.isRequiredPath

theorem ten_allowlisted_keys : allKeys.length = 10 := rfl

theorem only_allowlisted_keys_accepted (s : String) (k : Key) (h : parseKey s = some k) :
    s ∈ allKeys.map Key.name := by
  have member : k ∈ allKeys := List.mem_of_find?_eq_some h
  have found : allKeys.find? (fun k => k.name == s) = some k := h
  have same : k.name = s := by simpa using List.find?_some found
  exact List.mem_map.mpr ⟨k, member, same⟩

theorem required_paths_never_clear (k : Key) (h : k.isRequiredPath = true) :
    k.clearable = false := by
  simp [Key.clearable, h]

theorem four_required_paths : (allKeys.filter Key.isRequiredPath).length = 4 := rfl

/- Admission and overwrite safety. -/

structure FileFacts where
  regular : Bool
  links : Nat
  owned : Bool
  mode : Nat
  utf8 : Bool
  parses : Bool
  known : Bool
  values : Bool

inductive Refusal where
  | link | permissions | encoding | parse | unknownField | value
  deriving DecidableEq, Repr

inductive Verdict where
  | valid
  | invalid (why : Refusal)
  deriving DecidableEq, Repr

def judgeFile (f : FileFacts) : Verdict :=
  if f.regular = false ∨ f.links ≠ 1 then .invalid .link
  else if f.owned = false ∨ f.mode ≠ 0o600 then .invalid .permissions
  else if f.utf8 = false then .invalid .encoding
  else if f.parses = false then .invalid .parse
  else if f.known = false then .invalid .unknownField
  else if f.values = false then .invalid .value
  else .valid

theorem valid_admission_is_private_and_strict (f : FileFacts) (h : judgeFile f = .valid) :
    f.regular = true ∧ f.links = 1 ∧ f.owned = true ∧ f.mode = 0o600 ∧
      f.utf8 = true ∧ f.parses = true ∧ f.known = true ∧ f.values = true := by
  obtain ⟨regular, links, owned, mode, utf8, parses, known, values⟩ := f
  by_cases hl : links = 1 <;> by_cases hm : mode = 0o600 <;>
    cases regular <;> cases owned <;> cases utf8 <;> cases parses <;> cases known <;>
    cases values <;> simp_all [judgeFile]

structure Target where
  regular : Bool
  links : Nat
  owned : Bool

def admissible (t : Target) : Bool :=
  t.regular && t.links == 1 && t.owned

inductive WriteDecision where
  | write | alreadyExists | inadmissible
  deriving DecidableEq, Repr

def initDecision (existing : Option Target) (force : Bool) : WriteDecision :=
  match existing with
  | none => .write
  | some t =>
    if admissible t = false then .inadmissible
    else if force = false then .alreadyExists
    else .write

theorem force_never_overwrites_inadmissible (t : Target) (force : Bool)
    (h : admissible t = false) : initDecision (some t) force = .inadmissible := by
  simp [initDecision, h]

theorem existing_file_needs_force (t : Target) : initDecision (some t) false ≠ .write := by
  cases h : admissible t <;> simp [initDecision, h]

end Configtoml
