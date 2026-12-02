import Oracle.Codec.Combinators
import Oracle.Entry
namespace Oracle.Groups.PluginsGP.GoogleOAuthScope
open Lean Oracle NokoSpec.Plugins.Google.GoogleOAuthScope
def googleProductCodec : Codec.ObjectCodec GoogleProduct := Codec.variant
  (fun x => (match x with | .calendar => "calendar" | .gmail => "gmail" | .docs => "docs" | .sheets => "sheets" | .drive => "drive" | .analytics => "analytics" | .marketing => "marketing" | .ocr => "ocr" | .service => "service" | .youtube => "youtube", Json.mkObj []))
  [⟨"calendar", [], fun _ => pure .calendar⟩, ⟨"gmail", [], fun _ => pure .gmail⟩, ⟨"docs", [], fun _ => pure .docs⟩, ⟨"sheets", [], fun _ => pure .sheets⟩, ⟨"drive", [], fun _ => pure .drive⟩, ⟨"analytics", [], fun _ => pure .analytics⟩, ⟨"marketing", [], fun _ => pure .marketing⟩, ⟨"ocr", [], fun _ => pure .ocr⟩, ⟨"service", [], fun _ => pure .service⟩, ⟨"youtube", [], fun _ => pure .youtube⟩]
instance : OracleEncode GoogleProduct := ⟨googleProductCodec.encode⟩
instance : OracleDecode GoogleProduct := ⟨googleProductCodec.decode⟩
instance : NotOption GoogleProduct := ⟨True.intro⟩
def googleRoleCodec : Codec.ObjectCodec GoogleRole := Codec.variant
  (fun x => (match x with | .reader => "reader" | .draft => "draft" | .sender => "sender" | .threads => "threads" | .messageBox => "messageBox" | .writer => "writer" | .deleter => "deleter" | .admin => "admin" | .auth => "auth", Json.mkObj []))
  [⟨"reader", [], fun _ => pure .reader⟩, ⟨"draft", [], fun _ => pure .draft⟩, ⟨"sender", [], fun _ => pure .sender⟩, ⟨"threads", [], fun _ => pure .threads⟩, ⟨"messageBox", [], fun _ => pure .messageBox⟩, ⟨"writer", [], fun _ => pure .writer⟩, ⟨"deleter", [], fun _ => pure .deleter⟩, ⟨"admin", [], fun _ => pure .admin⟩, ⟨"auth", [], fun _ => pure .auth⟩]
instance : OracleEncode GoogleRole := ⟨googleRoleCodec.encode⟩
instance : OracleDecode GoogleRole := ⟨googleRoleCodec.decode⟩
instance : NotOption GoogleRole := ⟨True.intro⟩
def marketingSubProductCodec : Codec.ObjectCodec MarketingSubProduct := Codec.variant
  (fun x => (match x with | .googleAds => "googleAds" | .adsense => "adsense" | .admob => "admob" | .analyticsData => "analyticsData" | .searchConsole => "searchConsole", Json.mkObj []))
  [⟨"googleAds", [], fun _ => pure .googleAds⟩, ⟨"adsense", [], fun _ => pure .adsense⟩, ⟨"admob", [], fun _ => pure .admob⟩, ⟨"analyticsData", [], fun _ => pure .analyticsData⟩, ⟨"searchConsole", [], fun _ => pure .searchConsole⟩]
