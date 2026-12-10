use crate::utilities::typesafe::unique_map;
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use std::collections::BTreeMap;

pub type QuestionKey = String;
#[derive(Clone, Debug, Serialize)]
pub struct DecisionsRequest {
    pub model: String,
    pub state: State,
    #[serde(deserialize_with = "unique_map")]
    pub questions: BTreeMap<QuestionKey, Question>,
    #[serde(
        default,
        deserialize_with = "unique_map",
        skip_serializing_if = "BTreeMap::is_empty"
    )]
    pub assets: BTreeMap<String, Asset>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub provider: Option<Value>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub session_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub trace: Option<Value>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub user: Option<String>,
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct RawRequest {
    model: String,
    state: State,
    #[serde(deserialize_with = "unique_map")]
    questions: BTreeMap<QuestionKey, Question>,
    #[serde(default, deserialize_with = "unique_map")]
    assets: BTreeMap<String, Asset>,
    #[serde(default)]
    provider: Option<Value>,
    #[serde(default)]
    session_id: Option<String>,
    #[serde(default)]
    trace: Option<Value>,
    #[serde(default)]
    user: Option<String>,
}
impl<'de> Deserialize<'de> for DecisionsRequest {
    fn deserialize<D: serde::Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        let value = UniqueValue::deserialize(d)?.0;
        let r: RawRequest = serde_json::from_value(value).map_err(serde::de::Error::custom)?;
        Ok(Self {
            model: r.model,
            state: r.state,
            questions: r.questions,
            assets: r.assets,
            provider: r.provider,
            session_id: r.session_id,
            trace: r.trace,
            user: r.user,
        })
    }
}
/// JSON value that rejects repeated keys at every nesting level.
pub(crate) struct UniqueValue(pub Value);
impl<'de> Deserialize<'de> for UniqueValue {
    fn deserialize<D: serde::Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        struct Visitor;
        impl<'de> serde::de::Visitor<'de> for Visitor {
            type Value = UniqueValue;
            fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                f.write_str("JSON with unique object keys")
            }
            fn visit_bool<E: serde::de::Error>(self, v: bool) -> Result<Self::Value, E> {
                Ok(UniqueValue(Value::Bool(v)))
            }
            fn visit_i64<E: serde::de::Error>(self, v: i64) -> Result<Self::Value, E> {
                Ok(UniqueValue(v.into()))
            }
            fn visit_u64<E: serde::de::Error>(self, v: u64) -> Result<Self::Value, E> {
                Ok(UniqueValue(v.into()))
            }
            fn visit_f64<E: serde::de::Error>(self, v: f64) -> Result<Self::Value, E> {
                serde_json::Number::from_f64(v)
                    .map(|n| UniqueValue(Value::Number(n)))
                    .ok_or_else(|| E::custom("invalid number"))
            }
            fn visit_str<E: serde::de::Error>(self, v: &str) -> Result<Self::Value, E> {
                Ok(UniqueValue(v.into()))
            }
            fn visit_string<E: serde::de::Error>(self, v: String) -> Result<Self::Value, E> {
                Ok(UniqueValue(v.into()))
            }
            fn visit_none<E: serde::de::Error>(self) -> Result<Self::Value, E> {
                Ok(UniqueValue(Value::Null))
            }
            fn visit_unit<E: serde::de::Error>(self) -> Result<Self::Value, E> {
                Ok(UniqueValue(Value::Null))
            }
            fn visit_some<D: serde::Deserializer<'de>>(
                self,
                d: D,
            ) -> Result<Self::Value, D::Error> {
                UniqueValue::deserialize(d)
            }
            fn visit_seq<A: serde::de::SeqAccess<'de>>(
                self,
                mut a: A,
            ) -> Result<Self::Value, A::Error> {
                let mut values = Vec::new();
                while let Some(v) = a.next_element::<UniqueValue>()? {
                    values.push(v.0);
                }
                Ok(UniqueValue(Value::Array(values)))
            }
            fn visit_map<A: serde::de::MapAccess<'de>>(
                self,
                mut a: A,
            ) -> Result<Self::Value, A::Error> {
                let mut values = Map::new();
                while let Some((k, v)) = a.next_entry::<String, UniqueValue>()? {
                    if values.insert(k, v.0).is_some() {
                        return Err(serde::de::Error::custom("duplicate map key"));
                    }
                }
                Ok(UniqueValue(Value::Object(values)))
            }
        }
        d.deserialize_any(Visitor)
    }
}
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(untagged)]
pub enum State {
    Text(String),
    Object(Map<String, Value>),
    Parts(Vec<StatePart>),
}
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(untagged)]
pub enum StatePart {
    Text(String),
    Image(ImagePart),
}
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ImagePart {
    #[serde(rename = "type")]
    pub kind: ImageType,
    pub image_url: ImageUrl,
}
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ImageType {
    ImageUrl,
}
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ImageUrl {
    pub url: String,
}
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "lowercase", deny_unknown_fields)]
pub enum Question {
    Noul {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        instructions: Option<Value>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        criteria: Option<NoulCriteria>,
    },
    Choice {
        #[serde(deserialize_with = "unique_map")]
        criteria: BTreeMap<String, Value>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        instructions: Option<Value>,
    },
    Score {
        criteria: Vec<Value>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        instructions: Option<Value>,
    },
    Box {
        instructions: Value,
    },
}
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct NoulCriteria {
    #[serde(rename = "true")]
    pub yes: Value,
    #[serde(rename = "false")]
    pub no: Value,
}
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Asset {
    #[serde(rename = "type", default, skip_serializing_if = "Option::is_none")]
    pub kind: Option<AssetType>,
    pub format: String,
    pub data_base64: String,
}
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum AssetType {
    Image,
}
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "lowercase")]
pub enum Answer {
    Noul {
        noul: f64,
        #[serde(default)]
        confidence: Option<f64>,
    },
    Choice {
        choice: String,
        #[serde(default, deserialize_with = "optional_map")]
        probabilities: Option<BTreeMap<String, f64>>,
        #[serde(default)]
        confidence: Option<f64>,
    },
    Score {
        score: f64,
        #[serde(default, deserialize_with = "optional_map")]
        probabilities: Option<BTreeMap<String, f64>>,
        #[serde(default, deserialize_with = "optional_map")]
        legend: Option<BTreeMap<String, Value>>,
        #[serde(default)]
        confidence: Option<f64>,
    },
    Box {
        #[serde(rename = "box")]
        bounds: Bounds,
        #[serde(default)]
        confidence: Option<f64>,
    },
    Refusal,
}
fn optional_map<'de, D, V>(d: D) -> Result<Option<BTreeMap<String, V>>, D::Error>
where
    D: serde::Deserializer<'de>,
    V: Deserialize<'de>,
{
    struct MapVisitor<V>(std::marker::PhantomData<V>);
    impl<'de, V: Deserialize<'de>> serde::de::Visitor<'de> for MapVisitor<V> {
        type Value = Option<BTreeMap<String, V>>;
        fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
            f.write_str("an optional map")
        }
        fn visit_none<E: serde::de::Error>(self) -> Result<Self::Value, E> {
            Ok(None)
        }
        fn visit_unit<E: serde::de::Error>(self) -> Result<Self::Value, E> {
            Ok(None)
        }
        fn visit_some<D: serde::Deserializer<'de>>(self, d: D) -> Result<Self::Value, D::Error> {
            unique_map(d).map(Some)
        }
    }
    d.deserialize_option(MapVisitor(std::marker::PhantomData))
}
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Bounds {
    pub top: f64,
    pub bottom: f64,
    pub left: f64,
    pub right: f64,
}
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Usage {
    pub input_tokens: u64,
    pub output_tokens: u64,
    #[serde(default)]
    pub cost: Option<f64>,
    #[serde(default)]
    pub is_byok: Option<bool>,
    #[serde(default)]
    pub input_tokens_details: Option<Value>,
    #[serde(default)]
    pub cost_details: Option<Value>,
}
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct UrlCitation {
    #[serde(rename = "type")]
    pub kind: String,
    pub url_citation: Citation,
}
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Citation {
    pub url: String,
    #[serde(default)]
    pub title: Option<String>,
    #[serde(default)]
    pub content: Option<String>,
}
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct DecisionsResult {
    #[serde(default)]
    pub id: Option<String>,
    pub model: String,
    #[serde(skip)]
    /// Full model slug returned by the provider, including any dated revision.
    pub resolved_model_family: String,
    #[serde(deserialize_with = "unique_map")]
    pub answers: BTreeMap<String, Answer>,
    pub usage: Usage,
    #[serde(default)]
    pub provider: Option<String>,
    #[serde(default)]
    pub annotations: Vec<UrlCitation>,
}
