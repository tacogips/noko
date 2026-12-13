//! Owned SQL values for the Turso facade.
use super::SqlitexError;

/// A SQL parameter or result represented independently of the storage engine.
#[derive(Debug, Clone, PartialEq)]
pub enum SqlValue {
    Null,
    Int(i64),
    Real(f64),
    Text(String),
    Blob(Vec<u8>),
}

/// SQLite storage classes.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Type {
    Null,
    Integer,
    Real,
    Text,
    Blob,
}

/// An explicit SQL NULL parameter.
#[derive(Debug, Clone, Copy, Default)]
pub struct Null;

/// Converts a parameter into an owned SQL value.
pub trait ToSql {
    fn to_sql(&self) -> Result<SqlValue, SqlitexError>;
}

/// Converts an owned SQL result value to a Rust value.
pub trait FromSql: Sized {
    fn from_sql(value: &SqlValue) -> Result<Self, SqlitexError>;
}

impl FromSql for SqlValue {
    fn from_sql(value: &SqlValue) -> Result<Self, SqlitexError> {
        Ok(value.clone())
    }
}

impl<T: FromSql> FromSql for Option<T> {
    fn from_sql(value: &SqlValue) -> Result<Self, SqlitexError> {
        match value {
            SqlValue::Null => Ok(None),
            _ => T::from_sql(value).map(Some),
        }
    }
}

macro_rules! integer_results {
    ($($ty:ty),* $(,)?) => {$ (
        impl FromSql for $ty {
            fn from_sql(value: &SqlValue) -> Result<Self, SqlitexError> {
                match value {
                    SqlValue::Int(value) => Self::try_from(*value)
                        .map_err(|_| SqlitexError::IntegralValueOutOfRange(*value)),
                    _ => Err(SqlitexError::FromSqlConversionFailure("expected integer".into())),
                }
            }
        }
    )*};
}
integer_results!(i8, i16, i32, i64, u8, u16, u32, u64);

impl FromSql for f64 {
    fn from_sql(value: &SqlValue) -> Result<Self, SqlitexError> {
        match value {
            SqlValue::Real(value) => Ok(*value),
            SqlValue::Int(value) => Ok(*value as f64),
            _ => Err(SqlitexError::FromSqlConversionFailure(
                "expected numeric value".into(),
            )),
        }
    }
}

impl FromSql for String {
    fn from_sql(value: &SqlValue) -> Result<Self, SqlitexError> {
        match value {
            SqlValue::Text(value) => Ok(value.clone()),
            _ => Err(SqlitexError::FromSqlConversionFailure(
                "expected text".into(),
            )),
        }
    }
}

impl FromSql for Vec<u8> {
    fn from_sql(value: &SqlValue) -> Result<Self, SqlitexError> {
        match value {
            SqlValue::Blob(value) => Ok(value.clone()),
            _ => Err(SqlitexError::FromSqlConversionFailure(
                "expected blob".into(),
            )),
        }
    }
}

impl ToSql for SqlValue {
    fn to_sql(&self) -> Result<SqlValue, SqlitexError> {
        Ok(self.clone())
    }
}

impl<T: ToSql + ?Sized> ToSql for &T {
    fn to_sql(&self) -> Result<SqlValue, SqlitexError> {
        (*self).to_sql()
    }
}

impl<T: ToSql> ToSql for Option<T> {
    fn to_sql(&self) -> Result<SqlValue, SqlitexError> {
        self.as_ref().map_or(Ok(SqlValue::Null), ToSql::to_sql)
    }
}

impl ToSql for Null {
    fn to_sql(&self) -> Result<SqlValue, SqlitexError> {
        Ok(SqlValue::Null)
    }
}

macro_rules! integer_params {
    ($($ty:ty),* $(,)?) => {$ (
        impl ToSql for $ty {
            fn to_sql(&self) -> Result<SqlValue, SqlitexError> {
                Ok(SqlValue::Int(i64::from(*self)))
            }
        }
    )*};
}
integer_params!(i8, i16, i32, i64, u8, u16, u32);

impl ToSql for bool {
    fn to_sql(&self) -> Result<SqlValue, SqlitexError> {
        Ok(SqlValue::Int(i64::from(*self)))
    }
}

impl ToSql for f64 {
    fn to_sql(&self) -> Result<SqlValue, SqlitexError> {
        Ok(SqlValue::Real(*self))
    }
}

impl ToSql for str {
    fn to_sql(&self) -> Result<SqlValue, SqlitexError> {
        Ok(SqlValue::Text(self.to_owned()))
    }
}

impl ToSql for String {
    fn to_sql(&self) -> Result<SqlValue, SqlitexError> {
        self.as_str().to_sql()
    }
}

impl ToSql for [u8] {
    fn to_sql(&self) -> Result<SqlValue, SqlitexError> {
        Ok(SqlValue::Blob(self.to_vec()))
    }
}

