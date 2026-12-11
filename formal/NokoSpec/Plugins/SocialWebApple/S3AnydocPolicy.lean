import NokoSpec.Foundation.Fsafe
import NokoSpec.Common.ListLemmas
namespace NokoSpec.Plugins.SocialWebApple.S3AnydocPolicy
open NokoSpec.Foundation

def validS3ObjectKey (k : Fsafe.Path) : Bool := decide (k.length ≤ 1024) && Fsafe.validRel k
inductive PayloadPolicy where
  | unsignedPayload | sha256Hex64 | streaming | other
  deriving DecidableEq, Repr
structure SigV4PolicyInput where
  skewAbsSecs : Nat
  presignedTtlSecs : Option Nat
  region : String
  acceptedRegions : List String
  payload : PayloadPolicy

def verifySigV4Policy (i : SigV4PolicyInput) : Bool :=
  decide (i.skewAbsSecs ≤ 900) && i.presignedTtlSecs.all (fun ttl => decide (ttl ≤ 604800)) &&
  i.acceptedRegions.contains i.region && (i.payload == .unsignedPayload || i.payload == .sha256Hex64)
structure S3Grant where
  principal : String
  op : String
  bucket : String
  keyPrefix : String

def authorizeS3 (grants : List S3Grant) (principal op bucket key : String) : Bool :=
  grants.any fun g => g.principal == principal && g.op == op && g.bucket == bucket && key.startsWith g.keyPrefix
structure PageTokenScope where
  backend : String
  principal : String
  op : String
  bucket : String
  grantPrefix : String
  requestedPrefix : String
  delimiter : String
  expiresAt : Int
  deriving DecidableEq, Repr

def verifyPageTokenScope (e a : PageTokenScope) (now : Int) : Bool :=
  e.backend == a.backend && e.principal == a.principal && e.op == a.op && e.bucket == a.bucket &&
  e.grantPrefix == a.grantPrefix && e.requestedPrefix == a.requestedPrefix && e.delimiter == a.delimiter && decide (now ≤ a.expiresAt)
inductive AnydocFormat where
  | doc | docx | odt | pdf | ppt | pptx | rtf | epub | excel | ods | odp | csv
  deriving DecidableEq, Repr

def parseFormat (s : String) : Option AnydocFormat :=
  match s.toLower with
  | "doc" => some .doc
  | "docx" | "docm" => some .docx
  | "odt" => some .odt
  | "pdf" => some .pdf
  | "ppt" | "pps" | "pot" => some .ppt
  | "pptx" | "pptm" | "ppsx" | "ppsm" => some .pptx
  | "rtf" => some .rtf
  | "epub" => some .epub
  | "excel" | "xlsx" | "xlsm" | "xlsb" | "xls" => some .excel
  | "ods" => some .ods
  | "odp" => some .odp
  | "csv" => some .csv
  | _ => none

def formatFromExtension := parseFormat
def resolveFormat (explicit content ext : Option AnydocFormat) : Option AnydocFormat :=
  explicit.orElse fun _ => content.orElse fun _ => ext
structure AnydocLimits where
  maxInputBytes : Nat
  maxMarkdownBytes : Nat
  maxDocuments : Nat

def validAnydocLimits (l : AnydocLimits) : Bool :=
  decide (l.maxInputBytes ≤ 256000000 ∧ l.maxMarkdownBytes ≤ 8000000 ∧ l.maxDocuments ≤ 50)
def truncatedLen (rawLen maxBytes : Nat) : Nat := min rawLen maxBytes
inductive AnydocError where
  | invalidRoot | invalidPath | symlink | notRegular | inputTooLarge | tooManyDocuments | policyBlocked
  deriving DecidableEq, Repr
structure RootWalkCheck where
  rootAncestorSymlink : Bool
  rootComps : List Fsafe.Comp
  relPath : Fsafe.Path
  encounteredSymlink : Bool

def checkRootWalk (w : RootWalkCheck) : Except AnydocError (List Fsafe.Comp) :=
  if w.rootAncestorSymlink then .error .invalidRoot
  else if !Fsafe.validRel w.relPath then .error .invalidPath
  else if w.encounteredSymlink then .error .symlink
  else .ok (Fsafe.resolve w.rootComps (Fsafe.split w.relPath))
structure BoundedReadCheck where
  isRegularFile : Bool
  isSpecialOrFifo : Bool
  statSize : Nat
  streamBytes : Nat
  maxInputBytes : Nat
  docCount : Nat
  maxDocuments : Nat

def checkBoundedRead (w : BoundedReadCheck) : Except AnydocError Unit :=
  if !w.isRegularFile || w.isSpecialOrFifo then .error .notRegular
  else if w.maxInputBytes > 256000000 || w.statSize > w.maxInputBytes || w.streamBytes > w.maxInputBytes then .error .inputTooLarge
  else if w.maxDocuments > 50 || w.docCount > w.maxDocuments then .error .tooManyDocuments
  else .ok ()
inductive ExecMode where
  | workflowPlugin | standaloneCli
  deriving DecidableEq, Repr
inductive SelectedConverter where
  | native | operatorBin (bin : String) | standaloneBin (bin : String)
  deriving DecidableEq, Repr

def selectConverter (mode : ExecMode) (operatorBin workflowOverride : Option String) : Except AnydocError SelectedConverter :=
  match mode, operatorBin, workflowOverride with
  | .workflowPlugin, _, some _ => .error .policyBlocked
  | .workflowPlugin, some b, none => .ok (.operatorBin b)
  | .workflowPlugin, none, none => .ok .native
  | .standaloneCli, _, some b => .ok (.standaloneBin b)
  | .standaloneCli, some b, none => .ok (.operatorBin b)
  | .standaloneCli, none, none => .ok .native

