import Oracle.Groups.PluginsGP.Codecs.MarketingServicePolicy
import NokoSpec.Plugins.Google.MarketingOps
namespace Oracle.Groups.PluginsGP.MarketingOps
open Lean Oracle NokoSpec.Plugins.Google.MarketingOps

def productCodec : Codec.ObjectCodec Product := Codec.variant
  (fun x => (match x with | .googleAds => "googleAds" | .adSense => "adSense" | .adMob => "adMob" | .analyticsData => "analyticsData" | .searchConsole => "searchConsole", Json.mkObj []))
  [⟨"googleAds", [], fun _ => pure .googleAds⟩, ⟨"adSense", [], fun _ => pure .adSense⟩, ⟨"adMob", [], fun _ => pure .adMob⟩, ⟨"analyticsData", [], fun _ => pure .analyticsData⟩, ⟨"searchConsole", [], fun _ => pure .searchConsole⟩]
instance : OracleEncode Product := ⟨productCodec.encode⟩
instance : OracleDecode Product := ⟨productCodec.decode⟩
instance : NotOption Product := ⟨True.intro⟩
def readOpCodec : Codec.ObjectCodec ReadOp := Codec.variant
  (fun x => (match x with | .adsGet => "adsGet" | .adsSearch => "adsSearch" | .adsKeywordIdeas => "adsKeywordIdeas" | .adSenseGet => "adSenseGet" | .adMobGet => "adMobGet" | .adMobReport => "adMobReport" | .analyticsGet => "analyticsGet" | .analyticsReport => "analyticsReport" | .searchConsoleGet => "searchConsoleGet" | .searchConsoleQuery => "searchConsoleQuery", Json.mkObj []))
  [⟨"adsGet", [], fun _ => pure .adsGet⟩, ⟨"adsSearch", [], fun _ => pure .adsSearch⟩, ⟨"adsKeywordIdeas", [], fun _ => pure .adsKeywordIdeas⟩, ⟨"adSenseGet", [], fun _ => pure .adSenseGet⟩, ⟨"adMobGet", [], fun _ => pure .adMobGet⟩, ⟨"adMobReport", [], fun _ => pure .adMobReport⟩, ⟨"analyticsGet", [], fun _ => pure .analyticsGet⟩, ⟨"analyticsReport", [], fun _ => pure .analyticsReport⟩, ⟨"searchConsoleGet", [], fun _ => pure .searchConsoleGet⟩, ⟨"searchConsoleQuery", [], fun _ => pure .searchConsoleQuery⟩]
instance : OracleEncode ReadOp := ⟨readOpCodec.encode⟩
instance : OracleDecode ReadOp := ⟨readOpCodec.decode⟩
instance : NotOption ReadOp := ⟨True.intro⟩
end Oracle.Groups.PluginsGP.MarketingOps