instance : OracleEncode MarketingSubProduct := ⟨marketingSubProductCodec.encode⟩
instance : OracleDecode MarketingSubProduct := ⟨marketingSubProductCodec.decode⟩
instance : NotOption MarketingSubProduct := ⟨True.intro⟩
def oAuthScopeCodec : Codec.ObjectCodec OAuthScope := Codec.variant
  (fun x => (match x with | .calendarEventsReadonly => "calendarEventsReadonly" | .calendarEvents => "calendarEvents" | .calendarListReadonly => "calendarListReadonly" | .calendarFreebusy => "calendarFreebusy" | .gmailReadonly => "gmailReadonly" | .gmailCompose => "gmailCompose" | .gmailSend => "gmailSend" | .gmailModify => "gmailModify" | .gmailInsert => "gmailInsert" | .gmailFull => "gmailFull" | .documentsReadonly => "documentsReadonly" | .documents => "documents" | .spreadsheetsReadonly => "spreadsheetsReadonly" | .spreadsheets => "spreadsheets" | .driveReadonly => "driveReadonly" | .driveFile => "driveFile" | .analyticsReadonly => "analyticsReadonly" | .tagmanagerReadonly => "tagmanagerReadonly" | .analytics => "analytics" | .analyticsEdit => "analyticsEdit" | .analyticsManageUsers => "analyticsManageUsers" | .analyticsManageUsersReadonly => "analyticsManageUsersReadonly" | .tagmanagerEditContainers => "tagmanagerEditContainers" | .tagmanagerEditContainerVersions => "tagmanagerEditContainerVersions" | .tagmanagerPublish => "tagmanagerPublish" | .tagmanagerDeleteContainers => "tagmanagerDeleteContainers" | .tagmanagerManageAccounts => "tagmanagerManageAccounts" | .tagmanagerManageUsers => "tagmanagerManageUsers" | .adwords => "adwords" | .adsenseReadonly => "adsenseReadonly" | .admobReadonly => "admobReadonly" | .admobReport => "admobReport" | .admobMonetization => "admobMonetization" | .webmastersReadonly => "webmastersReadonly" | .cloudPlatform => "cloudPlatform" | .youtubeReadonly => "youtubeReadonly" | .youtubeForceSsl => "youtubeForceSsl", Json.mkObj []))
  [⟨"calendarEventsReadonly", [], fun _ => pure .calendarEventsReadonly⟩, ⟨"calendarEvents", [], fun _ => pure .calendarEvents⟩, ⟨"calendarListReadonly", [], fun _ => pure .calendarListReadonly⟩, ⟨"calendarFreebusy", [], fun _ => pure .calendarFreebusy⟩, ⟨"gmailReadonly", [], fun _ => pure .gmailReadonly⟩, ⟨"gmailCompose", [], fun _ => pure .gmailCompose⟩, ⟨"gmailSend", [], fun _ => pure .gmailSend⟩, ⟨"gmailModify", [], fun _ => pure .gmailModify⟩, ⟨"gmailInsert", [], fun _ => pure .gmailInsert⟩, ⟨"gmailFull", [], fun _ => pure .gmailFull⟩, ⟨"documentsReadonly", [], fun _ => pure .documentsReadonly⟩, ⟨"documents", [], fun _ => pure .documents⟩, ⟨"spreadsheetsReadonly", [], fun _ => pure .spreadsheetsReadonly⟩, ⟨"spreadsheets", [], fun _ => pure .spreadsheets⟩, ⟨"driveReadonly", [], fun _ => pure .driveReadonly⟩, ⟨"driveFile", [], fun _ => pure .driveFile⟩, ⟨"analyticsReadonly", [], fun _ => pure .analyticsReadonly⟩, ⟨"tagmanagerReadonly", [], fun _ => pure .tagmanagerReadonly⟩, ⟨"analytics", [], fun _ => pure .analytics⟩, ⟨"analyticsEdit", [], fun _ => pure .analyticsEdit⟩, ⟨"analyticsManageUsers", [], fun _ => pure .analyticsManageUsers⟩, ⟨"analyticsManageUsersReadonly", [], fun _ => pure .analyticsManageUsersReadonly⟩, ⟨"tagmanagerEditContainers", [], fun _ => pure .tagmanagerEditContainers⟩, ⟨"tagmanagerEditContainerVersions", [], fun _ => pure .tagmanagerEditContainerVersions⟩, ⟨"tagmanagerPublish", [], fun _ => pure .tagmanagerPublish⟩, ⟨"tagmanagerDeleteContainers", [], fun _ => pure .tagmanagerDeleteContainers⟩, ⟨"tagmanagerManageAccounts", [], fun _ => pure .tagmanagerManageAccounts⟩, ⟨"tagmanagerManageUsers", [], fun _ => pure .tagmanagerManageUsers⟩, ⟨"adwords", [], fun _ => pure .adwords⟩, ⟨"adsenseReadonly", [], fun _ => pure .adsenseReadonly⟩, ⟨"admobReadonly", [], fun _ => pure .admobReadonly⟩, ⟨"admobReport", [], fun _ => pure .admobReport⟩, ⟨"admobMonetization", [], fun _ => pure .admobMonetization⟩, ⟨"webmastersReadonly", [], fun _ => pure .webmastersReadonly⟩, ⟨"cloudPlatform", [], fun _ => pure .cloudPlatform⟩, ⟨"youtubeReadonly", [], fun _ => pure .youtubeReadonly⟩, ⟨"youtubeForceSsl", [], fun _ => pure .youtubeForceSsl⟩]
