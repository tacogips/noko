//! Typed access to a SQL result row.
use super::{FromSql, SqlValue, SqlitexError};

/// A borrowed SQL result row and its column names.
pub struct Row<'row> {
    values: &'row [SqlValue],
    names: &'row [String],
}

impl<'row> Row<'row> {
    /// Constructs a row view from values and column names.
    pub fn new(values: &'row [SqlValue], names: &'row [String]) -> Self {
        Self { values, names }
    }

    /// Returns a typed value by column index or name.
    pub fn get<I: RowIndex, T: FromSql>(&self, index: I) -> Result<T, SqlitexError> {
        T::from_sql(self.get_ref(index)?)
    }

    /// Returns a value without converting it.
    pub fn get_ref<I: RowIndex>(&self, index: I) -> Result<&SqlValue, SqlitexError> {
        let index = index.index(self.names)?;
        self.values.get(index).ok_or_else(|| {
            SqlitexError::InvalidQuery(format!("column index out of range: {index}"))
        })
    }
}

/// Resolves a row column by numeric index or name.
pub trait RowIndex {
    fn index(self, names: &[String]) -> Result<usize, SqlitexError>;
}

impl RowIndex for usize {
    fn index(self, _names: &[String]) -> Result<usize, SqlitexError> {
        Ok(self)
    }
}

impl RowIndex for &str {
    fn index(self, names: &[String]) -> Result<usize, SqlitexError> {
        names
            .iter()
            .position(|name| name.eq_ignore_ascii_case(self))
            .ok_or_else(|| SqlitexError::InvalidQuery(format!("unknown column: {self}")))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn resolves_columns_and_rejects_invalid_access() {
        let values = [SqlValue::Int(42), SqlValue::Text("value".into())];
        let names = ["id".into(), "name".into()];
        let row = Row::new(&values, &names);
        assert_eq!(row.get::<_, i64>(0).unwrap(), 42);
        assert_eq!(row.get::<_, String>("NAME").unwrap(), "value");
        assert!(row.get::<_, i64>(2).is_err());
        assert!(row.get::<_, i64>("missing").is_err());
        assert!(row.get::<_, i64>("name").is_err());
    }
}
