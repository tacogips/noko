import NokoSpec.Common.GoogleTokenSource
import NokoSpec.Common.ListLemmas

namespace NokoSpec.Plugins.Google.GoogleOAuthScope

inductive GoogleProduct where
  | calendar | gmail | docs | sheets | drive | analytics | marketing | ocr | service | youtube
  deriving Repr, DecidableEq, BEq
inductive GoogleRole where
  | reader | draft | sender | threads | messageBox | writer | deleter | admin | auth
  deriving Repr, DecidableEq, BEq
inductive MarketingSubProduct where
  | googleAds | adsense | admob | analyticsData | searchConsole
  deriving Repr, DecidableEq, BEq
inductive OAuthScope where
  | calendarEventsReadonly | calendarEvents | calendarListReadonly | calendarFreebusy
  | gmailReadonly | gmailCompose | gmailSend | gmailModify | gmailInsert | gmailFull
  | documentsReadonly | documents | spreadsheetsReadonly | spreadsheets | driveReadonly | driveFile
  | analyticsReadonly | tagmanagerReadonly | analytics | analyticsEdit | analyticsManageUsers
  | analyticsManageUsersReadonly | tagmanagerEditContainers | tagmanagerEditContainerVersions
  | tagmanagerPublish | tagmanagerDeleteContainers | tagmanagerManageAccounts | tagmanagerManageUsers
  | adwords | adsenseReadonly | admobReadonly | admobReport | admobMonetization
  | webmastersReadonly | cloudPlatform | youtubeReadonly | youtubeForceSsl
  deriving Repr, DecidableEq, BEq

def isWriteScope : OAuthScope → Bool
  | .calendarEventsReadonly | .calendarListReadonly | .calendarFreebusy | .gmailReadonly
  | .documentsReadonly | .spreadsheetsReadonly | .driveReadonly | .analyticsReadonly
  | .tagmanagerReadonly | .analyticsManageUsersReadonly | .adsenseReadonly | .admobReadonly
  | .admobReport | .webmastersReadonly | .youtubeReadonly => false
  | _ => true

/-- Exact scope matrix (`noko-google-auth::product::scopes_for`). Every valid
pair is listed; an unlisted product/role pair gets no scopes (fail closed). -/
def requiredScopes (p : GoogleProduct) (r : GoogleRole) (sub : Option MarketingSubProduct) : Option (List OAuthScope) :=
  match p, r, sub with
  | .marketing, .reader, some .googleAds | .marketing, .writer, some .googleAds
  | .marketing, .deleter, some .googleAds | .marketing, .admin, some .googleAds => some [.adwords]
  | .marketing, .reader, some .adsense => some [.adsenseReadonly]
  | .marketing, .reader, some .admob => some [.admobReadonly, .admobReport]
  | .marketing, .writer, some .admob => some [.admobMonetization]
  | .marketing, .reader, some .analyticsData => some [.analyticsReadonly]
  | .marketing, .reader, some .searchConsole => some [.webmastersReadonly]
  | .calendar, .reader, none => some [.calendarEventsReadonly, .calendarListReadonly, .calendarFreebusy]
  | .calendar, .writer, none => some [.calendarEvents, .calendarListReadonly, .calendarFreebusy]
  | .gmail, .reader, none => some [.gmailReadonly]
  | .gmail, .draft, none => some [.gmailReadonly, .gmailCompose]
  | .gmail, .sender, none => some [.gmailReadonly, .gmailCompose, .gmailSend]
  | .gmail, .threads, none => some [.gmailReadonly, .gmailModify, .gmailInsert]
  | .gmail, .messageBox, none => some [.gmailFull]
  | .docs, .reader, none => some [.documentsReadonly]
  | .docs, .writer, none => some [.documents]
  | .sheets, .reader, none => some [.spreadsheetsReadonly]
  | .sheets, .writer, none => some [.spreadsheets]
  | .drive, .reader, none => some [.driveReadonly]
  | .drive, .writer, none => some [.driveFile]
  | .analytics, .reader, none => some [.analyticsReadonly, .tagmanagerReadonly]
  | .analytics, .writer, none =>
      some [.analytics, .analyticsEdit, .tagmanagerEditContainers, .tagmanagerEditContainerVersions, .tagmanagerPublish]
  | .analytics, .admin, none => some [.analytics, .analyticsEdit, .analyticsReadonly, .analyticsManageUsers,
        .analyticsManageUsersReadonly, .tagmanagerReadonly, .tagmanagerEditContainers,
        .tagmanagerEditContainerVersions, .tagmanagerPublish, .tagmanagerDeleteContainers,
        .tagmanagerManageAccounts, .tagmanagerManageUsers]
  | .ocr, .reader, none | .ocr, .writer, none | .ocr, .deleter, none => some [.cloudPlatform]
  | .service, .reader, none | .service, .writer, none | .service, .deleter, none
  | .service, .admin, none | .service, .auth, none => some [.cloudPlatform]
  | .youtube, .reader, none => some [.youtubeReadonly]
  | .youtube, .writer, none => some [.youtubeForceSsl]
  | _, _, _ => none

