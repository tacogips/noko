//! Inbound chat messages and polling interfaces.
use crate::ChatError;
use std::{future::Future, pin::Pin};

/// A normalized inbound message and its platform cursor.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct InboundMessage {
    pub platform: String,
    pub channel: String,
    pub message_id: String,
    pub author_id: String,
    pub author_is_bot: bool,
    pub text: String,
    /// Discord and Slack use platform user IDs. Telegram uses numeric IDs for
    /// text mentions and literal `@username` strings for username mentions.
    pub mentions: Vec<String>,
    pub cursor: String,
}

/// Future returned by an inbound poll.
pub type PollFuture<'a> = Pin<
    Box<dyn Future<Output = Result<(Vec<InboundMessage>, Option<String>), ChatError>> + Send + 'a>,
>;

/// Polls messages in chronological order, with at most `limit` results.
/// A first poll without a cursor establishes a current watermark and returns no
/// historical messages. A zero limit performs no request and preserves the cursor.
pub trait ChatPoller: Send + Sync {
    fn poll<'a>(&'a self, cursor: Option<&'a str>, limit: usize) -> PollFuture<'a>;
}

/// Discord filtering settings, validated before use.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DiscordFilters {
    ignore_bots: bool,
    ignore_self: bool,
    require_mention: bool,
    bot_application_id: Option<String>,
}

impl DiscordFilters {
    /// Creates a validated filter configuration.
    pub fn new(
        ignore_bots: bool,
        ignore_self: bool,
        require_mention: bool,
        bot_application_id: Option<String>,
    ) -> Result<Self, ChatError> {
        let filters = Self {
            ignore_bots,
            ignore_self,
            require_mention,
            bot_application_id,
        };
        filters.validate()?;
        Ok(filters)
    }

    /// Checks the application identifier needed by self and mention filtering.
    pub fn validate(&self) -> Result<(), ChatError> {
        if (self.ignore_self || self.require_mention)
            && self.bot_application_id.as_deref().is_none_or(str::is_empty)
        {
            return Err(ChatError::MissingBotApplicationId);
        }
        Ok(())
    }

    /// Determines whether a normalized Discord message passes these filters.
    #[must_use]
    pub fn accepts(&self, message: &InboundMessage) -> bool {
        if self.validate().is_err() || (self.ignore_bots && message.author_is_bot) {
            return false;
        }
        let bot_id = self.bot_application_id.as_deref();
        if self.ignore_self && bot_id == Some(message.author_id.as_str()) {
            return false;
        }
        !self.require_mention || bot_id.is_some_and(|id| message.mentions.iter().any(|m| m == id))
    }
}
