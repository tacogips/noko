package connector_registry

import spec "../thread/spec"

@(private, rodata)
thread_hosts := [?]string{spec.HOST}

@(private, rodata)
thread_ops := [?]Operation{
 {"app-token", .Write, "app"},
 {"approve-reply", .Write, "writer"},
 {"auth-url", .Read, "local"},
 {"container-status", .Read, "reader"},
 {"conversation", .Read, "reader"},
 {"create", .Write, "writer"},
 {"delete", .Delete, "writer"},
 {"ghost-posts", .Read, "reader"},
 {"hide-reply", .Write, "writer"},
 {"ignore-reply", .Write, "writer"},
 {"insights", .Read, "reader"},
 {"intent-follow", .Read, "local"},
 {"intent-post", .Read, "local"},
 {"keyword-search", .Read, "reader"},
 {"location", .Read, "reader"},
 {"location-search", .Read, "reader"},
 {"me", .Read, "reader"},
 {"mentions", .Read, "reader"},
 {"oauth-exchange", .Write, "writer"},
 {"oembed", .Read, "reader"},
 {"pending-replies", .Read, "reader"},
 {"post", .Read, "reader"},
 {"posts", .Read, "reader"},
 {"profile-lookup", .Read, "reader"},
 {"profile-posts", .Read, "reader"},
 {"publish", .Write, "writer"},
 {"publishing-limit", .Read, "reader"},
 {"replies", .Read, "reader"},
 {"repost", .Write, "writer"},
 {"reposts", .Read, "reader"},
 {"token-debug", .Read, "app"},
 {"token-long-lived", .Write, "writer"},
 {"token-refresh", .Write, "writer"},
 {"unhide-reply", .Write, "writer"},
 {"user-insights", .Read, "reader"},
 {"webhook-parse", .Read, "webhook"},
 {"webhook-verify", .Read, "webhook"},
}

