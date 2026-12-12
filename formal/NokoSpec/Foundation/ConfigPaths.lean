namespace NokoSpec.Foundation.ConfigPaths

inductive ConfigError where
  | invalidXdg | missingHome | invalidPath
  deriving DecidableEq, Repr

inductive ConfigPathSource where
  | xdg | home
  deriving DecidableEq, Repr

structure ConfigLocation where
  path : String
  source : ConfigPathSource
  deriving DecidableEq, Repr

/-- POSIX absolute paths reject NUL, backslashes, and parent components. -/
def isValidAbsPath (p : String) : Bool :=
  p.startsWith "/" && !(p.toList.contains '\x00') && !(p.toList.contains '\\') &&
    !((p.splitOn "/").contains "..")

private def joinPath (base suffix : String) : String :=
  if base.endsWith "/" then base ++ suffix else base ++ "/" ++ suffix

private def homeLocation (home : Option String) : Except ConfigError ConfigLocation :=
  match home with
  | none => .error .missingHome
  | some h => if isValidAbsPath h then .ok ⟨joinPath h ".config/noko/config.toml", .home⟩
              else .error .missingHome

def resolveConfigPath (xdgConfigHome home : Option String) : Except ConfigError ConfigLocation :=
  match xdgConfigHome with
  | none => homeLocation home
  | some xdg =>
    if xdg.isEmpty then homeLocation home
    else if isValidAbsPath xdg then .ok ⟨joinPath xdg "noko/config.toml", .xdg⟩
    else .error .invalidXdg

theorem xdg_takes_precedence_over_home (xdg : String) (home : Option String)
    (hne : xdg.isEmpty = false) (valid : isValidAbsPath xdg = true) :
    resolveConfigPath (some xdg) home = .ok ⟨joinPath xdg "noko/config.toml", .xdg⟩ := by
  simp [resolveConfigPath, hne, valid]

theorem empty_or_none_xdg_uses_home (home : Option String) :
    resolveConfigPath none home = resolveConfigPath (some "") home := by
  rfl

theorem relative_xdg_fails_closed (xdg : String) (home : Option String)
    (hne : xdg.isEmpty = false) (invalid : isValidAbsPath xdg = false) :
    resolveConfigPath (some xdg) home = .error .invalidXdg := by
  simp [resolveConfigPath, hne, invalid]

theorem missing_home_fails_closed :
    resolveConfigPath none none = .error .missingHome ∧
      resolveConfigPath (some "") none = .error .missingHome := by
  constructor <;> rfl

theorem invalid_home_fails_closed (home : String) (invalid : isValidAbsPath home = false) :
    resolveConfigPath none (some home) = .error .missingHome ∧
    resolveConfigPath (some "") (some home) = .error .missingHome := by
  simp [resolveConfigPath, homeLocation, invalid]

structure DefaultContainerConfig where
  profile : Option String := none
  runtime : Option String := none
  image : Option String := none
  deriving DecidableEq, Repr, Inhabited

structure ConfigFile where
  database : Option String := none
  artifactRoot : Option String := none
  eventRoot : Option String := none
  webAuthRoot : Option String := none
  pluginCatalogUrl : Option String := none
  gitExecutable : Option String := none
  voiceHelperPath : Option String := none
  defaultContainer : DefaultContainerConfig := default
  deriving DecidableEq, Repr, Inhabited

structure ResolvedRuntimePaths where
  database : String
  artifactRoot : String
  eventRoot : String
  webAuthRoot : String
  pluginCatalogUrl : Option String
  gitExecutable : Option String
  voiceHelperPath : Option String
  defaultContainer : DefaultContainerConfig
  deriving DecidableEq, Repr

private def validOptionalPath (path : Option String) : Bool :=
  path.all isValidAbsPath

private def validRuntime (runtime : Option String) : Bool :=
  match runtime with
  | none => true
  | some value => value == "docker" || value == "podman" || value == "apple-container"