instance : OracleEncode OAuthScope := ⟨oAuthScopeCodec.encode⟩
instance : OracleDecode OAuthScope := ⟨oAuthScopeCodec.decode⟩
instance : NotOption OAuthScope := ⟨True.intro⟩
def externalSourceCodec : Codec.ObjectCodec ExternalSource := Codec.variant
  (fun x => (match x with | .accessToken => "accessToken" | .tokenStoreJson => "tokenStoreJson" | .tokenStorePath => "tokenStorePath" | .serviceAccountJson => "serviceAccountJson" | .serviceAccountPath => "serviceAccountPath", Json.mkObj []))
  [⟨"accessToken", [], fun _ => pure .accessToken⟩, ⟨"tokenStoreJson", [], fun _ => pure .tokenStoreJson⟩, ⟨"tokenStorePath", [], fun _ => pure .tokenStorePath⟩, ⟨"serviceAccountJson", [], fun _ => pure .serviceAccountJson⟩, ⟨"serviceAccountPath", [], fun _ => pure .serviceAccountPath⟩]
instance : OracleEncode ExternalSource := ⟨externalSourceCodec.encode⟩
instance : OracleDecode ExternalSource := ⟨externalSourceCodec.decode⟩
instance : NotOption ExternalSource := ⟨True.intro⟩
def credErrCodec : Codec.ObjectCodec CredErr := Codec.variant
  (fun x => (match x with | .conflictingSources => "conflictingSources", Json.mkObj []))
  [⟨"conflictingSources", [], fun _ => pure .conflictingSources⟩]
instance : OracleEncode CredErr := ⟨credErrCodec.encode⟩
instance : OracleDecode CredErr := ⟨credErrCodec.decode⟩
instance : NotOption CredErr := ⟨True.intro⟩
def sourceCodec : Codec.ObjectCodec NokoSpec.Common.GoogleTokenSource.Source := Codec.variant
  (fun x => (match x with | .explicit => "explicit" | .stored => "stored" | .legacy => "legacy" | .none => "none", Json.mkObj []))
  [⟨"explicit", [], fun _ => pure .explicit⟩, ⟨"stored", [], fun _ => pure .stored⟩, ⟨"legacy", [], fun _ => pure .legacy⟩, ⟨"none", [], fun _ => pure .none⟩]
instance : OracleEncode NokoSpec.Common.GoogleTokenSource.Source := ⟨sourceCodec.encode⟩
instance : OracleDecode NokoSpec.Common.GoogleTokenSource.Source := ⟨sourceCodec.decode⟩
instance : NotOption NokoSpec.Common.GoogleTokenSource.Source := ⟨True.intro⟩
def envGroupCodec : Codec.ObjectCodec EnvGroup := Codec.struct
  [⟨"accessToken", fun x => OracleEncode.encode x.accessToken⟩, ⟨"tokenStoreJson", fun x => OracleEncode.encode x.tokenStoreJson⟩, ⟨"tokenStorePath", fun x => OracleEncode.encode x.tokenStorePath⟩, ⟨"serviceAccountJson", fun x => OracleEncode.encode x.serviceAccountJson⟩, ⟨"serviceAccountPath", fun x => OracleEncode.encode x.serviceAccountPath⟩]
  (fun j => do return ⟨← OracleDecode.decode (← j.getObjVal? "accessToken"), ← OracleDecode.decode (← j.getObjVal? "tokenStoreJson"), ← OracleDecode.decode (← j.getObjVal? "tokenStorePath"), ← OracleDecode.decode (← j.getObjVal? "serviceAccountJson"), ← OracleDecode.decode (← j.getObjVal? "serviceAccountPath")⟩)
instance : OracleEncode EnvGroup := ⟨envGroupCodec.encode⟩
instance : OracleDecode EnvGroup := ⟨envGroupCodec.decode⟩
def bootstrapCodec : Codec.ObjectCodec BootstrapOutcome := Codec.variant
  (fun x => match x with
    | .ok => ("ok", Json.mkObj [])
    | .authRequired r => ("authRequired", Json.mkObj [("automaticRetry", toJson r)])
    | .confirmRequired => ("confirmRequired", Json.mkObj [])
    | .otherError => ("otherError", Json.mkObj []))
  [⟨"ok", [], fun _ => pure .ok⟩, ⟨"authRequired", ["automaticRetry"], fun j => return .authRequired (← j.getObjValAs? Bool "automaticRetry")⟩, ⟨"confirmRequired", [], fun _ => pure .confirmRequired⟩, ⟨"otherError", [], fun _ => pure .otherError⟩]
instance : OracleEncode BootstrapOutcome := ⟨bootstrapCodec.encode⟩
instance : OracleDecode BootstrapOutcome := ⟨bootstrapCodec.decode⟩
end Oracle.Groups.PluginsGP.GoogleOAuthScope
