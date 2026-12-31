package thread_spec

FAMILY :: "thread"
HOST :: "graph.threads.com"
VERSION :: 1
RESPONSE_BYTES :: 16 * 1024 * 1024
WEBHOOK_BYTES :: 1024 * 1024
CURSOR_BYTES :: 4096
ID_BYTES :: 512
WIRE_BYTES :: 16 * 1024

ID :: enum u16 {
 Invalid,
 App_Token,
 Approve_Reply,
 Auth_Url,
 Container_Status,
 Conversation,
 Create,
 Delete,
 Ghost_Posts,
 Hide_Reply,
 Ignore_Reply,
 Insights,
 Intent_Follow,
 Intent_Post,
 Keyword_Search,
 Location,
 Location_Search,
 Me,
 Mentions,
 Oauth_Exchange,
 Oembed,
 Pending_Replies,
 Post,
 Posts,
 Profile_Lookup,
 Profile_Posts,
 Publish,
 Publishing_Limit,
 Replies,
 Repost,
 Reposts,
 Token_Debug,
 Token_Long_Lived,
 Token_Refresh,
 Unhide_Reply,
 User_Insights,
 Webhook_Parse,
 Webhook_Verify,
}

Key :: enum u8 {
 Invalid,
 After,
 Allowlisted_Country_Codes,
 Alt_Text,
 Approval_Status,
 Author_Username,
 Auto_Publish_Text,
 Before,
 Breakdown,
 Carousel_Item,
 Challenge,
 Children,
 Client_Id,
 Container_Id,
 Creation_Id,
 Creation_Receipt,
 Cross_Share_Dark_Mode,
 Cross_Share_To_Instagram,
 Enable_Reply_Approvals,
 Fields,
 Ghost_Post,
 Gif_Id,
 Gif_Provider,
 Image_Url,
 Input,
 Latitude,
 Limit,
 Link_Attachment,
 Location_Id,
 Longitude,
 Max_Width,
 Media_Id,
 Media_Type,
 Metrics,
 Mode,
 Poll_Options,
 Query,
 Quote_Post_Id,
 Quote_Post_Shortcode,
 Redirect_Uri,
 Reply_Control,
 Reply_Id,
 Reply_Post_Shortcode,
 Reply_To_Id,
 Reverse,
 Search_Mode,
 Search_Type,
 Signature,
 Since,
 Spoiler_Media,
 Spoiler_Ranges,
 State,
 Tag,
 Text,
 Text_Attachment_Styles,
 Text_Attachment_Text,
 Text_Attachment_Url,
 Topic_Tag,
 Until,
 Url,
 User_Id,
 Username,
 Video_Url,
}

@(rodata)
KEYS := [Key]string {
.Invalid = "",
 .After = "after",
 .Allowlisted_Country_Codes = "allowlisted-country-codes",
 .Alt_Text = "alt-text",
 .Approval_Status = "approval-status",
 .Author_Username = "author-username",
 .Auto_Publish_Text = "auto-publish-text",
 .Before = "before",
 .Breakdown = "breakdown",
 .Carousel_Item = "carousel-item",
 .Challenge = "challenge",
 .Children = "children",
 .Client_Id = "client-id",
 .Container_Id = "container-id",
 .Creation_Id = "creation-id",
 .Creation_Receipt = "creation-receipt",
 .Cross_Share_Dark_Mode = "cross-share-dark-mode",
 .Cross_Share_To_Instagram = "cross-share-to-instagram",
 .Enable_Reply_Approvals = "enable-reply-approvals",
 .Fields = "fields",
 .Ghost_Post = "ghost-post",
 .Gif_Id = "gif-id",
 .Gif_Provider = "gif-provider",
 .Image_Url = "image-url",
 .Input = "input",
 .Latitude = "latitude",
 .Limit = "limit",
 .Link_Attachment = "link-attachment",
 .Location_Id = "location-id",
 .Longitude = "longitude",
 .Max_Width = "max-width",
 .Media_Id = "media-id",
 .Media_Type = "media-type",
 .Metrics = "metrics",
 .Mode = "mode",
 .Poll_Options = "poll-options",
 .Query = "query",
 .Quote_Post_Id = "quote-post-id",
 .Quote_Post_Shortcode = "quote-post-shortcode",
 .Redirect_Uri = "redirect-uri",
 .Reply_Control = "reply-control",
 .Reply_Id = "reply-id",
 .Reply_Post_Shortcode = "reply-post-shortcode",
 .Reply_To_Id = "reply-to-id",
 .Reverse = "reverse",
 .Search_Mode = "search-mode",
 .Search_Type = "search-type",
 .Signature = "signature",
 .Since = "since",
 .Spoiler_Media = "spoiler-media",
 .Spoiler_Ranges = "spoiler-ranges",
 .State = "state",
 .Tag = "tag",
 .Text = "text",
 .Text_Attachment_Styles = "text-attachment-styles",
 .Text_Attachment_Text = "text-attachment-text",
 .Text_Attachment_Url = "text-attachment-url",
 .Topic_Tag = "topic-tag",
 .Until = "until",
 .Url = "url",
 .User_Id = "user-id",
 .Username = "username",
 .Video_Url = "video-url",
}

