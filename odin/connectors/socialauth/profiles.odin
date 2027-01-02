package connector_socialauth

import auth "../auth"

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
	case .YouTube_Reader: return {.YouTube, "google", auth.social_google_subject(u8(profile)), G + "youtube.readonly"}
	case .YouTube_Writer: return {.YouTube, "google", auth.social_google_subject(u8(profile)), G + "youtube.force-ssl"}
	case .Ads_Reader: return {.Google_Marketing, "google", auth.social_google_subject(u8(profile)), ADWORDS}
	case .Ads_Writer: return {.Google_Marketing, "google", auth.social_google_subject(u8(profile)), ADWORDS}
	case .Ads_Deleter: return {.Google_Marketing, "google", auth.social_google_subject(u8(profile)), ADWORDS}
	case .Ads_Admin: return {.Google_Marketing, "google", auth.social_google_subject(u8(profile)), ADWORDS}
	case .AdSense_Reader: return {.Google_Marketing, "google", auth.social_google_subject(u8(profile)), G + "adsense.readonly"}
	case .AdMob_Reader: return {.Google_Marketing, "google", auth.social_google_subject(u8(profile)), G + "admob.readonly " + G + "admob.report"}
	case .AdMob_Writer: return {.Google_Marketing, "google", auth.social_google_subject(u8(profile)), G + "admob.monetization"}
	case .Analytics_Data_Reader: return {.Google_Marketing, "google", auth.social_google_subject(u8(profile)), G + "analytics.readonly"}
	case .Search_Console_Reader: return {.Google_Marketing, "google", auth.social_google_subject(u8(profile)), G + "webmasters.readonly"}
	case .Analytics_Reader: return {.Google_Analytics, "google", auth.social_google_subject(u8(profile)), GA_READ}
	case .Analytics_Writer: return {.Google_Analytics, "google", auth.social_google_subject(u8(profile)), GA_WRITE}
	case .Analytics_Admin: return {.Google_Analytics, "google", auth.social_google_subject(u8(profile)), GA_ADMIN}
	case .X_Reader: return {.X, "x", "x:reader", ""}
	case .X_Writer: return {.X, "x", "x:writer", ""}
	case .X_App: return {.X, "x", "x:app", ""}
	case .Threads_Reader: return {.Threads, "thread", "thread:reader", "threads_basic threads_keyword_search threads_location_tagging threads_manage_insights threads_manage_mentions threads_manage_replies threads_profile_discovery threads_read_replies"}
	case .Threads_Writer: return {.Threads, "thread", "thread:writer", "threads_basic threads_content_publish threads_delete threads_location_tagging threads_manage_replies threads_share_to_instagram"}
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
	case .Instagram_Upload: return "https://rupload.facebook.com"
	case .X_Legacy_Upload: return "https://upload.twitter.com"
	}
	return ""
}

profile_audience :: proc "contextless" (profile: Profile, origin: Origin, kind: Credential_Kind) -> bool {
	switch profile {
	case .Invalid: return false
	case .YouTube_Reader, .YouTube_Writer: return origin == .YouTube && kind == .Bearer
	case .Ads_Reader, .Ads_Writer, .Ads_Deleter, .Ads_Admin:
		return origin == .Google_Ads && (kind == .Bearer || kind == .App_Secret)
	case .AdSense_Reader: return origin == .AdSense && kind == .Bearer
	case .AdMob_Reader, .AdMob_Writer: return origin == .AdMob && kind == .Bearer
	case .Analytics_Data_Reader: return origin == .Analytics_Data && kind == .Bearer
	case .Search_Console_Reader: return origin == .Search_Console && kind == .Bearer
	case .Analytics_Reader, .Analytics_Writer, .Analytics_Admin:
		return (origin == .Analytics_Data || origin == .Analytics_Admin || origin == .Tag_Manager) && kind == .Bearer
	case .X_Reader, .X_Writer:
		if origin == .X_Legacy_Upload {return kind == .OAuth1}
		return (origin == .X || origin == .Twitter) && (kind == .Bearer || kind == .OAuth1 || kind == .Signing_Secret)
	case .X_App:
		return (origin == .X || origin == .Twitter) && (kind == .Application || kind == .App_Secret || kind == .Signing_Secret)
	case .Threads_Reader, .Threads_Writer: return origin == .Threads && kind == .Bearer
	case .Threads_App: return origin == .Threads && (kind == .Application || kind == .App_Secret)
	case .Threads_Webhook: return origin == .Threads && kind == .Webhook_Secret
	case .Instagram_Reader: return origin == .Instagram && kind == .Bearer
	case .Instagram_Writer: return (origin == .Instagram || origin == .Instagram_Upload) && kind == .Bearer
	case .Instagram_Facebook_Reader: return origin == .Facebook && kind == .Bearer
	case .Instagram_Facebook_Writer: return (origin == .Facebook || origin == .Instagram_Upload) && kind == .Bearer
	case .Instagram_OEmbed: return origin == .Facebook && kind == .Application
	case .Instagram_Webhook: return (origin == .Instagram || origin == .Facebook) && kind == .Webhook_Secret
	case .TikTok_Reader, .TikTok_Writer: return origin == .TikTok && (kind == .Bearer || kind == .App_Secret)
	case .Meta_Reader, .Meta_Writer, .Meta_Deleter: return origin == .Facebook && kind == .Bearer
	}
	return false
}


@(private)
auxiliary :: proc "contextless" (kind: Credential_Kind) -> bool {
	return kind == .App_Secret || kind == .Webhook_Secret || kind == .Signing_Secret
}
