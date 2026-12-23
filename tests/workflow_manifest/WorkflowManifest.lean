-- The ordered decision of `workflow manifest validate` in
-- `odin/pkgcli/workflow.odin`. JSON and operating system observations are
-- inputs. This file certifies neither parsing nor file access.

namespace WorkflowManifest

def legacyName : String := "riela-package.json"

inductive Source where
  | noko | riela
  deriving DecidableEq

def source (base : String) : Source :=
  if base = legacyName then .riela else .noko

def refused (native : Bool) (s : Source) (executable : Bool) : Bool :=
  match s with
  | .noko => native
  | .riela => native && executable

inductive Stage where
  | parse | read | decode | execution | done
  deriving DecidableEq

structure Facts where
  argv : Bool
  read : Bool
  valid : Bool
  native : Bool
  base : String
  executable : Bool

def outcome (f : Facts) : Stage :=
  if f.argv = false then .parse
  else if f.read = false then .read
  else if f.valid = false then .decode
  else if refused f.native (source f.base) f.executable = true then .execution
  else .done

theorem done_iff (f : Facts) : outcome f = .done ↔
    f.argv = true ∧ f.read = true ∧ f.valid = true ∧
      (f.native = false ∨ (f.base = legacyName ∧ f.executable = false)) := by
  obtain ⟨argv, read, valid, native, base, executable⟩ := f
  by_cases h : base = legacyName <;>
    cases argv <;> cases read <;> cases valid <;> cases native <;> cases executable <;>
    simp [outcome, refused, source, h]

theorem usage_first (f : Facts) (h : f.argv = false) : outcome f = .parse := by
  simp [outcome, h]

theorem read_second (f : Facts) (h₁ : f.argv = true) (h₂ : f.read = false) :
    outcome f = .read := by
  simp [outcome, h₁, h₂]

theorem decode_third (f : Facts) (h₁ : f.argv = true) (h₂ : f.read = true)
    (h₃ : f.valid = false) : outcome f = .decode := by
  simp [outcome, h₁, h₂, h₃]

def reads (f : Facts) : Nat :=
  if f.argv = false then 0 else 1

theorem at_most_one_read (f : Facts) : reads f ≤ 1 := by
  unfold reads
  split
  · exact Nat.zero_le 1
  · exact Nat.le_refl 1

theorem no_read_after_usage (f : Facts) (h : f.argv = false) : reads f = 0 := by
  simp [reads, h]

def exitCode : Stage → Nat
  | .parse => 2
  | .done => 0
  | _ => 1

def stdoutOf (s : Stage) (json : Bool) : String :=
  match s with
  | .done => if json = true then "{\"valid\":true}\n" else "manifest is valid\n"
  | _ => ""

theorem json_output : stdoutOf .done true = "{\"valid\":true}\n" := rfl

theorem text_output : stdoutOf .done false = "manifest is valid\n" := rfl

theorem refusal_output (s : Stage) (json : Bool) (h : s ≠ .done) :
    stdoutOf s json = "" ∧ exitCode s ≠ 0 := by
  cases s with
  | done => exact absurd rfl h
  | parse => exact ⟨rfl, by decide⟩
  | read => exact ⟨rfl, by decide⟩
  | decode => exact ⟨rfl, by decide⟩
  | execution => exact ⟨rfl, by decide⟩

-- Version rule. `none` is absent or null. The flag records a blank string.
def versionOk (s : Source) (blank : Option Bool) : Bool :=
  match blank with
  | some b => !b
  | none => match s with
    | .noko => false
    | .riela => true

theorem noko_requires_version (b : Option Bool) :
    versionOk .noko b = true ↔ b = some false := by
  cases b with
  | none => simp [versionOk]
  | some v => cases v <;> simp [versionOk]

theorem blank_version_rejected (s : Source) : versionOk s (some true) = false := rfl

-- Integrity rule on presence, equality and length observations.
structure Integrity where
  algorithm : Option String
  format : Option String
  prefixedLength : Option Nat
  bareLength : Option Nat

def integrityOk (s : Source) (i : Integrity) : Bool :=
  let current := i.prefixedLength == some 64 && i.format == some "noko-pkg-sha256-v1"
  let legacy := match s with
    | .noko => false
    | .riela => i.format == none && (i.prefixedLength == some 64 || i.bareLength == some 64)
  i.algorithm.getD "sha256" == "sha256" && (current || legacy)

theorem noko_integrity_is_current (i : Integrity) (h : integrityOk .noko i = true) :
    i.prefixedLength = some 64 ∧ i.format = some "noko-pkg-sha256-v1" := by
  unfold integrityOk at h
  simp only [Bool.or_false, Bool.and_eq_true, beq_iff_eq] at h
  exact h.2

-- Checksum pair rule. The length is that of an all hexadecimal checksum.
def checksumOk (s : Source) (algorithm : Option String) (length : Option Nat) : Bool :=
  match algorithm, length with
  | none, none => true
  | some a, some n =>
    match s with
    | .noko => false
    | .riela => a == "md5" && n == 32
  | _, _ => false

theorem noko_checksum (a : Option String) (n : Option Nat) :
    checksumOk .noko a n = true ↔ a = none ∧ n = none := by
  cases a <;> cases n <;> simp [checksumOk]

-- Concrete boundary examples.
example : outcome ⟨true, true, true, true, "riela-package.json", false⟩ = .done := by
  simp [outcome, refused, source, legacyName]

example : outcome ⟨true, true, true, true, "riela-package.json", true⟩ = .execution := by
  simp [outcome, refused, source, legacyName]

example : outcome ⟨true, true, true, true, "Riela-package.json", false⟩ = .execution := by
  simp [outcome, refused, source, legacyName]

end WorkflowManifest