@(rodata)
LITERALS := [Key]string {
.Invalid = "",
 .After = "after",
 .Allowlisted_Country_Codes = "allowlistedCountryCodes",
 .Alt_Text = "altText",
 .Approval_Status = "approvalStatus",
 .Author_Username = "authorUsername",
 .Auto_Publish_Text = "autoPublishText",
 .Before = "before",
 .Breakdown = "breakdown",
 .Carousel_Item = "carouselItem",
 .Challenge = "challenge",
 .Children = "children",
 .Client_Id = "clientId",
 .Container_Id = "containerId",
 .Creation_Id = "creationId",
 .Creation_Receipt = "creationReceipt",
 .Cross_Share_Dark_Mode = "crossShareDarkMode",
 .Cross_Share_To_Instagram = "crossShareToInstagram",
 .Enable_Reply_Approvals = "enableReplyApprovals",
 .Fields = "fields",
 .Ghost_Post = "ghostPost",
 .Gif_Id = "gifId",
 .Gif_Provider = "gifProvider",
 .Image_Url = "imageUrl",
 .Input = "input",
 .Latitude = "latitude",
 .Limit = "limit",
 .Link_Attachment = "linkAttachment",
 .Location_Id = "locationId",
 .Longitude = "longitude",
 .Max_Width = "maxWidth",
 .Media_Id = "mediaId",
 .Media_Type = "mediaType",
 .Metrics = "metrics",
 .Mode = "mode",
 .Poll_Options = "pollOptions",
 .Query = "query",
 .Quote_Post_Id = "quotePostId",
 .Quote_Post_Shortcode = "quotePostShortcode",
 .Redirect_Uri = "redirectUri",
 .Reply_Control = "replyControl",
 .Reply_Id = "replyId",
 .Reply_Post_Shortcode = "replyPostShortcode",
 .Reply_To_Id = "replyToId",
 .Reverse = "reverse",
 .Search_Mode = "searchMode",
 .Search_Type = "searchType",
 .Signature = "signature",
 .Since = "since",
 .Spoiler_Media = "spoilerMedia",
 .Spoiler_Ranges = "spoilerRanges",
 .State = "state",
 .Tag = "tag",
 .Text = "text",
 .Text_Attachment_Styles = "textAttachmentStyles",
 .Text_Attachment_Text = "textAttachmentText",
 .Text_Attachment_Url = "textAttachmentUrl",
 .Topic_Tag = "topicTag",
 .Until = "until",
 .Url = "url",
 .User_Id = "userId",
 .Username = "username",
 .Video_Url = "videoUrl",
}

Role :: enum u8 { Invalid, Local, Reader, Writer, App, Webhook }
Mode :: enum u8 { Invalid, Object, Collection, Intent, Private, File, Effect }
Fields :: enum u8 { None, User, Profile, Media, Pending, Location, Limit, Status }
Keys :: bit_set[Key; u64]