@(private, rodata)
thread_social_ops := [?]Social_Operation{
 {
  id = "noko.connector.thread.app-token", name = "app-token",
  syntax = "noko connector thread app-token --account ALIAS --grant app-token --client-id VALUE",
  example = "noko connector thread app-token --account tr --grant app-token --client-id client",
  effects = {.Reads_Profile, .Writes_Profile, .Network}, effect = "Performs a protected credential operation.",
  rights = "Exact grant app-token on the selected alias. Approved Threads app role. Protected inputs use the private channel.", limits = "Provider IDs up to 512 bytes. JSON up to 16 MiB and depth 32.", result = .Report,
 },
 {
  id = "noko.connector.thread.approve-reply", name = "approve-reply",
  syntax = "noko connector thread approve-reply --account ALIAS --grant approve-reply --reply-id VALUE --reader-account ALIAS --reader-grant post (--plan | --apply ID --confirm DIGEST --confirm-id ID | --status ID)",
  example = "noko connector thread approve-reply --account tr --grant approve-reply --reply-id 123 --reader-account tr-read --reader-grant post --plan",
  effects = {.Reads_Profile, .Reads_Store, .Writes_Store, .Network}, effect = "Previews a durable effect, applies one approved attempt or reads its receipt.",
  rights = "Exact grant approve-reply on the selected alias. Approved Threads writer role. Exact post grant on the same provider subject.", limits = "Provider IDs up to 512 bytes. JSON up to 16 MiB and depth 32.", result = .Report,
 },
 {
  id = "noko.connector.thread.auth-url", name = "auth-url",
  syntax = "noko connector thread auth-url --account ALIAS --grant auth-url --client-id VALUE --redirect-uri VALUE --state VALUE",
  example = "noko connector thread auth-url --account tr --grant auth-url --client-id client --redirect-uri https://example.test/callback --state example",
  effects = {.Reads_Local, .Reads_Profile}, effect = "Validates private input and renders a local result.",
  rights = "Exact grant auth-url on the selected alias. Protected inputs use the private channel.", limits = "Provider IDs up to 512 bytes. JSON up to 16 MiB and depth 32.", result = .Line,
 },
 {
  id = "noko.connector.thread.container-status", name = "container-status",
  syntax = "noko connector thread container-status --account ALIAS --grant container-status --container-id VALUE [--fields VALUE]",
  example = "noko connector thread container-status --account tr --grant container-status --container-id 123",
  effects = {.Reads_Profile, .Network}, effect = "Reads one authorized provider result.",
  rights = "Exact grant container-status on the selected alias. Approved Threads reader role.", limits = "Provider IDs up to 512 bytes. JSON up to 16 MiB and depth 32.", result = .Json,
 },
 {
  id = "noko.connector.thread.conversation", name = "conversation",
  syntax = "noko connector thread conversation --account ALIAS --grant conversation --media-id VALUE [--fields VALUE] [--before VALUE] [--after VALUE] [--limit VALUE] [--reverse VALUE]",
  example = "noko connector thread conversation --account tr --grant conversation --media-id 123",
  effects = {.Reads_Profile, .Network}, effect = "Reads one authorized provider result.",
  rights = "Exact grant conversation on the selected alias. Approved Threads reader role.", limits = "Provider IDs up to 512 bytes. JSON up to 16 MiB and depth 32. One page with at most 100 items and 4096 bytes per cursor.", result = .Json,
 },
 {
  id = "noko.connector.thread.create", name = "create",
  syntax = "noko connector thread create --account ALIAS --grant create --user-id VALUE --media-type VALUE [--text VALUE] [--image-url VALUE] [--video-url VALUE] [--children VALUE] [--carousel-item VALUE] [--reply-to-id VALUE] [--quote-post-id VALUE] [--reply-control VALUE] [--topic-tag VALUE] [--link-attachment VALUE] [--alt-text VALUE] [--allowlisted-country-codes VALUE] [--spoiler-media VALUE] [--spoiler-ranges VALUE] [--auto-publish-text VALUE] [--ghost-post VALUE] [--enable-reply-approvals VALUE] [--location-id VALUE] [--cross-share-to-instagram VALUE] [--cross-share-dark-mode VALUE] [--gif-id VALUE] [--gif-provider VALUE] [--poll-options VALUE] [--text-attachment-text VALUE] [--text-attachment-url VALUE] [--text-attachment-styles VALUE] --reader-account ALIAS --reader-grant me (--plan | --apply ID --confirm DIGEST --confirm-id ID | --status ID) [--related-grant publish@ALIAS]",
  example = "noko connector thread create --account tr --grant create --user-id 123 --media-type TEXT --reader-account tr-read --reader-grant me --plan",
  effects = {.Reads_Profile, .Reads_Store, .Writes_Store, .Network}, effect = "Previews a durable effect, applies one approved attempt or reads its receipt.",
  rights = "Exact grant create on the selected alias. Approved Threads writer role. Exact me grant on the same provider subject. Auto-publication and cross-sharing also require publish@ALIAS.", limits = "Provider IDs up to 512 bytes. JSON up to 16 MiB and depth 32. Text up to 500 Unicode characters. Carousel 2–20 children. Poll 2–4 options.", result = .Report,
 },
 {
  id = "noko.connector.thread.delete", name = "delete",
  syntax = "noko connector thread delete --account ALIAS --grant delete --media-id VALUE --reader-account ALIAS --reader-grant post (--plan | --apply ID --confirm DIGEST --confirm-id ID | --status ID)",
  example = "noko connector thread delete --account tr --grant delete --media-id 123 --reader-account tr-read --reader-grant post --plan",
  effects = {.Reads_Profile, .Reads_Store, .Writes_Store, .Network}, effect = "Previews a durable effect, applies one approved attempt or reads its receipt.",
  rights = "Exact grant delete on the selected alias. Approved Threads writer role. Exact post grant on the same provider subject.", limits = "Provider IDs up to 512 bytes. JSON up to 16 MiB and depth 32.", result = .Report,
 },
 {
  id = "noko.connector.thread.ghost-posts", name = "ghost-posts",
  syntax = "noko connector thread ghost-posts --account ALIAS --grant ghost-posts --user-id VALUE [--fields VALUE] [--before VALUE] [--after VALUE] [--limit VALUE]",
  example = "noko connector thread ghost-posts --account tr --grant ghost-posts --user-id 123",
  effects = {.Reads_Profile, .Network}, effect = "Reads one authorized provider result.",
  rights = "Exact grant ghost-posts on the selected alias. Approved Threads reader role.", limits = "Provider IDs up to 512 bytes. JSON up to 16 MiB and depth 32. One page with at most 100 items and 4096 bytes per cursor.", result = .Json,
 },
 {
  id = "noko.connector.thread.hide-reply", name = "hide-reply",
  syntax = "noko connector thread hide-reply --account ALIAS --grant hide-reply --reply-id VALUE --reader-account ALIAS --reader-grant post (--plan | --apply ID --confirm DIGEST --confirm-id ID | --status ID)",
  example = "noko connector thread hide-reply --account tr --grant hide-reply --reply-id 123 --reader-account tr-read --reader-grant post --plan",
  effects = {.Reads_Profile, .Reads_Store, .Writes_Store, .Network}, effect = "Previews a durable effect, applies one approved attempt or reads its receipt.",
  rights = "Exact grant hide-reply on the selected alias. Approved Threads writer role. Exact post grant on the same provider subject.", limits = "Provider IDs up to 512 bytes. JSON up to 16 MiB and depth 32.", result = .Report,
 },
 {
  id = "noko.connector.thread.ignore-reply", name = "ignore-reply",
  syntax = "noko connector thread ignore-reply --account ALIAS --grant ignore-reply --reply-id VALUE --reader-account ALIAS --reader-grant post (--plan | --apply ID --confirm DIGEST --confirm-id ID | --status ID)",
  example = "noko connector thread ignore-reply --account tr --grant ignore-reply --reply-id 123 --reader-account tr-read --reader-grant post --plan",
  effects = {.Reads_Profile, .Reads_Store, .Writes_Store, .Network}, effect = "Previews a durable effect, applies one approved attempt or reads its receipt.",
  rights = "Exact grant ignore-reply on the selected alias. Approved Threads writer role. Exact post grant on the same provider subject.", limits = "Provider IDs up to 512 bytes. JSON up to 16 MiB and depth 32.", result = .Report,
 },
 {
  id = "noko.connector.thread.insights", name = "insights",
  syntax = "noko connector thread insights --account ALIAS --grant insights --media-id VALUE --metrics VALUE [--fields VALUE] [--before VALUE] [--after VALUE] [--limit VALUE]",
  example = "noko connector thread insights --account tr --grant insights --media-id 123 --metrics views",
  effects = {.Reads_Profile, .Network}, effect = "Reads one authorized provider result.",
  rights = "Exact grant insights on the selected alias. Approved Threads reader role.", limits = "Provider IDs up to 512 bytes. JSON up to 16 MiB and depth 32. One page with at most 100 items and 4096 bytes per cursor.", result = .Json,
 },
 {
  id = "noko.connector.thread.intent-follow", name = "intent-follow",
  syntax = "noko connector thread intent-follow --account ALIAS --grant intent-follow --username VALUE",
  example = "noko connector thread intent-follow --account tr --grant intent-follow --username 123",
  effects = {.Reads_Local}, effect = "Renders a local intent URL.",
  rights = "Exact grant intent-follow on the selected alias.", limits = "Encoded output up to 16 KiB.", result = .Line,
 },
 {
  id = "noko.connector.thread.intent-post", name = "intent-post",
  syntax = "noko connector thread intent-post --account ALIAS --grant intent-post [--text VALUE] [--url VALUE] [--tag VALUE] [--reply-control VALUE] [--reply-post-shortcode VALUE] [--quote-post-shortcode VALUE]",
  example = "noko connector thread intent-post --account tr --grant intent-post --text hello",
  effects = {.Reads_Local}, effect = "Renders a local intent URL.",
  rights = "Exact grant intent-post on the selected alias.", limits = "Encoded output up to 16 KiB.", result = .Line,
 },
 {
  id = "noko.connector.thread.keyword-search", name = "keyword-search",
  syntax = "noko connector thread keyword-search --account ALIAS --grant keyword-search --query VALUE [--fields VALUE] [--since VALUE] [--until VALUE] [--search-mode VALUE] [--search-type VALUE] [--author-username VALUE] [--media-type VALUE] [--before VALUE] [--after VALUE] [--limit VALUE]",
  example = "noko connector thread keyword-search --account tr --grant keyword-search --query odin",
  effects = {.Reads_Profile, .Network}, effect = "Reads one authorized provider result.",
  rights = "Exact grant keyword-search on the selected alias. Approved Threads reader role.", limits = "Provider IDs up to 512 bytes. JSON up to 16 MiB and depth 32. One page with at most 100 items and 4096 bytes per cursor.", result = .Json,
 },
 {
  id = "noko.connector.thread.location", name = "location",
  syntax = "noko connector thread location --account ALIAS --grant location --location-id VALUE [--fields VALUE]",
  example = "noko connector thread location --account tr --grant location --location-id 123",
  effects = {.Reads_Profile, .Network}, effect = "Reads one authorized provider result.",
  rights = "Exact grant location on the selected alias. Approved Threads reader role.", limits = "Provider IDs up to 512 bytes. JSON up to 16 MiB and depth 32.", result = .Json,
 },
 {
  id = "noko.connector.thread.location-search", name = "location-search",
  syntax = "noko connector thread location-search --account ALIAS --grant location-search [--query VALUE] [--latitude VALUE] [--longitude VALUE] [--fields VALUE] [--before VALUE] [--after VALUE] [--limit VALUE]",
  example = "noko connector thread location-search --account tr --grant location-search --query Tokyo",
  effects = {.Reads_Profile, .Network}, effect = "Reads one authorized provider result.",
  rights = "Exact grant location-search on the selected alias. Approved Threads reader role.", limits = "Provider IDs up to 512 bytes. JSON up to 16 MiB and depth 32. One page with at most 100 items and 4096 bytes per cursor.", result = .Json,
 },
 {
  id = "noko.connector.thread.me", name = "me",
  syntax = "noko connector thread me --account ALIAS --grant me [--user-id VALUE] [--fields VALUE]",
  example = "noko connector thread me --account tr --grant me --fields id,username",
  effects = {.Reads_Profile, .Network}, effect = "Reads one authorized provider result.",
  rights = "Exact grant me on the selected alias. Approved Threads reader role.", limits = "Provider IDs up to 512 bytes. JSON up to 16 MiB and depth 32.", result = .Json,
 },
 {
  id = "noko.connector.thread.mentions", name = "mentions",
  syntax = "noko connector thread mentions --account ALIAS --grant mentions --user-id VALUE [--fields VALUE] [--before VALUE] [--after VALUE] [--limit VALUE]",
  example = "noko connector thread mentions --account tr --grant mentions --user-id 123",
  effects = {.Reads_Profile, .Network}, effect = "Reads one authorized provider result.",
  rights = "Exact grant mentions on the selected alias. Approved Threads reader role.", limits = "Provider IDs up to 512 bytes. JSON up to 16 MiB and depth 32. One page with at most 100 items and 4096 bytes per cursor.", result = .Json,
 },
 {
  id = "noko.connector.thread.oauth-exchange", name = "oauth-exchange",
  syntax = "noko connector thread oauth-exchange --account ALIAS --grant oauth-exchange --client-id VALUE --redirect-uri VALUE",
  example = "noko connector thread oauth-exchange --account tr --grant oauth-exchange --client-id client --redirect-uri https://example.test/callback",
  effects = {.Reads_Profile, .Writes_Profile, .Network}, effect = "Performs a protected credential operation.",
  rights = "Exact grant oauth-exchange on the selected alias. Approved Threads writer role. Protected inputs use the private channel.", limits = "Provider IDs up to 512 bytes. JSON up to 16 MiB and depth 32.", result = .Report,
 },
 {
  id = "noko.connector.thread.oembed", name = "oembed",
  syntax = "noko connector thread oembed --account ALIAS --grant oembed --url VALUE [--max-width VALUE]",
  example = "noko connector thread oembed --account tr --grant oembed --url https://www.threads.com/@example/post/abc",
  effects = {.Reads_Profile, .Network}, effect = "Reads one authorized provider result.",
  rights = "Exact grant oembed on the selected alias. Approved Threads reader role.", limits = "Provider IDs up to 512 bytes. JSON up to 16 MiB and depth 32.", result = .Json,
 },
 {
  id = "noko.connector.thread.pending-replies", name = "pending-replies",
  syntax = "noko connector thread pending-replies --account ALIAS --grant pending-replies --media-id VALUE [--fields VALUE] [--before VALUE] [--after VALUE] [--limit VALUE] [--approval-status VALUE]",
  example = "noko connector thread pending-replies --account tr --grant pending-replies --media-id 123",
  effects = {.Reads_Profile, .Network}, effect = "Reads one authorized provider result.",
  rights = "Exact grant pending-replies on the selected alias. Approved Threads reader role.", limits = "Provider IDs up to 512 bytes. JSON up to 16 MiB and depth 32. One page with at most 100 items and 4096 bytes per cursor.", result = .Json,
 },
 {
  id = "noko.connector.thread.post", name = "post",
  syntax = "noko connector thread post --account ALIAS --grant post --media-id VALUE [--fields VALUE]",
  example = "noko connector thread post --account tr --grant post --media-id 123",
  effects = {.Reads_Profile, .Network}, effect = "Reads one authorized provider result.",
  rights = "Exact grant post on the selected alias. Approved Threads reader role.", limits = "Provider IDs up to 512 bytes. JSON up to 16 MiB and depth 32.", result = .Json,
 },
 {
  id = "noko.connector.thread.posts", name = "posts",
  syntax = "noko connector thread posts --account ALIAS --grant posts --user-id VALUE [--fields VALUE] [--before VALUE] [--after VALUE] [--limit VALUE] [--since VALUE] [--until VALUE]",
  example = "noko connector thread posts --account tr --grant posts --user-id 123",
  effects = {.Reads_Profile, .Network}, effect = "Reads one authorized provider result.",
  rights = "Exact grant posts on the selected alias. Approved Threads reader role.", limits = "Provider IDs up to 512 bytes. JSON up to 16 MiB and depth 32. One page with at most 100 items and 4096 bytes per cursor.", result = .Json,
 },
 {
  id = "noko.connector.thread.profile-lookup", name = "profile-lookup",
  syntax = "noko connector thread profile-lookup --account ALIAS --grant profile-lookup --username VALUE [--fields VALUE]",
  example = "noko connector thread profile-lookup --account tr --grant profile-lookup --username 123",
  effects = {.Reads_Profile, .Network}, effect = "Reads one authorized provider result.",
  rights = "Exact grant profile-lookup on the selected alias. Approved Threads reader role.", limits = "Provider IDs up to 512 bytes. JSON up to 16 MiB and depth 32.", result = .Json,
 },
 {
  id = "noko.connector.thread.profile-posts", name = "profile-posts",
  syntax = "noko connector thread profile-posts --account ALIAS --grant profile-posts --username VALUE [--fields VALUE] [--before VALUE] [--after VALUE] [--limit VALUE]",
  example = "noko connector thread profile-posts --account tr --grant profile-posts --username 123",
  effects = {.Reads_Profile, .Network}, effect = "Reads one authorized provider result.",
  rights = "Exact grant profile-posts on the selected alias. Approved Threads reader role.", limits = "Provider IDs up to 512 bytes. JSON up to 16 MiB and depth 32. One page with at most 100 items and 4096 bytes per cursor.", result = .Json,
 },
 {
  id = "noko.connector.thread.publish", name = "publish",
  syntax = "noko connector thread publish --account ALIAS --grant publish --user-id VALUE --creation-id VALUE [--creation-receipt ID --related-grant create@ALIAS] --reader-account ALIAS --reader-grant container-status (--plan | --apply ID --confirm DIGEST --confirm-id ID | --status ID)",
  example = "noko connector thread publish --account tr --grant publish --user-id 123 --creation-id 123 --reader-account tr-read --reader-grant container-status --plan",
  effects = {.Reads_Profile, .Reads_Store, .Writes_Store, .Network}, effect = "Previews a durable effect, applies one approved attempt or reads its receipt.",
  rights = "Exact grant publish on the selected alias. Approved Threads writer role. Exact container-status grant on the same provider subject. An optional creation receipt requires create@ALIAS.", limits = "Provider IDs up to 512 bytes. JSON up to 16 MiB and depth 32.", result = .Report,
 },
 {
  id = "noko.connector.thread.publishing-limit", name = "publishing-limit",
  syntax = "noko connector thread publishing-limit --account ALIAS --grant publishing-limit --user-id VALUE [--fields VALUE] [--before VALUE] [--after VALUE] [--limit VALUE]",
  example = "noko connector thread publishing-limit --account tr --grant publishing-limit --user-id 123",
  effects = {.Reads_Profile, .Network}, effect = "Reads one authorized provider result.",
  rights = "Exact grant publishing-limit on the selected alias. Approved Threads reader role.", limits = "Provider IDs up to 512 bytes. JSON up to 16 MiB and depth 32. One page with at most 100 items and 4096 bytes per cursor.", result = .Json,
 },
 {
  id = "noko.connector.thread.replies", name = "replies",
  syntax = "noko connector thread replies --account ALIAS --grant replies --media-id VALUE [--fields VALUE] [--before VALUE] [--after VALUE] [--limit VALUE] [--reverse VALUE]",
  example = "noko connector thread replies --account tr --grant replies --media-id 123",
  effects = {.Reads_Profile, .Network}, effect = "Reads one authorized provider result.",
  rights = "Exact grant replies on the selected alias. Approved Threads reader role.", limits = "Provider IDs up to 512 bytes. JSON up to 16 MiB and depth 32. One page with at most 100 items and 4096 bytes per cursor.", result = .Json,
 },
 {
  id = "noko.connector.thread.repost", name = "repost",
  syntax = "noko connector thread repost --account ALIAS --grant repost --media-id VALUE --reader-account ALIAS --reader-grant post (--plan | --apply ID --confirm DIGEST --confirm-id ID | --status ID)",
  example = "noko connector thread repost --account tr --grant repost --media-id 123 --reader-account tr-read --reader-grant post --plan",
  effects = {.Reads_Profile, .Reads_Store, .Writes_Store, .Network}, effect = "Previews a durable effect, applies one approved attempt or reads its receipt.",
  rights = "Exact grant repost on the selected alias. Approved Threads writer role. Exact post grant on the same provider subject.", limits = "Provider IDs up to 512 bytes. JSON up to 16 MiB and depth 32.", result = .Report,
 },
 {
  id = "noko.connector.thread.reposts", name = "reposts",
  syntax = "noko connector thread reposts --account ALIAS --grant reposts --media-id VALUE [--fields VALUE] [--before VALUE] [--after VALUE] [--limit VALUE]",
  example = "noko connector thread reposts --account tr --grant reposts --media-id 123",
  effects = {.Reads_Profile, .Network}, effect = "Reads one authorized provider result.",
  rights = "Exact grant reposts on the selected alias. Approved Threads reader role.", limits = "Provider IDs up to 512 bytes. JSON up to 16 MiB and depth 32. One page with at most 100 items and 4096 bytes per cursor.", result = .Json,
 },
 {
  id = "noko.connector.thread.token-debug", name = "token-debug",
  syntax = "noko connector thread token-debug --account ALIAS --grant token-debug",
  example = "noko connector thread token-debug --account tr --grant token-debug",
  effects = {.Reads_Profile, .Network}, effect = "Reads one authorized provider result.",
  rights = "Exact grant token-debug on the selected alias. Approved Threads app role. Protected inputs use the private channel.", limits = "Provider IDs up to 512 bytes. JSON up to 16 MiB and depth 32.", result = .Json,
 },
 {
  id = "noko.connector.thread.token-long-lived", name = "token-long-lived",
  syntax = "noko connector thread token-long-lived --account ALIAS --grant token-long-lived",
  example = "noko connector thread token-long-lived --account tr --grant token-long-lived",
  effects = {.Reads_Profile, .Writes_Profile, .Network}, effect = "Performs a protected credential operation.",
  rights = "Exact grant token-long-lived on the selected alias. Approved Threads writer role. Protected inputs use the private channel.", limits = "Provider IDs up to 512 bytes. JSON up to 16 MiB and depth 32.", result = .Report,
 },
 {
  id = "noko.connector.thread.token-refresh", name = "token-refresh",
  syntax = "noko connector thread token-refresh --account ALIAS --grant token-refresh",
  example = "noko connector thread token-refresh --account tr --grant token-refresh",
  effects = {.Reads_Profile, .Writes_Profile, .Network}, effect = "Performs a protected credential operation.",
  rights = "Exact grant token-refresh on the selected alias. Approved Threads writer role. Protected inputs use the private channel.", limits = "Provider IDs up to 512 bytes. JSON up to 16 MiB and depth 32.", result = .Report,
 },
 {
  id = "noko.connector.thread.unhide-reply", name = "unhide-reply",
  syntax = "noko connector thread unhide-reply --account ALIAS --grant unhide-reply --reply-id VALUE --reader-account ALIAS --reader-grant post (--plan | --apply ID --confirm DIGEST --confirm-id ID | --status ID)",
  example = "noko connector thread unhide-reply --account tr --grant unhide-reply --reply-id 123 --reader-account tr-read --reader-grant post --plan",
  effects = {.Reads_Profile, .Reads_Store, .Writes_Store, .Network}, effect = "Previews a durable effect, applies one approved attempt or reads its receipt.",
  rights = "Exact grant unhide-reply on the selected alias. Approved Threads writer role. Exact post grant on the same provider subject.", limits = "Provider IDs up to 512 bytes. JSON up to 16 MiB and depth 32.", result = .Report,
 },
 {
  id = "noko.connector.thread.user-insights", name = "user-insights",
  syntax = "noko connector thread user-insights --account ALIAS --grant user-insights --user-id VALUE --metrics VALUE [--fields VALUE] [--breakdown VALUE] [--since VALUE] [--until VALUE] [--before VALUE] [--after VALUE] [--limit VALUE]",
  example = "noko connector thread user-insights --account tr --grant user-insights --user-id 123 --metrics views",
  effects = {.Reads_Profile, .Network}, effect = "Reads one authorized provider result.",
  rights = "Exact grant user-insights on the selected alias. Approved Threads reader role.", limits = "Provider IDs up to 512 bytes. JSON up to 16 MiB and depth 32. One page with at most 100 items and 4096 bytes per cursor.", result = .Json,
 },
 {
  id = "noko.connector.thread.webhook-parse", name = "webhook-parse",
  syntax = "noko connector thread webhook-parse --account ALIAS --grant webhook-parse --input VALUE --signature VALUE --read-grant PATH",
  example = "noko connector thread webhook-parse --account tr --grant webhook-parse --input event.json --signature sha256=0000000000000000000000000000000000000000000000000000000000000000 --read-grant event.json",
  effects = {.Reads_Local, .Reads_Profile}, effect = "Authenticates exact webhook bytes before parsing.",
  rights = "Exact grant webhook-parse on the selected alias. Approved Threads webhook role. Exact relative path grant and the private signing secret.", limits = "Raw input up to 1 MiB and JSON depth 32.", result = .Json,
 },
 {
  id = "noko.connector.thread.webhook-verify", name = "webhook-verify",
  syntax = "noko connector thread webhook-verify --account ALIAS --grant webhook-verify --mode VALUE --challenge VALUE",
  example = "noko connector thread webhook-verify --account tr --grant webhook-verify --mode subscribe --challenge example",
  effects = {.Reads_Local, .Reads_Profile}, effect = "Validates private input and renders a local result.",
  rights = "Exact grant webhook-verify on the selected alias. Approved Threads webhook role. Protected inputs use the private channel.", limits = "Provider IDs up to 512 bytes. JSON up to 16 MiB and depth 32.", result = .Line,
 },
}

@(private, rodata)
thread_commands := [?]Social_Command{
 {{"auth"}, ""},
 {{"health"}, ""},
 {{"schema"}, ""},
 {{"scopes"}, ""},
 {{"catalog"}, ""},
 {{"capabilities"}, ""},
 {{"version"}, ""},
 {{"webhook-inspect"}, ""},
}

@(private)
thread_metadata := Social_Metadata{
 operations = thread_social_ops[:], commands = thread_commands[:],
 guide = `Threads (thread)
Use auth login, status, logout or refresh with an explicit account and role.
Use --help --operations to discover exact grants, operands and effect modes.
Local health checks command metadata. Use me with an authorized reader for remote health.
Preview effects and retain their intent, confirmation, confirmation coordinates.
A lost publication acknowledgement requires status inspection. Do not submit again.
`,
}

@(private)
thread_family := Family{
 id = spec.FAMILY, title = "Threads", hosts = thread_hosts[:],
 credential_hosts = thread_hosts[:], credential_header = "Authorization",
 credential_prefix = "Bearer ", operations = thread_ops[:], social = &thread_metadata,
}

@(init, private)
register_thread :: proc "contextless" () {
 add(&thread_family)
}
