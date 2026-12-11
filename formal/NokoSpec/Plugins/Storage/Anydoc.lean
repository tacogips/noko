import NokoSpec.Plugins.Google.GoogleOAuthScope

import NokoSpec.Plugins.SocialWebApple.S3AnydocPolicy

namespace NokoSpec.Plugins.Storage.Anydoc
open NokoSpec.Plugins.SocialWebApple.S3AnydocPolicy

/-- The exact set of workflow-controlled override keys examined in config, inputs,
and variables, both on the root object and its addon object. -/
def overrideKeys : List String :=
  ["binaryPath", "anydocBin", "anydoc-bin", "converter", "converterPath", "NOKO_ANYDOC_BIN"]

def containsOverride (scopes : List (List String)) : Bool :=
  scopes.any fun keys => keys.any overrideKeys.contains

/-- In plugin mode non-workflow commands are blocked; workflow overrides are
blocked independently of the mode. -/
def pluginOverrideBlocked (pluginMode workflow : Bool) (scopes : List (List String)) : Bool :=
  (pluginMode && !workflow) || containsOverride scopes

theorem override_key_in_scope_blocked (scopes : List (List String))
    (h : containsOverride scopes = true) (plugin workflow : Bool) :
    pluginOverrideBlocked plugin workflow scopes = true := by
  simp [pluginOverrideBlocked, h]

structure WorkflowEnvelope where
  status : String
  exitCode : Nat
  documentCount : Nat
  convertedCount : Nat
  failedCount : Nat
  markdown : String
  replyText : String
  hasMarkdown : Bool
  hasFailures : Bool
  deriving Repr

def workflowEnvelope (documents : List (Bool × String)) : WorkflowEnvelope :=
  let converted := documents.filter (fun d => d.1)
  let markdown := String.intercalate "\n\n---\n\n" (converted.map (·.2))
  let failed := documents.length - converted.length
  ⟨"ok", 0, documents.length, converted.length, failed, markdown, markdown,
    !markdown.isEmpty, decide (failed > 0)⟩

/-- Exit status of representative workflow invocations: success, policy denial,
and invalid input respectively. -/
def workflowExitCode (scenario : String) : Option Nat :=
  match scenario with
  | "success" => some 0
  | "policy" => some 1
  | "invalid" => some 2
  | _ => none

/-- The caller has detected an override in one of the inspected request scopes. -/
def admitRequest (cliOverride : Bool) (scopes : List (List String)) (envBlocked badVersion : Bool) (paths : List String)
    (maxDocuments : Nat) : Except AnydocError (List String) :=
  if cliOverride || containsOverride scopes || envBlocked || badVersion then .error .policyBlocked
  else
    let docs := (paths.filter (· != "")).eraseDups
    if docs.isEmpty then .error .invalidPath
    else if maxDocuments > 50 || docs.length > maxDocuments then .error .tooManyDocuments
    else .ok docs

theorem override_keys_always_blocked (cli env ver : Bool) (scopes : List (List String))
    (paths : List String) (cap : Nat) (key : String) (field : List String)
    (hk : key ∈ overrideKeys) (hf : key ∈ field) (hs : field ∈ scopes) :
    admitRequest cli scopes env ver paths cap = .error .policyBlocked := by
  have h : containsOverride scopes = true := by
    simp only [containsOverride, List.any_eq_true, List.contains_iff_mem]
    exact ⟨field, hs, key, hf, hk⟩
  simp [admitRequest, h]

theorem documents_capped_and_deduped (cli env ver : Bool) (scopes : List (List String))
    (paths docs : List String) (cap : Nat) (h : admitRequest cli scopes env ver paths cap = .ok docs) :
    docs.length ≤ cap ∧ docs.Nodup := by
  simp only [admitRequest] at h
  split at h
  · contradiction
  · split at h
    · contradiction
    · split at h
      · contradiction
      · rename_i bound
        cases h
        have hb : ¬ (paths.filter (· != "")).eraseDups.length > cap := by
          simp only [Bool.or_eq_true, decide_eq_true_eq, not_or] at bound
          exact bound.2
        exact ⟨Nat.le_of_not_gt hb, (NokoSpec.Plugins.Google.GoogleOAuthScope.dup_sub_nodup _).2⟩