inductive ExternalSource where
  | accessToken | tokenStoreJson | tokenStorePath | serviceAccountJson | serviceAccountPath
  deriving Repr, DecidableEq, BEq
inductive CredErr where | conflictingSources deriving Repr, DecidableEq, BEq
structure EnvGroup where
  accessToken : Bool := false
  tokenStoreJson : Bool := false
  tokenStorePath : Bool := false
  serviceAccountJson : Bool := false
  serviceAccountPath : Bool := false
  deriving Repr, DecidableEq, BEq

def EnvGroup.activeCount (g : EnvGroup) : Nat :=
  (if g.accessToken then 1 else 0) + (if g.tokenStoreJson then 1 else 0) +
  (if g.tokenStorePath then 1 else 0) + (if g.serviceAccountJson then 1 else 0) +
  (if g.serviceAccountPath then 1 else 0)

def selectFromGroup (g : EnvGroup) : Except CredErr (Option ExternalSource) :=
  if g.activeCount ≥ 2 then .error .conflictingSources
  else if g.accessToken then .ok (some .accessToken)
  else if g.tokenStoreJson then .ok (some .tokenStoreJson)
  else if g.tokenStorePath then .ok (some .tokenStorePath)
  else if g.serviceAccountJson then .ok (some .serviceAccountJson)
  else if g.serviceAccountPath then .ok (some .serviceAccountPath)
  else .ok none

def selectExternal (profileGroup productGroup : EnvGroup) : Except CredErr (Option ExternalSource) :=
  if profileGroup.activeCount > 0 then selectFromGroup profileGroup else selectFromGroup productGroup

def resolveTokenSource (hasExternal stored legacy revoked : Bool) : Common.GoogleTokenSource.Source :=
  Common.GoogleTokenSource.select hasExternal stored legacy revoked

def tokenRefreshDue := Common.GoogleTokenSource.refreshDue

def profilesUnique (normalize : String → String) (ids : List String) : Bool :=
  (Common.ListLemmas.dedup (ids.map normalize)).length == ids.length

inductive BootstrapOutcome where
  | ok | authRequired (automaticRetry : Bool) | confirmRequired | otherError
  deriving Repr, DecidableEq, BEq

def revokeDecision (confirm : Bool) : BootstrapOutcome := if confirm then .ok else .confirmRequired
def invalidRaptDecision (oauthError oauthErrorSubtype : String) : BootstrapOutcome :=
  if oauthError == "invalid_grant" && oauthErrorSubtype == "invalid_rapt" then .authRequired false else .otherError

theorem reader_scopes_no_write (p : GoogleProduct)
    (h : p ∈ [GoogleProduct.gmail, .docs, .sheets, .drive, .calendar, .analytics, .youtube]) :
    ∃ scopes, requiredScopes p .reader none = some scopes ∧ ∀ sc ∈ scopes, isWriteScope sc = false := by
  cases p <;> simp_all [requiredScopes, isWriteScope]

