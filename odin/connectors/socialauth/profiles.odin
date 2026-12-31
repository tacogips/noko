package connector_socialauth

@(private)
G :: "https://www.googleapis.com/auth/"
@(private)
ADWORDS :: G + "adwords"
@(private)
GA_READ :: G + "analytics.readonly " + G + "tagmanager.readonly"
@(private)
GA_WRITE :: G + "analytics " + G + "analytics.edit " + G + "tagmanager.edit.containers " +
            G + "tagmanager.edit.containerversions " + G + "tagmanager.publish"
@(private)
GA_ADMIN :: G + "analytics " + G + "analytics.edit " + G + "analytics.manage.users " +
            G + "analytics.manage.users.readonly " + G + "analytics.readonly " +
            G + "tagmanager.delete.containers " + G + "tagmanager.edit.containers " +
            G + "tagmanager.edit.containerversions " + G + "tagmanager.manage.accounts " +
            G + "tagmanager.manage.users " + G + "tagmanager.publish " + G + "tagmanager.readonly"

profile_info :: proc "contextless" (profile: Profile) -> Profile_Info {
	switch profile {
	case .Invalid: return {}
	case .YouTube_Reader: return {.YouTube, "google", "youtube:reader", G + "youtube.readonly"}
	case .YouTube_Writer: return {.YouTube, "google", "youtube:writer", G + "youtube.force-ssl"}
	case .Ads_Reader: return {.Google_Marketing, "google", "google-marketing:google-ads:reader", ADWORDS}
	case .Ads_Writer: return {.Google_Marketing, "google", "google-marketing:google-ads:writer", ADWORDS}
	case .Ads_Deleter: return {.Google_Marketing, "google", "google-marketing:google-ads:deleter", ADWORDS}
	case .Ads_Admin: return {.Google_Marketing, "google", "google-marketing:google-ads:admin", ADWORDS}
	case .AdSense_Reader: return {.Google_Marketing, "google", "google-marketing:adsense:reader", G + "adsense.readonly"}
	case .AdMob_Reader: return {.Google_Marketing, "google", "google-marketing:admob:reader", G + "admob.readonly " + G + "admob.report"}
	case .AdMob_Writer: return {.Google_Marketing, "google", "google-marketing:admob:writer", G + "admob.monetization"}
	case .Analytics_Data_Reader: return {.Google_Marketing, "google", "google-marketing:analytics-data:reader", G + "analytics.readonly"}
	case .Search_Console_Reader: return {.Google_Marketing, "google", "google-marketing:search-console:reader", G + "webmasters.readonly"}
	case .Analytics_Reader: return {.Google_Analytics, "google", "google-analytics:reader", GA_READ}
	case .Analytics_Writer: return {.Google_Analytics, "google", "google-analytics:writer", GA_WRITE}
	case .Analytics_Admin: return {.Google_Analytics, "google", "google-analytics:admin", GA_ADMIN}
	case .X_Reader: return {.X, "x", "x:reader", ""}
	case .X_Writer: return {.X, "x", "x:writer", ""}
	case .X_App: return {.X, "x", "x:app", ""}
	case .Threads_Reader: return {.Threads, "thread", "thread:reader", ""}
	case .Threads_Writer: return {.Threads, "thread", "thread:writer", ""}
	case .Threads_App: return {.Threads, "thread", "thread:app", ""}
	case .Threads_Webhook: return {.Threads, "thread", "thread:webhook", ""}
	case .Instagram_Facebook_Reader: return {.Instagram, "instagram", "instagram:facebook:reader", ""}
	case .Instagram_Facebook_Writer: return {.Instagram, "instagram", "instagram:facebook:writer", ""}
	case .Instagram_Reader: return {.Instagram, "instagram", "instagram:reader", ""}
	case .Instagram_Writer: return {.Instagram, "instagram", "instagram:writer", ""}
	case .Instagram_OEmbed: return {.Instagram, "instagram", "instagram:oembed", ""}
	case .Instagram_Webhook: return {.Instagram, "instagram", "instagram:webhook", ""}
	case .TikTok_Reader: return {.TikTok_Business, "tiktok-business", "tiktok-business:reader", ""}
	case .TikTok_Writer: return {.TikTok_Business, "tiktok-business", "tiktok-business:writer", ""}
	case .Meta_Reader: return {.Meta_Marketing, "meta-marketing", "meta-marketing:reader", ""}
	case .Meta_Writer: return {.Meta_Marketing, "meta-marketing", "meta-marketing:writer", ""}
	case .Meta_Deleter: return {.Meta_Marketing, "meta-marketing", "meta-marketing:deleter", ""}
	}
	return {}
}

origin_text :: proc "contextless" (origin: Origin) -> string {
	switch origin {
	case .Invalid: return ""
	case .X: return "https://api.x.com"
	case .Twitter: return "https://api.twitter.com"
	case .YouTube: return "https://www.googleapis.com"
	case .Threads: return "https://graph.threads.com"
	case .Instagram: return "https://graph.instagram.com"
	case .Facebook: return "https://graph.facebook.com"
	case .TikTok: return "https://business-api.tiktok.com"
	case .Google_Ads: return "https://googleads.googleapis.com"
	case .AdSense: return "https://adsense.googleapis.com"
	case .AdMob: return "https://admob.googleapis.com"
	case .Analytics_Data: return "https://analyticsdata.googleapis.com"
	case .Search_Console: return "https://www.googleapis.com"
	case .Analytics_Admin: return "https://analyticsadmin.googleapis.com"
	case .Tag_Manager: return "https://tagmanager.googleapis.com"
	}
	return ""
}