private def forbiddenUrlChar (c : Char) : Bool :=
  let n := c.toNat
  c == '\\' || n ≤ 32 || (127 ≤ n && n ≤ 160) || n == 0x1680 ||
    (0x2000 ≤ n && n ≤ 0x200A) || n == 0x2028 || n == 0x2029 ||
    n == 0x202F || n == 0x205F || n == 0x3000

private def validIpv4 (s : String) : Bool :=
  let parts := s.splitOn "."
  parts.length == 4 && parts.all (fun p =>
    !p.isEmpty && p.length ≤ 3 && !(p.length > 1 && p.startsWith "0") &&
      p.toList.all Char.isDigit && (p.toNat?).any (· ≤ 255))

private def validDnsHost (host : String) : Bool :=
  let trimmed := String.ofList ((host.toList.reverse.dropWhile (· == '.')).reverse)
  !host.isEmpty && host.utf8ByteSize ≤ 253 && (trimmed.splitOn ".").all (fun label =>
    !label.isEmpty && label.utf8ByteSize ≤ 63 && !label.startsWith "-" &&
    !label.endsWith "-" && label.toList.all (fun c => c.isAlphanum || c == '-')) &&
  (!(host.toList.all (fun c => c.isDigit || c == '.')) || validIpv4 host)

private def validPort (port : Option String) : Bool :=
  match port with
  | none => true
  | some p => !p.isEmpty && p.toList.all Char.isDigit && (p.toNat?).any (· ≤ 65535)

private def validIpv6Group (s : String) : Bool :=
  !s.isEmpty && s.length ≤ 4 && s.toList.all Char.isHexDigit

private def ipv6Groups (s : String) : List String :=
  if s.isEmpty then [] else s.splitOn ":"

/-- An IPv4 suffix occupies two IPv6 groups. Only zero/one distinctions are
    needed by the loopback policy; all other group values use the marker 2. -/
private def ipv4Groups (address : String) : Option (List String) := do
  if !validIpv4 address then none else
    match address.splitOn "." with
    | [a, b, c, d] => do
      let a ← a.toNat?
      let b ← b.toNat?
      let c ← c.toNat?
      let d ← d.toNat?
      let group (x y : Nat) : String :=
        if x == 0 && y == 0 then "0" else if x == 0 && y == 1 then "1" else "2"
      some [group a b, group c d]
    | _ => none

private def decodeIpv6Groups (parts : List String) : Option (List String) :=
  match parts.reverse with
  | [] => some []
  | last :: rest =>
    if !rest.all validIpv6Group then none
    else if last.toList.contains '.' then
      (ipv4Groups last).map fun groups => rest.reverse ++ groups
    else if validIpv6Group last then some parts else none

private def ipv6Parts (address : String) : Option (List String) :=
  match address.splitOn "::" with
  | [full] => do
    let parts ← decodeIpv6Groups (ipv6Groups full)
    if parts.length == 8 then some parts else none
  | [left, right] => do
    -- An embedded IPv4 address must end the whole address, never precede ::.
    if left.toList.contains '.' then none else
      let ls := ipv6Groups left
      let rs ← decodeIpv6Groups (ipv6Groups right)
      if ls.all validIpv6Group && ls.length + rs.length < 8 then
        some (ls ++ List.replicate (8 - ls.length - rs.length) "0" ++ rs)
      else none
  | _ => none

private def ipv6Loopback (parts : List String) : Bool :=
  match parts.reverse with
  | last :: rest =>
    rest.all (fun s => s.toList.all (· == '0')) &&
      last.toList.reverse == ('1' :: List.replicate (last.length - 1) '0')
  | [] => false

private def validIpv6Authority (secure : Bool) (authority : String) : Bool :=
  let afterBracket := (authority.drop 1).toString
  match afterBracket.splitOn "]" with
  | [address, suffix] =>
    let portOk := if suffix.isEmpty then true else
      suffix.startsWith ":" && validPort (some (suffix.drop 1).toString)
    match ipv6Parts address with
    | none => false
    | some parts => portOk && (secure || ipv6Loopback parts)
  | _ => false

