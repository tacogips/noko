namespace NokoSpec.Plugins.SocialWebApple.XFollowingTimeline

inductive Request where
  | accountMe
  | following (account : String)
  | tweets (user : String)
  deriving DecidableEq, Repr

/-- A successful account and following response admit only a bounded list of
validated user IDs. Failure or cancellation may stop at any prefix. -/
def plannedRequests (account : String) (users : List String) (maxUsers : Nat) : List Request :=
  [.accountMe, .following account] ++ (users.take (min maxUsers 100)).map Request.tweets

theorem planned_requests_use_at_most_one_hundred_and_two_calls
    (account : String) (users : List String) (maxUsers : Nat) :
    (plannedRequests account users maxUsers).length ≤ 102 := by
  simp [plannedRequests]
  omega

theorem a_timeline_request_uses_an_admitted_user
    (account user : String) (users : List String) (maxUsers : Nat)
    (requested : .tweets user ∈ plannedRequests account users maxUsers) :
    user ∈ users.take (min maxUsers 100) := by
  simp only [plannedRequests, List.cons_append, List.nil_append, List.mem_cons,
    reduceCtorEq, false_or, List.mem_map] at requested
  obtain ⟨other, admitted, equal⟩ := requested
  cases equal
  exact admitted

/-- Only a completed aggregate can reach the downstream digest. A valid empty
timeline is a completed aggregate with an empty list of rows. -/
def finalPage (rows : List String) (completed : Bool) (maxResults : Nat) : Option (List String) :=
  if completed then some (rows.take (min maxResults 100)) else none

theorem incomplete_aggregate_has_no_page (rows : List String) (maxResults : Nat) :
    finalPage rows false maxResults = none := rfl

theorem published_page_is_bounded (rows page : List String) (completed : Bool) (maxResults : Nat)
    (published : finalPage rows completed maxResults = some page) : page.length ≤ 100 := by
  cases completed <;> simp [finalPage] at published
  subst page
  simp <;> omega

/-- A local profile can fill an absent primary author only for the same ID.
Validation of the profile itself takes place before it enters this model. -/
def resolveAuthor (authorId : String) (primary cached : Option String) : Option String :=
  if primary = some authorId then primary
  else if cached = some authorId then cached
  else none

theorem resolved_profile_matches_author (authorId profile : String) (primary cached : Option String)
    (resolved : resolveAuthor authorId primary cached = some profile) : profile = authorId := by
  unfold resolveAuthor at resolved
  split at resolved <;> simp_all

/-- The store accepts only primary observations for authors of retained posts.
An incomplete aggregate publishes no author delta. -/
def authorDelta (retainedAuthors primaryAuthors : List String) (completed : Bool) : List String :=
  if completed then primaryAuthors.filter (fun id => retainedAuthors.contains id) else []

theorem incomplete_aggregate_has_no_author_delta (retainedAuthors primaryAuthors : List String) :
    authorDelta retainedAuthors primaryAuthors false = [] := rfl

theorem published_author_delta_has_primary_provenance (retainedAuthors primaryAuthors : List String)
    (completed : Bool) (id : String)
    (published : id ∈ authorDelta retainedAuthors primaryAuthors completed) :
    completed = true ∧ id ∈ primaryAuthors ∧ id ∈ retainedAuthors := by
  cases completed <;> simp_all [authorDelta]

#guard plannedRequests "7" ["11", "12"] 1 == [.accountMe, .following "7", .tweets "11"]
#guard finalPage [] true 50 == some []

end NokoSpec.Plugins.SocialWebApple.XFollowingTimeline
