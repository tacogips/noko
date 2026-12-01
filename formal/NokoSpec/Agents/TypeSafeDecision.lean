namespace NokoSpec.Agents.TypeSafeDecision

inductive Primitive where
  | choice | score | noul | box
  deriving DecidableEq, Repr

abbrev TypedId := String × Primitive

/-- Models the response ID and kind gate after decoding, independently of probabilities. -/
def accepts (questions answers : List TypedId) : Bool :=
  !questions.isEmpty &&
    decide (questions.map Prod.fst).Nodup &&
    decide (answers.map Prod.fst).Nodup &&
    (questions.length == answers.length) &&
    questions.all (fun question => decide (question ∈ answers))

theorem accepted_questions_have_unique_ids (questions answers : List TypedId)
    (accepted : accepts questions answers = true) :
    (questions.map Prod.fst).Nodup := by
  simp only [accepts, Bool.and_eq_true, decide_eq_true_eq, beq_iff_eq, List.all_eq_true] at accepted
  exact accepted.1.1.1.2

theorem accepted_answers_have_unique_ids (questions answers : List TypedId)
    (accepted : accepts questions answers = true) :
    (answers.map Prod.fst).Nodup := by
  simp only [accepts, Bool.and_eq_true, decide_eq_true_eq, beq_iff_eq, List.all_eq_true] at accepted
  exact accepted.1.1.2

theorem accepted_answers_match_count (questions answers : List TypedId)
    (accepted : accepts questions answers = true) :
    questions.length = answers.length := by
  simp only [accepts, Bool.and_eq_true, decide_eq_true_eq, beq_iff_eq, List.all_eq_true] at accepted
  exact accepted.1.2

theorem accepted_answers_contain_requested_kind (questions answers : List TypedId)
    (accepted : accepts questions answers = true) (question : TypedId)
    (requested : question ∈ questions) : question ∈ answers := by
  simp only [accepts, Bool.and_eq_true, decide_eq_true_eq, beq_iff_eq, List.all_eq_true] at accepted
  exact accepted.2 question requested

theorem wrong_kind_cannot_satisfy_request (questions answers : List TypedId)
    (question : TypedId) (requested : question ∈ questions) (missing : question ∉ answers) :
    accepts questions answers = false := by
  cases result : accepts questions answers with
  | false => rfl
  | true => exact (missing (accepted_answers_contain_requested_kind questions answers result question requested)).elim

theorem accepted_answers_are_requested (questions answers : List TypedId)
    (accepted : accepts questions answers = true) (answer : TypedId)
    (received : answer ∈ answers) : answer ∈ questions := by
  by_cases requested : answer ∈ questions
  · exact requested
  · have uniqueQuestions : questions.Nodup :=
      List.Pairwise.of_map Prod.fst
        (fun _ _ different equal => different (congrArg Prod.fst equal))
        (accepted_questions_have_unique_ids questions answers accepted)
    have subset : answer :: questions ⊆ answers := by
      intro candidate membership
      rcases List.mem_cons.mp membership with rfl | fromRequest
      · exact received
      · exact accepted_answers_contain_requested_kind questions answers accepted candidate fromRequest
    have lengthBound :=
      (List.nodup_cons.mpr ⟨requested, uniqueQuestions⟩).length_le_of_subset subset
    rw [List.length_cons, accepted_answers_match_count questions answers accepted] at lengthBound
    exact (Nat.not_succ_le_self _ lengthBound).elim

example : accepts [("choice", .choice), ("choice", .choice)]
    [("choice", .choice), ("extra", .score)] = false := by decide

end NokoSpec.Agents.TypeSafeDecision