// Values borrow the CLI arguments or checked plan backing through synchronous use.
// Presence is distinct from an absent operand. Indexed slots are closed by Row.
Operands :: struct {
 values: [Key]string,
}

Row :: struct {
 id: ID,
 name: string,
 role: Role,
 path: string,
 required, optional: Keys,
 fields: Fields,
 mode: Mode,
}

@(rodata)
ROWS := [ID]Row {
 .Invalid = {},

 .App_Token = {.App_Token, "app-token", .App, "/oauth/access_token", {.Client_Id}, {}, .None, .Private},
 .Approve_Reply = {.Approve_Reply, "approve-reply", .Writer, "/manage_pending_reply", {.Reply_Id}, {}, .None, .Effect},
 .Auth_Url = {.Auth_Url, "auth-url", .Local, "", {.Client_Id, .Redirect_Uri, .State}, {}, .None, .Private},
 .Container_Status = {.Container_Status, "container-status", .Reader, "", {.Container_Id}, {.Fields}, .Status, .Object},
 .Conversation = {.Conversation, "conversation", .Reader, "/conversation", {.Media_Id}, {.Fields, .Before, .After, .Limit, .Reverse}, .Media, .Collection},
 .Create = {.Create, "create", .Writer, "/threads", {.User_Id, .Media_Type}, {.Text, .Image_Url, .Video_Url, .Children, .Carousel_Item, .Reply_To_Id, .Quote_Post_Id, .Reply_Control, .Topic_Tag, .Link_Attachment, .Alt_Text, .Allowlisted_Country_Codes, .Spoiler_Media, .Spoiler_Ranges, .Auto_Publish_Text, .Ghost_Post, .Enable_Reply_Approvals, .Location_Id, .Cross_Share_To_Instagram, .Cross_Share_Dark_Mode, .Gif_Id, .Gif_Provider, .Poll_Options, .Text_Attachment_Text, .Text_Attachment_Url, .Text_Attachment_Styles}, .None, .Effect},
 .Delete = {.Delete, "delete", .Writer, "", {.Media_Id}, {}, .None, .Effect},
 .Ghost_Posts = {.Ghost_Posts, "ghost-posts", .Reader, "/ghost_posts", {.User_Id}, {.Fields, .Before, .After, .Limit}, .Media, .Collection},
 .Hide_Reply = {.Hide_Reply, "hide-reply", .Writer, "/manage_reply", {.Reply_Id}, {}, .None, .Effect},
 .Ignore_Reply = {.Ignore_Reply, "ignore-reply", .Writer, "/manage_pending_reply", {.Reply_Id}, {}, .None, .Effect},
 .Insights = {.Insights, "insights", .Reader, "/insights", {.Media_Id, .Metrics}, {.Fields, .Before, .After, .Limit}, .Media, .Collection},
 .Intent_Follow = {.Intent_Follow, "intent-follow", .Local, "follow", {.Username}, {}, .None, .Intent},
 .Intent_Post = {.Intent_Post, "intent-post", .Local, "post", {}, {.Text, .Url, .Tag, .Reply_Control, .Reply_Post_Shortcode, .Quote_Post_Shortcode}, .None, .Intent},
 .Keyword_Search = {.Keyword_Search, "keyword-search", .Reader, "keyword_search", {.Query}, {.Fields, .Since, .Until, .Search_Mode, .Search_Type, .Author_Username, .Media_Type, .Before, .After, .Limit}, .Media, .Collection},
 .Location = {.Location, "location", .Reader, "", {.Location_Id}, {.Fields}, .Location, .Object},
 .Location_Search = {.Location_Search, "location-search", .Reader, "location_search", {}, {.Query, .Latitude, .Longitude, .Fields, .Before, .After, .Limit}, .Location, .Collection},
 .Me = {.Me, "me", .Reader, "me", {}, {.User_Id, .Fields}, .User, .Object},
 .Mentions = {.Mentions, "mentions", .Reader, "/mentions", {.User_Id}, {.Fields, .Before, .After, .Limit}, .Media, .Collection},
 .Oauth_Exchange = {.Oauth_Exchange, "oauth-exchange", .Writer, "/oauth/access_token", {.Client_Id, .Redirect_Uri}, {}, .None, .Private},
 .Oembed = {.Oembed, "oembed", .Reader, "oembed", {.Url}, {.Max_Width}, .None, .Object},
 .Pending_Replies = {.Pending_Replies, "pending-replies", .Reader, "/pending_replies", {.Media_Id}, {.Fields, .Before, .After, .Limit, .Approval_Status}, .Pending, .Collection},
 .Post = {.Post, "post", .Reader, "", {.Media_Id}, {.Fields}, .Media, .Object},
 .Posts = {.Posts, "posts", .Reader, "/threads", {.User_Id}, {.Fields, .Before, .After, .Limit, .Since, .Until}, .Media, .Collection},
 .Profile_Lookup = {.Profile_Lookup, "profile-lookup", .Reader, "profile_lookup", {.Username}, {.Fields}, .Profile, .Object},
 .Profile_Posts = {.Profile_Posts, "profile-posts", .Reader, "profile_posts", {.Username}, {.Fields, .Before, .After, .Limit}, .Media, .Collection},
 .Publish = {.Publish, "publish", .Writer, "/threads_publish", {.User_Id, .Creation_Id}, {.Creation_Receipt}, .None, .Effect},
 .Publishing_Limit = {.Publishing_Limit, "publishing-limit", .Reader, "/threads_publishing_limit", {.User_Id}, {.Fields, .Before, .After, .Limit}, .Limit, .Collection},
 .Replies = {.Replies, "replies", .Reader, "/replies", {.Media_Id}, {.Fields, .Before, .After, .Limit, .Reverse}, .Media, .Collection},
 .Repost = {.Repost, "repost", .Writer, "/repost", {.Media_Id}, {}, .None, .Effect},
 .Reposts = {.Reposts, "reposts", .Reader, "/reposts", {.Media_Id}, {.Fields, .Before, .After, .Limit}, .Media, .Collection},
 .Token_Debug = {.Token_Debug, "token-debug", .App, "debug_token", {}, {}, .None, .Private},
 .Token_Long_Lived = {.Token_Long_Lived, "token-long-lived", .Writer, "/access_token", {}, {}, .None, .Private},
 .Token_Refresh = {.Token_Refresh, "token-refresh", .Writer, "/refresh_access_token", {}, {}, .None, .Private},
 .Unhide_Reply = {.Unhide_Reply, "unhide-reply", .Writer, "/manage_reply", {.Reply_Id}, {}, .None, .Effect},
 .User_Insights = {.User_Insights, "user-insights", .Reader, "/threads_insights", {.User_Id, .Metrics}, {.Fields, .Breakdown, .Since, .Until, .Before, .After, .Limit}, .Media, .Collection},
 .Webhook_Parse = {.Webhook_Parse, "webhook-parse", .Webhook, "", {.Input, .Signature}, {}, .None, .File},
 .Webhook_Verify = {.Webhook_Verify, "webhook-verify", .Webhook, "", {.Mode, .Challenge}, {}, .None, .Private},
}

row :: proc "contextless" (id: ID) -> Row {
 if id <= .Invalid || id > max(ID) {return {}}
 return ROWS[id]
}

lookup :: proc "contextless" (name: string) -> ID {
 if name != "" {
  for entry in ROWS {
   if entry.name == name {return entry.id}
  }
 }
 return .Invalid
}

saved :: proc "contextless" (entry: Row) -> bool {
 return entry.id != .Invalid && entry.mode != .Private && entry.mode != .File
}

target :: proc "contextless" (id: ID, operands: Operands) -> string {
 #partial switch id {
 case .Publish: return operands.values[.Creation_Id]
 case .Profile_Lookup, .Profile_Posts, .Intent_Follow: return operands.values[.Username]
 }
 for key in ([?]Key{.User_Id, .Media_Id, .Reply_Id, .Container_Id, .Location_Id}) {
  if value := operands.values[key]; value != "" {return value}
 }
 return ""
}