theorem s3_valid_key_contained_in_bucket (k : Fsafe.Path) (bucketRoot : List Fsafe.Comp)
    (h : validS3ObjectKey k = true) : bucketRoot <+: Fsafe.resolve bucketRoot (Fsafe.split k) := by
  have hvalid : Fsafe.validRel k = true := by
    simp only [validS3ObjectKey, Bool.and_eq_true] at h
    exact h.2
  exact (Fsafe.validRel_resolve_prefix bucketRoot k hvalid).1

theorem s3_streaming_payload_always_rejected (inp : SigV4PolicyInput)
    (h : inp.payload = .streaming) : verifySigV4Policy inp = false := by
  simp [verifySigV4Policy, h]

theorem s3_skew_and_presigned_bounds (inp : SigV4PolicyInput) :
    (inp.skewAbsSecs > 900 → verifySigV4Policy inp = false) ∧
    (∀ ttl, inp.presignedTtlSecs = some ttl → ttl > 604800 → verifySigV4Policy inp = false) := by
  constructor
  · intro h; simp [verifySigV4Policy, Nat.not_le_of_gt h]
  · intro ttl h ht; simp [verifySigV4Policy, h, Nat.not_le_of_gt ht]

theorem s3_authz_default_deny (principal op bucket key : String) :
    authorizeS3 [] principal op bucket key = false := by rfl

theorem s3_pagetoken_scope_exact (expected actual : PageTokenScope) (now : Int) :
    verifyPageTokenScope expected actual now = true ↔
    (expected.backend = actual.backend ∧ expected.principal = actual.principal ∧ expected.op = actual.op ∧
     expected.bucket = actual.bucket ∧ expected.grantPrefix = actual.grantPrefix ∧
     expected.requestedPrefix = actual.requestedPrefix ∧ expected.delimiter = actual.delimiter ∧ now ≤ actual.expiresAt) := by
  simp [verifyPageTokenScope, Bool.and_eq_true, and_assoc]

theorem anydoc_extension_aliases_sound :
    formatFromExtension "xlsx" = some .excel ∧ formatFromExtension "XLSX" = some .excel ∧
    formatFromExtension "xlsm" = some .excel ∧ formatFromExtension "xlsb" = some .excel ∧
    formatFromExtension "xls" = some .excel ∧ formatFromExtension "docm" = some .docx ∧
    formatFromExtension "pptm" = some .pptx ∧ formatFromExtension "ppsx" = some .pptx ∧
    formatFromExtension "ppsm" = some .pptx ∧ formatFromExtension "pps" = some .ppt ∧
    formatFromExtension "pot" = some .ppt := by decide +kernel

theorem anydoc_format_precedence (a b c : AnydocFormat) :
    resolveFormat (some a) (some b) (some c) = some a ∧
    resolveFormat none (some b) (some c) = some b ∧ resolveFormat none none (some c) = some c := by
  simp [resolveFormat]

theorem anydoc_strict_root_and_walk_containment (w : RootWalkCheck) (resolved : List Fsafe.Comp)
    (h : checkRootWalk w = .ok resolved) : w.rootAncestorSymlink = false ∧
    Fsafe.validRel w.relPath = true ∧ w.encounteredSymlink = false ∧ w.rootComps <+: resolved := by
  simp only [checkRootWalk] at h
  split at h <;> simp_all
  split at h <;> simp_all
  split at h <;> simp_all
  subst resolved
  exact (Fsafe.validRel_resolve_prefix _ _ (by assumption)).1

theorem anydoc_bounded_read_rejects_special_growth_and_oversize (w : BoundedReadCheck) :
    (w.isRegularFile = false ∨ w.isSpecialOrFifo = true ∨ w.statSize > w.maxInputBytes ∨
     w.streamBytes > w.maxInputBytes ∨ w.maxInputBytes > 256000000 ∨
     w.maxDocuments > 50 ∨ w.docCount > w.maxDocuments) → ∃ e, checkBoundedRead w = .error e := by
  intro h
  simp only [checkBoundedRead]
  repeat' (first | split | simp_all)
  omega

theorem anydoc_truncation_bounded (rawLen maxBytes : Nat) : truncatedLen rawLen maxBytes ≤ min rawLen maxBytes := by
  exact Nat.le_refl _

theorem anydoc_workflow_converter_operator_controlled (opBin wfOv : Option String) :
    (∀ ov, selectConverter .workflowPlugin opBin (some ov) = .error .policyBlocked) ∧
    (∀ sel, selectConverter .workflowPlugin opBin wfOv = .ok sel → wfOv = none ∧
      (sel = .native ∨ ∃ b, opBin = some b ∧ sel = .operatorBin b)) := by
  constructor
  · intro ov; cases opBin <;> rfl
  · intro sel h; cases wfOv <;> cases opBin <;> simp_all [selectConverter]

#guard validS3ObjectKey [46, 46, 47, 115] == false
#guard verifySigV4Policy ⟨0, none, "us", ["us"], .streaming⟩ == false
#guard formatFromExtension "XLSX" == some .excel
#guard (match checkRootWalk ⟨true, [], [97], false⟩ with | .error .invalidRoot => true | _ => false)
#guard (match selectConverter .workflowPlugin none (some "x") with | .error .policyBlocked => true | _ => false)
end NokoSpec.Plugins.SocialWebApple.S3AnydocPolicy
