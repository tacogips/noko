//! Typed parity ledgers, scenarios, and evidence.
mod baseline;
mod case;
mod difference;
mod evidence;
mod inventory;
mod verdict;

pub use baseline::*;
pub use case::*;
pub use difference::*;
pub use evidence::*;
pub use inventory::*;
pub use verdict::*;

macro_rules! id_type {
    ($name:ident, $doc:literal) => {
        #[doc = $doc]
        #[derive(Debug, Clone, PartialEq, Eq, Hash, serde::Serialize, serde::Deserialize)]
        #[serde(transparent)]
        pub struct $name(pub String);
    };
}
id_type!(CaseId, "Scenario identifier.");
id_type!(InventoryId, "Inventory row identifier.");
id_type!(DifferenceId, "Intentional difference identifier.");

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn inventory_toml_round_trip_and_reject_unknown() {
        let input = r#"
id = "feature-example"
kind = "feature"
platforms = ["macos"]
scenarios = ["case-example"]
comparison = "exit-class"
wave = "after-impl11"
[upstream]
audit_id = "cli:example"
entry = "example"
[noko]
surface_op_id = "example"
entry = "example"
"#;
        let row: InventoryRow = toml::from_str(input).expect("parse inventory");
        let encoded = toml::to_string(&row).expect("serialize inventory");
        assert_eq!(row, toml::from_str(&encoded).expect("round trip inventory"));
        assert!(
            toml::from_str::<InventoryRow>(&input.replace("id =", "unexpected = 1\nid =")).is_err()
        );
        assert!(
            toml::from_str::<InventoryRow>(&input.replace("[noko]", "[noko]\nextra = 1")).is_err()
        );
    }

    #[test]
    fn case_and_verdict_json_round_trip_and_reject_unknown() {
        let input = r#"{"id":"case-example","products":["noko","riela"],"netguard":"proxy","steps":[{"kind":"cli","args":["--help"],"timeout_ms":1000}],"mocks":[],"normalize":[],"compare":[]}"#;
        let case: ParityCase = serde_json::from_str(input).expect("parse case");
        let json = serde_json::to_string(&case).expect("serialize case");
        assert_eq!(case, serde_json::from_str(&json).expect("round trip case"));
        assert!(
            serde_json::from_str::<ParityCase>(&input.replace(
                "\"timeout_ms\":1000",
                "\"timeout_ms\":1000,\"unexpected\":true"
            ))
            .is_err()
        );
        let verdict = ParityVerdict::Mismatch {
            field: "exit".into(),
            riela: 0.into(),
            noko: 1.into(),
        };
        let json = serde_json::to_string(&verdict).expect("serialize verdict");
        assert_eq!(
            verdict,
            serde_json::from_str(&json).expect("round trip verdict")
        );
    }

    #[test]
    fn baseline_toml_round_trip_and_reject_unknown() {
        let product = "version = \"1\"\nsource_rev = \"abc\"\ninventory_rev = \"def\"\nbinary_path = \"bin/tool\"\nsha256 = \"digest\"\nplatform = \"linux\"\n";
        let input = format!(
            "toolchain = \"rust\"\nfixture_tree = \"fixtures\"\n[noko]\nname = \"noko\"\n{product}[riela]\nname = \"riela\"\n{product}[[companions]]\nname = \"helper\"\n{product}[[reviewed_drift]]\ncommit = \"abc\"\ndisposition = \"reviewed\"\n"
        );
        let baseline: Baseline = toml::from_str(&input).expect("parse baseline");
        let encoded = toml::to_string(&baseline).expect("serialize baseline");
        assert_eq!(
            baseline,
            toml::from_str(&encoded).expect("round trip baseline")
        );
        for invalid in [
            format!("extra = 1\n{input}"),
            input.replace("[noko]", "[noko]\nextra = 1"),
            input.replace("[[reviewed_drift]]", "[[reviewed_drift]]\nextra = 1"),
        ] {
            assert!(toml::from_str::<Baseline>(&invalid).is_err());
        }
    }

    #[test]
    fn difference_toml_round_trip_and_reject_unknown() {
        let input = "id = \"diff\"\ncase_ids = [\"case\"]\nclass = \"d25-superseded\"\ndecision_ref = \"D25\"\norigin = \"upstream\"\nreason = \"changed\"\ntest = \"case\"\ncloses_by = \"later\"\n[expected_noko]\nexit = 0\nerror_class = \"none\"\nstdout_contract = \"ok\"\n";
        for source in [
            input.to_string(),
            input.replace("closes_by = \"later\"\n", ""),
        ] {
            let difference: Difference = toml::from_str(&source).expect("parse difference");
            let encoded = toml::to_string(&difference).expect("serialize difference");
            assert_eq!(
                difference,
                toml::from_str(&encoded).expect("round trip difference")
            );
        }
        assert!(toml::from_str::<Difference>(&format!("extra = 1\n{input}")).is_err());
        assert!(
            toml::from_str::<Difference>(
                &input.replace("[expected_noko]", "[expected_noko]\nextra = 1")
            )
            .is_err()
        );
    }

    #[test]
    fn evidence_json_round_trip_and_reject_unknown() {
        let input = r#"{"case_id":"case","product":"noko","binary_sha256":"digest","steps":[{"exit":0,"stdout":"ok","stderr":"","events":[{"event":"start"}],"api_responses":[],"fs_snapshot":{},"mock_trace":[],"exec_log":[],"egress_log":[]}]}"#;
        let evidence: CaseEvidence = serde_json::from_str(input).expect("parse evidence");
        let encoded = serde_json::to_string(&evidence).expect("serialize evidence");
        assert_eq!(
            evidence,
            serde_json::from_str(&encoded).expect("round trip evidence")
        );
        let step = &evidence.steps[0];
        let encoded_step = serde_json::to_string(step).expect("serialize step evidence");
        assert_eq!(
            *step,
            serde_json::from_str(&encoded_step).expect("round trip step evidence")
        );
        assert!(
            serde_json::from_str::<CaseEvidence>(
                &input.replace("\"case_id\"", "\"extra\":1,\"case_id\"")
            )
            .is_err()
        );
        assert!(
            serde_json::from_str::<StepEvidence>(
                &encoded_step.replace("\"exit\"", "\"extra\":1,\"exit\"")
            )
            .is_err()
        );
    }

    #[test]
    fn every_step_variant_json_round_trips_with_expected_tag() {
        let steps = [
            r#"{"kind":"cli","args":["help"],"timeout_ms":1}"#,
            r#"{"kind":"daemon-start","args":[],"timeout_ms":2,"ready_file":"ready","port":1234}"#,
            r#"{"kind":"http","method":"GET","url":"http://localhost","body":null,"timeout_ms":3}"#,
            r#"{"kind":"graphql","url":"http://localhost","query":"query","timeout_ms":4}"#,
            r#"{"kind":"signal","signal":"TERM","timeout_ms":5}"#,
            r#"{"kind":"restart","timeout_ms":6}"#,
            r#"{"kind":"wait","timeout_ms":7}"#,
            r#"{"kind":"fs-snapshot","paths":["state"],"timeout_ms":8}"#,
        ];
        for input in steps {
            let step: Step = serde_json::from_str(input).expect("parse step");
            let value = serde_json::to_value(&step).expect("serialize step");
            assert_eq!(
                value,
                serde_json::from_str::<serde_json::Value>(input).expect("parse expected JSON")
            );
            assert_eq!(
                step,
                serde_json::from_value(value).expect("round trip step")
            );
        }
        assert!(
            serde_json::from_str::<Step>(
                r#"{"kind":"graph-ql","url":"http://localhost","query":"query","timeout_ms":4}"#
            )
            .is_err()
        );
    }

    #[test]
    fn case_and_verdict_reject_unknown_fields_and_enum_values() {
        let case = r#"{"id":"case","products":[],"netguard":"proxy","steps":[{"kind":"cli","args":[],"timeout_ms":1}],"mocks":[],"normalize":[],"compare":[]}"#;
        assert!(
            serde_json::from_str::<ParityCase>(&case.replace("\"id\"", "\"extra\":1,\"id\""))
                .is_err()
        );
        assert!(serde_json::from_str::<ParityCase>(&case.replace("\"cli\"", "\"bogus\"")).is_err());
        assert!(
            serde_json::from_str::<ParityVerdict>(
                r#"{"status":"mismatch","field":"exit","riela":0,"noko":1,"extra":true}"#
            )
            .is_err()
        );
    }
}