def pluginModeBlocked (pluginMode workflow : Bool) : Bool := pluginMode && !workflow

def detectFormat (content : List UInt8) : Option AnydocFormat :=
  if [37, 80, 68, 70, 45].isPrefixOf content then some .pdf
  else if [123, 92, 114, 116, 102].isPrefixOf content then some .rtf
  else none

theorem detect_format_magic_precedence (bytes : List UInt8) (fmt ext : AnydocFormat)
    (h : detectFormat bytes = some fmt) : resolveFormat none (detectFormat bytes) (some ext) = some fmt := by
  simp [resolveFormat, h]

/-- Intended policy: the operator executable must be absolute and explicitly
allowlisted. The current Rust predicate only checks the former. -/
def isOperatorPath (path : String) (allowlist : List String) : Bool :=
  path.startsWith "/" && allowlist.contains path

/-- Fixture: an absolute operator path absent from an empty allowlist. -/
def operatorPolicyFixture (caseName : String) : Option Bool :=
  if caseName == "fixed" then some (isOperatorPath "/unlisted/tool" []) else none

theorem operator_path_absolute_and_allowlisted (path : String) (allowlist : List String)
    (h : isOperatorPath path allowlist = true) :
    path.startsWith "/" = true ∧ allowlist.contains path = true := by
  simpa [isOperatorPath] using h

/-- Unicode White_Space, matching Rust's char::is_whitespace. -/
def unicodeWhitespace (c : Char) : Bool :=
  let n := c.toNat
  (n ≥ 0x9 && n ≤ 0xd) || n == 0x20 || n == 0x85 || n == 0xa0 ||
  n == 0x1680 || (n ≥ 0x2000 && n ≤ 0x200a) || n == 0x2028 ||
  n == 0x2029 || n == 0x202f || n == 0x205f || n == 0x3000

def validVersionParts (version suffix : String) : Bool :=
  !version.isEmpty && !(version.toList.any unicodeWhitespace) && suffix == version ++ ")"

def trimWhitespace (s : String) : String :=
  String.ofList (((s.toList.dropWhile unicodeWhitespace).reverse.dropWhile unicodeWhitespace).reverse)

def validVersion (text : String) : Bool :=
  match (trimWhitespace text).splitOn " (anydoc " with
  | [version, suffix] => validVersionParts version suffix
  | _ => false

theorem invalid_version_rejected (text version suffix : String)
    (h : (trimWhitespace text).splitOn " (anydoc " = [version, suffix])
    (mismatch : suffix ≠ version ++ ")") : validVersion text = false := by
  simp [validVersion, h, validVersionParts, mismatch]

/-- ZIP and OLE identify containers rather than a unique document format. -/
inductive ContainerMagic where
  | pdf | rtf | zip | ole | unknown
  deriving DecidableEq, Repr

def containerMagic (bytes : List UInt8) : ContainerMagic :=
  if [37, 80, 68, 70, 45].isPrefixOf bytes then .pdf
  else if [123, 92, 114, 116, 102].isPrefixOf bytes then .rtf
  else if [80, 75, 3, 4].isPrefixOf bytes then .zip
  else if [208, 207, 17, 224, 161, 177, 26, 225].isPrefixOf bytes then .ole
  else .unknown

theorem root_read_contained (w : RootWalkCheck) (resolved : List NokoSpec.Foundation.Fsafe.Comp)
    (h : checkRootWalk w = .ok resolved) : w.rootComps <+: resolved :=
  (anydoc_strict_root_and_walk_containment w resolved h).2.2.2

theorem bounded_read_never_exceeds (w : BoundedReadCheck)
    (h : checkBoundedRead w = .ok ()) : w.streamBytes ≤ w.maxInputBytes := by
  by_cases hb : w.streamBytes ≤ w.maxInputBytes
  · exact hb
  · have ht : w.streamBytes > w.maxInputBytes := Nat.lt_of_not_ge hb
    obtain ⟨e, he⟩ := anydoc_bounded_read_rejects_special_growth_and_oversize w (Or.inr (Or.inr (Or.inr (Or.inl ht))))
    rw [h] at he
    cases he

end NokoSpec.Plugins.Storage.Anydoc
