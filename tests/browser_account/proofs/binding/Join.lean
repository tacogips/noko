import Ceremony
import Commit
import Insert
import Session
import Lifecycle

namespace AccountBinding.Preservation

/-
Lane interfaces in AccountBinding.Preservation

  optionsStep_ok : Pres Both optionsStep
  takeStep_ok : Pres Running takeStep
  verificationStep_ok : Pres Running verificationStep
  commitStep_ok : Pres Running commitStep
  reservationStep_ok : Pres Running reservationStep
  insertionStep_ok : Pres Running insertionStep
  deliveryStep_ok : Pres Running deliveryStep
  cookieStep_ok : Pres Running cookieStep
  eligibilityStep_ok : Pres Running eligibilityStep
  logoutStep_ok : Pres Running logoutStep
  deletionStep_ok : Pres Both deletionStep
  ownerStep_ok : Pres Both ownerStep
  crashRestart_ok : Pres Both crashRestart
  idleCut_ok : Pres Both idleCut
  externalStep_ok : Pres Running externalStep
  loadPriorRow_ok : Pres Running loadPriorRow
  observeDeviceRow_ok : Pres Running (fun p => observeExistingRow p "device")

Common's Holds eliminators keep the subactions abstract. In Lean 4.36
the split uses the generated Action constructors and needs no local
Decidable instance. The generated step uses the literal device action.
Step reads the old valuation through v.s, and Good w unfolds to the
exact conclusion of OneStep. The embedding supplies case equivalence
and reachability induction.
-/

theorem step_ok : Pres Both step := by
  intro p w hp _ edge
  unfold step at edge
  rcases holds_any edge with stoppedArm | runningArm
  · obtain ⟨_, alternatives⟩ := holds_tested stoppedArm
    rcases holds_any alternatives with hIdle | alternatives
    · exact idleCut_ok p w hp True.intro hIdle
    rcases holds_any alternatives with hOwner | alternatives
    · exact ownerStep_ok p w hp True.intro hOwner
    rcases holds_any alternatives with hOptions | alternatives
    · exact optionsStep_ok p w hp True.intro hOptions
    rcases holds_any alternatives with hDeletion | hRestart
    · exact deletionStep_ok p w hp True.intro hDeletion
    · exact crashRestart_ok p w hp True.intro hRestart
  · obtain ⟨hRunning, alternatives⟩ := holds_tested runningArm
    rcases holds_any alternatives with hOptions | alternatives
    · exact optionsStep_ok p w hp True.intro hOptions
    rcases holds_any alternatives with hTake | alternatives
    · exact takeStep_ok p w hp hRunning hTake
    rcases holds_any alternatives with hVerification | alternatives
    · exact verificationStep_ok p w hp hRunning hVerification
    rcases holds_any alternatives with hCommit | alternatives
    · exact commitStep_ok p w hp hRunning hCommit
    rcases holds_any alternatives with hReservation | alternatives
    · exact reservationStep_ok p w hp hRunning hReservation
    rcases holds_any alternatives with hInsertion | alternatives
    · exact insertionStep_ok p w hp hRunning hInsertion
    rcases holds_any alternatives with hDelivery | alternatives
    · exact deliveryStep_ok p w hp hRunning hDelivery
    rcases holds_any alternatives with hCookie | alternatives
    · exact cookieStep_ok p w hp hRunning hCookie
    rcases holds_any alternatives with hEligibility | alternatives
    · exact eligibilityStep_ok p w hp hRunning hEligibility
    rcases holds_any alternatives with hDeletion | alternatives
    · exact deletionStep_ok p w hp True.intro hDeletion
    rcases holds_any alternatives with hLogout | alternatives
    · exact logoutStep_ok p w hp hRunning hLogout
    rcases holds_any alternatives with hExternal | alternatives
    · exact externalStep_ok p w hp hRunning hExternal
    rcases holds_any alternatives with hPrior | alternatives
    · exact loadPriorRow_ok p w hp hRunning hPrior
    rcases holds_any alternatives with hDevice | alternatives
    · exact observeDeviceRow_ok p w hp hRunning hDevice
    rcases holds_any alternatives with hRestart | hIdle
    · exact crashRestart_ok p w hp True.intro hRestart
    · exact idleCut_ok p w hp True.intro hIdle

theorem production : OneStep := by
  intro v w hInvariant edge
  exact step_ok v.s w hInvariant True.intro edge

theorem production_cases : OneStepCases :=
  one_step_iff_case_obligations.mp production

theorem all_safe (v : Valuation) (h : Reachable v) : safe v :=
  reachable_safe production h

#print axioms optionsStep_ok
#print axioms takeStep_ok
#print axioms verificationStep_ok
#print axioms commitStep_ok
#print axioms reservationStep_ok
#print axioms insertionStep_ok
#print axioms deliveryStep_ok
#print axioms cookieStep_ok
#print axioms eligibilityStep_ok
#print axioms logoutStep_ok
#print axioms deletionStep_ok
#print axioms ownerStep_ok
#print axioms crashRestart_ok
#print axioms idleCut_ok
#print axioms externalStep_ok
#print axioms loadPriorRow_ok
#print axioms observeDeviceRow_ok
#print axioms step_ok
#print axioms production
#print axioms production_cases
#print axioms all_safe

end AccountBinding.Preservation
