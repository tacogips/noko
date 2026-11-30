#!/bin/sh
# Run default tests with loopback networking only. Set up build dependencies first.
set -eu

unset NOKO_TEST_LIVE_X NOKO_TEST_X_BEARER_TOKEN X_BEARER_TOKEN
unset NOKO_TEST_LIVE_X_ACCOUNT NOKO_TEST_X_USER_BEARER_TOKEN
unset NOKO_TEST_LIVE_X_FOLLOWING NOKO_TEST_LIVE_X_USER_POSTS NOKO_TEST_X_TIMELINE_USER_ID
unset NOKO_TEST_LIVE_INSTAGRAM NOKO_TEST_INSTAGRAM_ACCESS_TOKEN
unset NOKO_TEST_LIVE_NOTION NOKO_TEST_NOTION_ACCESS_TOKEN
unset NOKO_TEST_LIVE_RESEND NOKO_TEST_RESEND_API_KEY
unset NOKO_TEST_LIVE_GCAL NOKO_TEST_GCAL_ACCESS_TOKEN
unset NOKO_TEST_LIVE_GMAIL NOKO_TEST_GMAIL_ACCESS_TOKEN
unset NOKO_TEST_LIVE_YOUTUBE NOKO_TEST_YOUTUBE_ACCESS_TOKEN
unset NOKO_TEST_LIVE_WRIKE NOKO_TEST_WRIKE_ACCESS_TOKEN
unset NOKO_TEST_LIVE_GA NOKO_TEST_GA_ACCESS_TOKEN
unset NOKO_TEST_LIVE_GDOCS NOKO_TEST_GDOCS_ACCESS_TOKEN NOKO_TEST_GDOCS_DOCUMENT_ID
unset NOKO_TEST_LIVE_GMARKETING NOKO_TEST_GMARKETING_ACCESS_TOKEN
unset NOKO_TEST_LIVE_THREAD NOKO_TEST_THREAD_ACCESS_TOKEN
unset NOKO_TEST_LIVE_META_MARKETING NOKO_TEST_META_MARKETING_ACCESS_TOKEN
unset NOKO_TEST_LIVE_GSERVICE NOKO_TEST_GSERVICE_ACCESS_TOKEN NOKO_TEST_GSERVICE_PROJECT_NUMBER
unset NOKO_TEST_LIVE_TIKTOK NOKO_TEST_TIKTOK_ACCESS_TOKEN NOKO_TEST_TIKTOK_ADVERTISER_ID
unset NOKO_TEST_LIVE_GOCR NOKO_TEST_GOCR_ACCESS_TOKEN NOKO_TEST_GOCR_PROJECT_ID
unset NOKO_TEST_LIVE_S3 NOKO_TEST_S3_ACCESS_KEY_ID NOKO_TEST_S3_SECRET_ACCESS_KEY
unset NOKO_TEST_S3_REGION NOKO_TEST_S3_BUCKET NOKO_TEST_LIVE_HN NOKO_TEST_LIVE_HN_ALGOLIA
unset NOKO_TEST_LIVE_WEB_RSS NOKO_TEST_LIVE_WEB_FETCH
unset NOKO_TEST_LIVE_PUBLICWEB_EXA NOKO_TEST_PUBLICWEB_EXA_API_KEY
unset NOKO_TEST_LIVE_FIRECRAWL NOKO_TEST_FIRECRAWL_API_KEY
unset NOKO_TEST_LIVE_ZENROWS NOKO_TEST_ZENROWS_API_KEY
unset GOOGLE_APPLICATION_CREDENTIALS CLOUDSDK_CONFIG CLOUDSDK_AUTH_ACCESS_TOKEN
unset NOKO_TEST_LIVE_WEBHOOKY NOKO_TEST_WEBHOOKY_BASE_URL NOKO_TEST_WEBHOOKY_ALLOWED_AUTHORITY
unset NOKO_TEST_WEBHOOKY_FETCH_UUID NOKO_TEST_WEBHOOKY_CREDENTIAL
unset WEBHOOKY_BASE_URL WEBHOOKY_API_KEY WEBHOOKY_API_SECRET WEBHOOKY_VERIFY_SECRET
unset OPENAI_API_KEY ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN ANTHROPIC_BASE_URL
unset GEMINI_API_KEY GOOGLE_API_KEY OPENROUTER_API_KEY CURSOR_API_KEY
unset NOKO_TEST_LIVE_OPENROUTER NOKO_TEST_OPENROUTER_API_KEY
unset NOKO_TEST_LIVE_OPENAI NOKO_TEST_OPENAI_API_KEY
unset NOKO_TEST_LIVE_ANTHROPIC NOKO_TEST_ANTHROPIC_API_KEY
unset NOKO_TEST_LIVE_GEMINI NOKO_TEST_GEMINI_API_KEY
unset NOKO_TEST_LIVE_CURSOR NOKO_TEST_CURSOR_API_KEY
unset HTTP_PROXY HTTPS_PROXY ALL_PROXY NO_PROXY
unset http_proxy https_proxy all_proxy no_proxy

case "$(uname -s)" in
    Darwin)
        test_tmp=$(mktemp -d /tmp/noko-api.XXXXXX)
        trap 'rm -rf "$test_tmp"' 0
        test_tmp=$(cd "$test_tmp" && pwd -P)
        # Keep test-owned Unix sockets working without opening host IPC sockets.
        env TMPDIR="$test_tmp" /usr/bin/sandbox-exec -D "NOKO_TEST_TMP=$test_tmp" -p '
(version 1)
(allow default)
(deny network*)
(allow network-bind (local ip "localhost:*"))
(allow network-inbound (local ip "localhost:*"))
(allow network-outbound (remote ip "localhost:*"))
(allow network-bind network-inbound network-outbound (subpath (param "NOKO_TEST_TMP")))
' cargo nextest run --locked --offline "$@"
        ;;
    Linux)
        if ! command -v unshare >/dev/null || ! command -v ip >/dev/null; then
            printf '%s\n' 'Offline API tests require unshare and ip on Linux.' >&2
            exit 2
        fi
        exec unshare --user --map-root-user --net sh -c '
            ip link set lo up || exit
            exec cargo nextest run --locked --offline "$@"
        ' offline-api-tests "$@"
        ;;
    *)
        printf '%s\n' 'Offline API test isolation supports macOS and Linux.' >&2
        exit 2
        ;;
esac
