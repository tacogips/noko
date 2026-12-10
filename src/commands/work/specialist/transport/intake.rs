use super::{Inbound, MatrixIntake, RemoteError};
use noko_specialist::{
    status_reply,
    store::{SpecialistError, SqliteSpecialistStore},
};
use noko_store_sqlite::Tx;

#[derive(Debug)]
pub(crate) enum IntakeError {
    Remote(RemoteError),
    Store(SpecialistError),
}
impl From<SpecialistError> for IntakeError {
    fn from(value: SpecialistError) -> Self {
        Self::Store(value)
    }
}
impl MatrixIntake<'_> {
    /// The caller decides acceptance inside the same transaction that advances the cursor.
    pub async fn poll_and_accept(
        &self,
        store: &SqliteSpecialistStore<'_>,
        mut accept: impl FnMut(&mut Tx<'_>, &Inbound) -> Result<(), SpecialistError>,
    ) -> Result<usize, IntakeError> {
        let old = store.immediate(|tx| Ok(status_reply::get_cursor_tx(tx, "matrix")?))?;
        let page = self
            .poll(old.as_deref())
            .await
            .map_err(IntakeError::Remote)?;
        store
            .immediate(|tx| {
                if status_reply::get_cursor_tx(tx, "matrix")? != old {
                    return Err(SpecialistError::Conflict(
                        "Matrix cursor changed during intake".into(),
                    ));
                }
                for event in &page.events {
                    accept(tx, event)?;
                }
                if let Some(cursor) = &page.next_batch {
                    status_reply::set_cursor_tx(tx, "matrix", cursor)?;
                }
                Ok(page.events.len())
            })
            .map_err(IntakeError::Store)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::commands::work::specialist::transport::{
        HttpRequest, HttpResponse, MatrixAuth, SpecialistHttpTransport,
    };
    use std::{future::Future, pin::Pin};
    struct Stub;
    impl SpecialistHttpTransport for Stub {
        fn send<'a>(
            &'a self,
            _: HttpRequest,
        ) -> Pin<Box<dyn Future<Output = Result<HttpResponse, ()>> + Send + 'a>> {
            Box::pin(async {
                Ok(HttpResponse { status: 200, retry_after: None, body: br#"{"next_batch":"new","rooms":{"join":{"room":{"timeline":{"events":[{"type":"m.room.message","event_id":"$one","sender":"actor","content":{"body":"hello"}}]}}}}}"#.to_vec() })
            })
        }
    }
    struct NoCursor;
    impl SpecialistHttpTransport for NoCursor {
        fn send<'a>(
            &'a self,
            _: HttpRequest,
        ) -> Pin<Box<dyn Future<Output = Result<HttpResponse, ()>> + Send + 'a>> {
            Box::pin(async {
                Ok(HttpResponse {
                    status: 200,
                    retry_after: None,
                    body: br#"{}"#.to_vec(),
                })
            })
        }
    }
    struct Unauthorized;
    impl SpecialistHttpTransport for Unauthorized {
        fn send<'a>(
            &'a self,
            _: HttpRequest,
        ) -> Pin<Box<dyn Future<Output = Result<HttpResponse, ()>> + Send + 'a>> {
            Box::pin(async {
                Ok(HttpResponse {
                    status: 401,
                    retry_after: None,
                    body: Vec::new(),
                })
            })
        }
    }
    #[tokio::test]
    async fn cursor_advances_only_when_all_events_are_accepted() {
        let root = tempfile::tempdir().unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
        }
        let db = noko_store_sqlite::SqliteStore::from_database(
            noko_store_sqlite::schema::open(&root.path().canonicalize().unwrap()).unwrap(),
        );
        let store = SqliteSpecialistStore::new(&db);
        store.init_schema().unwrap();
        store
            .immediate(|tx| {
                status_reply::set_cursor_tx(tx, "matrix", "old")?;
                Ok(())
            })
            .unwrap();
        let auth = MatrixAuth {
            homeserver: url::Url::parse("https://example.invalid").unwrap(),
            token: "invented-secret".into(),
            room_id: "room".into(),
            account_id: "account".into(),
            local_user_id: "self".into(),
        };
        let intake = MatrixIntake {
            auth: &auth,
            transport: &Stub,
        };
        let error = intake
            .poll_and_accept(&store, |_, _| Err(SpecialistError::InvalidTransition))
            .await
            .unwrap_err();
        assert!(!format!("{error:?}").contains(&auth.token));
        assert_eq!(
            store
                .immediate(|tx| Ok(status_reply::get_cursor_tx(tx, "matrix")?))
                .unwrap()
                .as_deref(),
            Some("old")
        );
        assert_eq!(
            intake.poll_and_accept(&store, |_, _| Ok(())).await.unwrap(),
            1
        );
        assert_eq!(
            store
                .immediate(|tx| Ok(status_reply::get_cursor_tx(tx, "matrix")?))
                .unwrap()
                .as_deref(),
            Some("new")
        );
        let no_cursor = MatrixIntake {
            auth: &auth,
            transport: &NoCursor,
        };
        assert_eq!(
            no_cursor
                .poll_and_accept(&store, |_, _| Ok(()))
                .await
                .unwrap(),
            0
        );
        assert_eq!(
            store
                .immediate(|tx| Ok(status_reply::get_cursor_tx(tx, "matrix")?))
                .unwrap()
                .as_deref(),
            Some("new")
        );
        let unauthorized = MatrixIntake {
            auth: &auth,
            transport: &Unauthorized,
        };
        let error = unauthorized
            .poll_and_accept(&store, |_, _| Ok(()))
            .await
            .unwrap_err();
        assert!(!format!("{error:?}").contains(&auth.token));
    }
}
