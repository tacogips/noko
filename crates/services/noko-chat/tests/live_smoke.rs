//! Explicitly opted-in smoke tests; provide credentials through the runner's environment.
use noko_chat::{
    ChatPoller, DiscordFilters, SecretString, discord::Discord, slack::Slack, telegram::Telegram,
};

fn enabled() -> bool {
    std::env::var("NOKO_LIVE_SMOKE").as_deref() == Ok("1")
}
fn env(name: &str) -> String {
    std::env::var(name).unwrap_or_else(|_| panic!("missing {name}"))
}

#[tokio::test]
#[ignore = "requires explicit live service opt-in and credentials"]
async fn live_telegram_smoke() {
    if !enabled() {
        return;
    }
    let client = Telegram::new(
        "https://api.telegram.org",
        SecretString::new(env("NOKO_TELEGRAM_TOKEN")),
    )
    .unwrap();
    client.poll(None, 1).await.unwrap();
}

#[tokio::test]
#[ignore = "requires explicit live service opt-in and credentials"]
async fn live_discord_smoke() {
    if !enabled() {
        return;
    }
    let client = Discord::new(
        "https://discord.com/api/v10",
        SecretString::new(env("NOKO_DISCORD_TOKEN")),
        env("NOKO_DISCORD_CHANNEL"),
        DiscordFilters::new(false, false, false, None).unwrap(),
    )
    .unwrap();
    client.poll(None, 1).await.unwrap();
}

#[tokio::test]
#[ignore = "requires explicit live service opt-in and credentials"]
async fn live_slack_smoke() {
    if !enabled() {
        return;
    }
    let client = Slack::new(
        "https://slack.com/api",
        SecretString::new(env("NOKO_SLACK_TOKEN")),
        env("NOKO_SLACK_CHANNEL"),
    )
    .unwrap();
    client.poll(None, 1).await.unwrap();
}