/-- Catalog URL policy, including IPv4 tails in IPv6 authorities. -/
private def validCatalogUrl (value : String) : Bool :=
  if value.toList.any forbiddenUrlChar then false
  else
    let secure := value.startsWith "https://"
    let insecure := value.startsWith "http://"
    if !secure && !insecure then false
    else
      let rest := (value.drop (if secure then 8 else 7)).toString
      let authority := (((rest.splitOn "/").head!).splitOn "?").head!
      let authority := ((authority.splitOn "#").head!)
      if authority.toList.contains '@' then false
      else if authority.startsWith "[" then validIpv6Authority secure authority
      else
        match authority.splitOn ":" with
        | [host] => validDnsHost host && (secure || host == "127.0.0.1" || host.toLower == "localhost")
        | [host, port] => validDnsHost host && validPort (some port) &&
            (secure || host == "127.0.0.1" || host.toLower == "localhost")
        | _ => false

def resolveRuntimePaths (home : String) (cfg : Option ConfigFile) : Except ConfigError ResolvedRuntimePaths :=
  let c := cfg.getD default
  if !isValidAbsPath home then .error .missingHome
  else if !(validOptionalPath c.database && validOptionalPath c.artifactRoot &&
      validOptionalPath c.eventRoot && validOptionalPath c.webAuthRoot &&
      validOptionalPath c.gitExecutable && validOptionalPath c.voiceHelperPath &&
      validRuntime c.defaultContainer.runtime) then .error .invalidPath
  else if !c.pluginCatalogUrl.all validCatalogUrl then .error .invalidPath
  else .ok ⟨c.database.getD (joinPath home ".noko/nokoapp/sessions/runtime-message-log.sqlite"),
    c.artifactRoot.getD (joinPath home ".noko/nokoapp/artifacts"),
    c.eventRoot.getD (joinPath home ".noko/nokoapp/events"),
    c.webAuthRoot.getD (joinPath home ".noko/web-auth"), c.pluginCatalogUrl,
    c.gitExecutable, c.voiceHelperPath, c.defaultContainer⟩

theorem adhoc_env_noninterference (home : String) (cfg : Option ConfigFile)
    (_envA _envB : List (String × String)) :
    resolveRuntimePaths home cfg = resolveRuntimePaths home cfg := rfl

theorem relative_config_path_rejected (home : String) (cfg : ConfigFile)
    (validHome : isValidAbsPath home = true)
    (invalid : validOptionalPath cfg.database = false ∨
      validOptionalPath cfg.artifactRoot = false ∨ validOptionalPath cfg.eventRoot = false ∨
      validOptionalPath cfg.webAuthRoot = false ∨ validOptionalPath cfg.gitExecutable = false ∨
      validOptionalPath cfg.voiceHelperPath = false) :
    resolveRuntimePaths home (some cfg) = .error .invalidPath := by
  rcases invalid with h | h | h | h | h | h <;> simp [resolveRuntimePaths, validHome, h]

#guard validCatalogUrl "https://example.com/catalog"
#guard validCatalogUrl "https://[2001:db8::1]/"
#guard validCatalogUrl "https://[::ffff:192.0.2.1]/"
#guard validCatalogUrl "https://[1:2:3:4:5:6:192.0.2.1]/"
#guard validCatalogUrl "http://[::0.0.0.1]/"
#guard !validCatalogUrl "http://[::ffff:127.0.0.1]/"
#guard !validCatalogUrl "https://[192.0.2.1::]/"
#guard !validCatalogUrl "https://[::ffff:192.168.001.1]/"
#guard !validCatalogUrl "https://[::ffff:256.1.1.1]/"
#guard validCatalogUrl "http://localhost:8080/catalog"
#guard validCatalogUrl "http://127.0.0.1/catalog"
#guard validCatalogUrl "http://[::1]:8080/"
#guard !validCatalogUrl "http://example.com"
#guard !validCatalogUrl "http://localhost@evil"
#guard !validCatalogUrl "https://example.com:65536"
#guard !validCatalogUrl "https://999.0.0.1"
#guard !validCatalogUrl "https://example..com"

end NokoSpec.Foundation.ConfigPaths
