use async_graphql::async_trait::async_trait;
use noko_graphql::{Scope, operator::InstanceControlHost, operator_test_execute};
use serde_json::{Value, json};
use std::sync::{Arc, Mutex};

#[derive(Default)]
struct Host(Mutex<Vec<(String, String)>>);
#[async_trait]
impl InstanceControlHost for Host {
    async fn control(&self, owner: &str, op: &str, input: Value) -> Result<Value, String> {
        self.0.lock().unwrap().push((owner.into(), op.into()));
        Ok(json!({"owner": owner, "operation": op, "input": input}))
    }
}

#[tokio::test]
async fn operator_scope_and_authenticated_owner() {
    let query = r#"mutation { instanceRun(input: {identity: "demo"}) }"#;
    for (scope, authenticated, accepted) in [
        (Scope::Read, true, false),
        (Scope::Operate, false, false),
        (Scope::Operate, true, true),
        (Scope::Admin, true, true),
    ] {
        let host = Arc::new(Host::default());
        let result =
            operator_test_execute(host.clone(), scope, authenticated, "alice", query).await;
        assert_eq!(result.errors.is_empty(), accepted, "{:?}", result.errors);
        let calls = host.0.lock().unwrap();
        assert_eq!(calls.len(), usize::from(accepted));
        if accepted {
            assert_eq!(calls[0], ("alice".into(), "instance.run".into()));
            let data = result.data.into_json().unwrap();
            assert_eq!(data["instanceRun"]["owner"], "alice");
            assert_eq!(data["instanceRun"]["operation"], "instance.run");
        }
    }
}