impl ToSql for Vec<u8> {
    fn to_sql(&self) -> Result<SqlValue, SqlitexError> {
        self.as_slice().to_sql()
    }
}

/// A set of positional SQL parameters.
pub trait Params {
    fn into_values(self) -> Result<Vec<SqlValue>, SqlitexError>;
}

impl Params for () {
    fn into_values(self) -> Result<Vec<SqlValue>, SqlitexError> {
        Ok(Vec::new())
    }
}

impl Params for &[&dyn ToSql] {
    fn into_values(self) -> Result<Vec<SqlValue>, SqlitexError> {
        self.iter().map(|value| value.to_sql()).collect()
    }
}

impl<const N: usize> Params for [&dyn ToSql; N] {
    fn into_values(self) -> Result<Vec<SqlValue>, SqlitexError> {
        self.as_slice().into_values()
    }
}

/// An iterator-backed parameter set.
pub struct ParamsFromIter<I>(I);

/// Converts an iterator into a positional parameter set.
pub fn params_from_iter<I: IntoIterator>(iter: I) -> ParamsFromIter<I> {
    ParamsFromIter(iter)
}

impl<I> Params for ParamsFromIter<I>
where
    I: IntoIterator,
    I::Item: ToSql,
{
    fn into_values(self) -> Result<Vec<SqlValue>, SqlitexError> {
        self.0.into_iter().map(|value| value.to_sql()).collect()
    }
}

impl TryFrom<&SqlValue> for ::turso::core::Value {
    type Error = SqlitexError;

    fn try_from(value: &SqlValue) -> Result<Self, Self::Error> {
        Ok(match value {
            SqlValue::Null => Self::Null,
            SqlValue::Int(value) => Self::from_i64(*value),
            SqlValue::Real(value) => Self::from_f64(*value),
            SqlValue::Text(value) => Self::build_text(value.clone()),
            SqlValue::Blob(value) => {
                Self::from_slice(value).map_err(|error| SqlitexError::Driver(error.to_string()))?
            }
        })
    }
}

impl From<::turso::core::ValueRef<'_>> for SqlValue {
    fn from(value: ::turso::core::ValueRef<'_>) -> Self {
        use ::turso::core::{Numeric, ValueRef};
        match value {
            ValueRef::Null => Self::Null,
            ValueRef::Numeric(Numeric::Integer(value)) => Self::Int(value),
            ValueRef::Numeric(Numeric::Float(value)) => Self::Real(value.into()),
            ValueRef::Text(value) => Self::Text(value.as_str().to_owned()),
            ValueRef::Blob(value) => Self::Blob(value.to_vec()),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::{FromSql, Params, SqlValue, ToSql, params_from_iter};
    use ::turso::core::Value;

    #[test]
    fn empty_blob_is_not_null() {
        let value = Value::try_from(&SqlValue::Blob(Vec::new())).unwrap();
        assert!(matches!(value, Value::Blob(blob) if blob.is_empty()));
    }

    #[test]
    fn converts_parameters_without_losing_storage_class() {
        assert_eq!(None::<i64>.to_sql().unwrap(), SqlValue::Null);
        assert_eq!("hello".to_sql().unwrap(), SqlValue::Text("hello".into()));
        assert_eq!(Vec::<u8>::new().to_sql().unwrap(), SqlValue::Blob(vec![]));
        assert_eq!(true.to_sql().unwrap(), SqlValue::Int(1));
    }

    #[test]
    fn converts_results_and_rejects_invalid_values() {
        assert_eq!(Option::<i64>::from_sql(&SqlValue::Null).unwrap(), None);
        assert_eq!(i32::from_sql(&SqlValue::Int(42)).unwrap(), 42);
        assert!(u8::from_sql(&SqlValue::Int(256)).is_err());
        assert!(String::from_sql(&SqlValue::Blob(vec![])).is_err());
        assert_eq!(
            Vec::<u8>::from_sql(&SqlValue::Blob(vec![])).unwrap(),
            vec![]
        );
    }

    #[test]
    fn converts_parameter_sets() {
        let values = crate::turso::params![7_i64, "item"].into_values().unwrap();
        assert_eq!(
            values,
            vec![SqlValue::Int(7), SqlValue::Text("item".into())]
        );
        assert_eq!(
            params_from_iter([1_i64, 2]).into_values().unwrap(),
            vec![SqlValue::Int(1), SqlValue::Int(2)]
        );
        assert!(crate::turso::params![].into_values().unwrap().is_empty());
    }

    #[test]
    fn preserves_core_value_storage_class() {
        for original in [
            SqlValue::Null,
            SqlValue::Int(-5),
            SqlValue::Real(1.5),
            SqlValue::Text("hello".into()),
            SqlValue::Blob(vec![]),
        ] {
            let core = Value::try_from(&original).unwrap();
            assert_eq!(SqlValue::from(core.as_ref()), original);
        }
    }
}
