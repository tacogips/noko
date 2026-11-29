//! Request construction for common post and social mutations.
//!
//! The caller supplies an authenticated, redirect-refusing transport. Each
//! mutation is dispatched once; workflow retries belong to the caller.

use serde_json::{Value, json};
use std::io;

/// A mutation whose required parameters are already separated from a document.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Mutation {
    CreatePost { text: String },
    ReplyToPost { text: String, post_id: String },
    QuotePost { text: String, post_id: String },
    DeletePost { post_id: String },
    Repost { user_id: String, post_id: String },
    Unrepost { user_id: String, post_id: String },
    Bookmark { user_id: String, post_id: String },
    RemoveBookmark { user_id: String, post_id: String },
    Like { user_id: String, post_id: String },
    Unlike { user_id: String, post_id: String },
    Follow { user_id: String, target_id: String },
    Unfollow { user_id: String, target_id: String },
    Mute { user_id: String, target_id: String },
    Unmute { user_id: String, target_id: String },
}

/// Outbound request without credentials; the transport owns authentication.
#[derive(Debug, Clone, PartialEq)]
pub struct MutationRequest {
    pub method: &'static str,
    pub path: String,
    pub body: Option<Value>,
}

/// Transport must refuse redirects and must not retry writes.
pub trait MutationTransport {
    fn execute(&mut self, request: MutationRequest) -> io::Result<Value>;
}

fn id(value: &str) -> io::Result<&str> {
    if value.is_empty() || !value.bytes().all(|byte| byte.is_ascii_digit()) {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "invalid identifier",
        ));
    }
    Ok(value)
}

fn text(value: &str) -> io::Result<&str> {
    if value.trim().is_empty() {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "empty post text",
        ));
    }
    Ok(value)
}

fn scoped(
    user: &str,
    target: &str,
    suffix: &str,
    key: &str,
    add: bool,
) -> io::Result<MutationRequest> {
    let user = id(user)?;
    let target = id(target)?;
    let base = format!("/2/users/{user}/{suffix}");
    Ok(if add {
        MutationRequest {
            method: "POST",
            path: base,
            body: Some(json!({ key: target })),
        }
    } else {
        MutationRequest {
            method: "DELETE",
            path: format!("{base}/{target}"),
            body: None,
        }
    })
}

impl Mutation {
    /// Build the provider request without performing I/O.
    pub fn request(&self) -> io::Result<MutationRequest> {
        use Mutation::*;
        match self {
            CreatePost { text: value } => Ok(MutationRequest {
                method: "POST",
                path: "/2/tweets".into(),
                body: Some(json!({"text": text(value)?})),
            }),
            ReplyToPost {
                text: value,
                post_id,
            } => Ok(MutationRequest {
                method: "POST",
                path: "/2/tweets".into(),
                body: Some(
                    json!({"text": text(value)?, "reply": {"in_reply_to_tweet_id": id(post_id)?}}),
                ),
            }),
            QuotePost {
                text: value,
                post_id,
            } => Ok(MutationRequest {
                method: "POST",
                path: "/2/tweets".into(),
                body: Some(json!({"text": text(value)?, "quote_tweet_id": id(post_id)?})),
            }),
            DeletePost { post_id } => Ok(MutationRequest {
                method: "DELETE",
                path: format!("/2/tweets/{}", id(post_id)?),
                body: None,
            }),
            Repost { user_id, post_id } => scoped(user_id, post_id, "retweets", "tweet_id", true),
            Unrepost { user_id, post_id } => {
                scoped(user_id, post_id, "retweets", "tweet_id", false)
            }
            Bookmark { user_id, post_id } => {
                scoped(user_id, post_id, "bookmarks", "tweet_id", true)
            }
            RemoveBookmark { user_id, post_id } => {
                scoped(user_id, post_id, "bookmarks", "tweet_id", false)
            }
            Like { user_id, post_id } => scoped(user_id, post_id, "likes", "tweet_id", true),
            Unlike { user_id, post_id } => scoped(user_id, post_id, "likes", "tweet_id", false),
            Follow { user_id, target_id } => {
                scoped(user_id, target_id, "following", "target_user_id", true)
            }
            Unfollow { user_id, target_id } => {
                scoped(user_id, target_id, "following", "target_user_id", false)
            }
            Mute { user_id, target_id } => {
                scoped(user_id, target_id, "muting", "target_user_id", true)
            }
            Unmute { user_id, target_id } => {
                scoped(user_id, target_id, "muting", "target_user_id", false)
            }
        }
    }

    /// Dispatch exactly once after validation.
    pub fn execute<T: MutationTransport>(&self, transport: &mut T) -> io::Result<Value> {
        transport.execute(self.request()?)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[derive(Default)]
    struct Recorder {
        requests: Vec<MutationRequest>,
        fail: bool,
    }
    impl MutationTransport for Recorder {
        fn execute(&mut self, request: MutationRequest) -> io::Result<Value> {
            self.requests.push(request);
            if self.fail {
                Err(io::Error::other("network"))
            } else {
                Ok(json!({"data": {}}))
            }
        }
    }
    #[test]
    fn maps_post_and_social_requests() {
        let reply = Mutation::ReplyToPost {
            text: "hi".into(),
            post_id: "123".into(),
        }
        .request()
        .unwrap();
        assert_eq!(reply.path, "/2/tweets");
        assert_eq!(
            reply.body.unwrap(),
            json!({"text":"hi","reply":{"in_reply_to_tweet_id":"123"}})
        );
        let follow = Mutation::Follow {
            user_id: "12".into(),
            target_id: "34".into(),
        }
        .request()
        .unwrap();
        assert_eq!(follow.method, "POST");
        assert_eq!(follow.path, "/2/users/12/following");
        assert_eq!(follow.body.unwrap(), json!({"target_user_id":"34"}));
        let unlike = Mutation::Unlike {
            user_id: "12".into(),
            post_id: "34".into(),
        }
        .request()
        .unwrap();
        assert_eq!(unlike.path, "/2/users/12/likes/34");
        assert_eq!(unlike.method, "DELETE");
    }
    #[test]
    fn rejects_bad_id_before_dispatch_and_never_retries() {
        let mut recorder = Recorder::default();
        assert!(
            Mutation::DeletePost {
                post_id: "../x".into()
            }
            .execute(&mut recorder)
            .is_err()
        );
        assert!(recorder.requests.is_empty());
        recorder.fail = true;
        assert!(
            Mutation::DeletePost {
                post_id: "123".into()
            }
            .execute(&mut recorder)
            .is_err()
        );
        assert_eq!(recorder.requests.len(), 1);
    }
}