theorem non_marketing_rejects_sub (p : GoogleProduct) (r : GoogleRole) (s : MarketingSubProduct)
    (h : p ≠ .marketing) : requiredScopes p r (some s) = none := by
  cases p <;> cases r <;> simp_all [requiredScopes]

theorem marketing_readonly_subs_reject_non_reader (s : MarketingSubProduct) (r : GoogleRole)
    (hs : s ∈ [MarketingSubProduct.adsense, .analyticsData, .searchConsole]) (hr : r ≠ .reader) :
    requiredScopes .marketing r (some s) = none := by
  cases s <;> cases r <;> simp_all [requiredScopes]

theorem admob_rejects_deleter_admin :
    requiredScopes .marketing .deleter (some .admob) = none ∧
    requiredScopes .marketing .admin (some .admob) = none := by decide

theorem conflicting_group_errors (g : EnvGroup) (h : g.activeCount ≥ 2) :
    ∃ e, selectFromGroup g = .error e := by
  exact ⟨.conflictingSources, by simp [selectFromGroup, h]⟩

theorem profile_group_shadows_product (p g : EnvGroup) (h : p.activeCount > 0) :
    selectExternal p g = selectFromGroup p := by simp [selectExternal, h]

theorem revoked_legacy_never_selected (a b c : Bool) :
    resolveTokenSource a b c true ≠ .legacy := Common.GoogleTokenSource.revoked_excluded a b c

theorem expired_token_refresh_due (now expiresAt margin : Nat) (h : expiresAt ≤ now) :
    tokenRefreshDue now expiresAt margin = true := by
  simp [tokenRefreshDue, Common.GoogleTokenSource.refreshDue, Nat.le_trans h (Nat.le_add_right now margin)]

theorem dup_sub_nodup (xs : List String) : List.Sublist xs.eraseDups xs ∧ xs.eraseDups.Nodup := by
  induction xs using (measure List.length).wf.induction with
  | h xs ih =>
    cases xs with
    | nil => simp
    | cons x xs =>
      rw [List.eraseDups_cons]
      have hlen : (xs.filter fun b => !b == x).length < (x :: xs).length := by
        simp only [List.length_cons, Nat.lt_succ_iff]
        exact List.length_filter_le _ _
      obtain ⟨hs, hn⟩ := ih _ hlen
      constructor
      · exact List.Sublist.cons_cons x (hs.trans List.filter_sublist)
      · apply List.nodup_cons.mpr
        refine ⟨?_, hn⟩
        intro hm
        have he := List.mem_filter.mp (List.mem_eraseDups.mp hm)
        simp at he


theorem profilesUnique_rejects_collision (normalize : String → String) (ids : List String)
    (h : ¬ (ids.map normalize).Nodup) : profilesUnique normalize ids = false := by
  simp only [profilesUnique, Common.ListLemmas.dedup, beq_eq_false_iff_ne]
  intro he
  obtain ⟨hs, hn⟩ := dup_sub_nodup (ids.map normalize)
  exact h ((hs.eq_of_length (by simpa using he)) ▸ hn)

theorem revoke_requires_confirm : revokeDecision false = .confirmRequired := by rfl
theorem invalid_rapt_auth_required_no_retry :
    invalidRaptDecision "invalid_grant" "invalid_rapt" = .authRequired false := by rfl

#guard (requiredScopes .gmail .reader none).map (fun s => s.any isWriteScope) == some false
#guard requiredScopes .gmail .reader (some .adsense) == none
#guard requiredScopes .marketing .writer (some .adsense) == none
#guard requiredScopes .marketing .admin (some .admob) == none
#guard match selectFromGroup { accessToken := true, tokenStoreJson := true } with
  | .error .conflictingSources => true
  | _ => false
#guard invalidRaptDecision "invalid_grant" "invalid_rapt" == .authRequired false

end NokoSpec.Plugins.Google.GoogleOAuthScope
