namespace NokoSpec.Plugins.SocialWebApple.XDigest

/-- Topic suggestions can only cite posts selected by the fetch-normalization step. -/
def retainedSources (selected proposed : List String) : List String :=
  proposed.filter fun id => selected.contains id

def retainedTopics (selected : List String) (topics : List (List String)) : List (List String) :=
  (topics.map (retainedSources selected)).filter fun sources => !sources.isEmpty

theorem retained_source_was_selected (selected proposed : List String) (id : String)
    (retained : id ∈ retainedSources selected proposed) : id ∈ selected := by
  simp [retainedSources] at retained
  exact retained.2

theorem retained_topic_has_a_selected_source (selected : List String)
    (topics : List (List String)) (sources : List String)
    (retained : sources ∈ retainedTopics selected topics) :
    ∃ id, id ∈ sources ∧ id ∈ selected := by
  simp [retainedTopics] at retained
  obtain ⟨⟨proposed, _, projection⟩, nonempty⟩ := retained
  subst sources
  cases h : retainedSources selected proposed with
  | nil => simp [h] at nonempty
  | cons id rest =>
    have hm : id ∈ retainedSources selected proposed := by simp [h]
    exact ⟨id, by simp, retained_source_was_selected selected proposed id hm⟩

/-- The branch is enabled only when the validated summary has a topic and reply. -/
def shouldSend (topics : List (List String)) (nonblankReply : Bool) : Bool :=
  !topics.isEmpty && nonblankReply

theorem enabled_delivery_has_a_selected_source (selected : List String)
    (topics : List (List String)) (nonblankReply : Bool)
    (send : shouldSend (retainedTopics selected topics) nonblankReply = true) :
    ∃ id, id ∈ selected := by
  simp [shouldSend, Bool.and_eq_true] at send
  cases h : retainedTopics selected topics with
  | nil => simp [h] at send
  | cons sources rest =>
    have hm : sources ∈ retainedTopics selected topics := by simp [h]
    obtain ⟨id, _, inSelected⟩ := retained_topic_has_a_selected_source selected topics sources hm
    exact ⟨id, inSelected⟩

/-- Model the atomic publication point. The result of a directory sync after
publication does not determine which cursor a live reader can see. -/
def settledCursor (previous candidate : String) (published : Bool) : String :=
  if candidate.isEmpty || !published then previous else candidate

theorem empty_watermark_preserves_cursor (previous : String) (stored : Bool) :
    settledCursor previous "" stored = previous := by
  simp [settledCursor]

theorem failure_before_publication_preserves_cursor (previous candidate : String) :
    settledCursor previous candidate false = previous := by
  simp [settledCursor]

#guard retainedTopics ["101"] [["900", "101"], ["901"]] == [["101"]]

end NokoSpec.Plugins.SocialWebApple.XDigest
