//! Synchronous prepared statements and streaming result rows.
use std::{marker::PhantomData, num::NonZeroUsize, sync::Arc};

use tokio_util::sync::CancellationToken;
use turso::core::{Connection as CoreConnection, Statement as CoreStatement, StepResult, Value};

use super::{Params, Row, SqlValue, SqlitexError};

/// A prepared statement associated with a connection.
pub struct Statement<'conn> {
    inner: CoreStatement,
    connection: Arc<CoreConnection>,
    cancel: CancellationToken,
    names: Vec<String>,
    _connection: PhantomData<&'conn CoreConnection>,
}

/// Prepared statements use the same implementation whether cached or not.
pub type CachedStatement<'conn> = Statement<'conn>;

impl<'conn> Statement<'conn> {
    pub(crate) fn new(
        inner: CoreStatement,
        connection: Arc<CoreConnection>,
        cancel: CancellationToken,
    ) -> Self {
        let names = (0..inner.num_columns())
            .map(|index| inner.get_column_name(index).into_owned())
            .collect();
        Self {
            inner,
            connection,
            cancel,
            names,
            _connection: PhantomData,
        }
    }

    fn bind<P: Params>(&mut self, params: P) -> Result<(), SqlitexError> {
        if self.cancel.is_cancelled() {
            return Err(SqlitexError::Cancelled);
        }
        self.inner.reset()?;
        self.inner.clear_bindings();
        for (index, value) in params.into_values()?.iter().enumerate() {
            let index = NonZeroUsize::new(index + 1).expect("one-based parameter index");
            self.inner.bind_at(index, Value::try_from(value)?)?;
        }
        Ok(())
    }

    fn step(&mut self) -> Result<bool, SqlitexError> {
        loop {
            if self.cancel.is_cancelled() {
                return Err(SqlitexError::Cancelled);
            }
            match self.inner.step()? {
                StepResult::Row => return Ok(true),
                StepResult::Done => return Ok(false),
                StepResult::Interrupt => return Err(SqlitexError::Cancelled),
                StepResult::Busy => return Err(SqlitexError::Busy),
                StepResult::IO | StepResult::Yield | StepResult::Sleep { .. } => {
                    self.inner._io().step()?
                }
            }
        }
    }

    /// Executes a statement that returns no rows.
    pub fn execute<P: Params>(&mut self, params: P) -> Result<usize, SqlitexError> {
        self.bind(params)?;
        if self.step()? {
            return Err(SqlitexError::InvalidQuery("execute returned a row".into()));
        }
        usize::try_from(self.connection.changes())
            .map_err(|_| SqlitexError::Driver("invalid changes count".into()))
    }

    /// Runs a query and streams its rows.
    pub fn query<P: Params>(&mut self, params: P) -> Result<Rows<'_, 'conn>, SqlitexError> {
        self.bind(params)?;
        Ok(Rows {
            statement: self,
            values: Vec::new(),
            done: false,
        })
    }

    /// Maps the first result row, returning an error when no row exists.
    pub fn query_row<P: Params, T, F>(&mut self, params: P, f: F) -> Result<T, SqlitexError>
    where
        F: FnOnce(&Row<'_>) -> Result<T, SqlitexError>,
    {
        let mut rows = self.query(params)?;
        match rows.next()? {
            Some(row) => f(&row),
            None => Err(SqlitexError::QueryReturnedNoRows),
        }
    }

    /// Maps each result row lazily.
    pub fn query_map<P: Params, T, F>(
        &mut self,
        params: P,
        f: F,
    ) -> Result<MappedRows<'_, 'conn, F>, SqlitexError>
    where
        F: FnMut(&Row<'_>) -> Result<T, SqlitexError>,
    {
        Ok(MappedRows {
            rows: self.query(params)?,
            f,
        })
    }
}

/// A streaming cursor over a prepared statement.
pub struct Rows<'stmt, 'conn> {
    statement: &'stmt mut Statement<'conn>,
    values: Vec<SqlValue>,
    done: bool,
}

impl Rows<'_, '_> {
    /// Advances to the next row, borrowing it until the next advance.
    pub fn next(&mut self) -> Result<Option<Row<'_>>, SqlitexError> {
        if self.done {
            return Ok(None);
        }
        if !self.statement.step()? {
            self.done = true;
            return Ok(None);
        }
        let row = self
            .statement
            .inner
            .row()
            .ok_or_else(|| SqlitexError::Driver("missing result row".into()))?;
        self.values = row
            .get_values()
            .map(|value| SqlValue::from(value.as_ref()))
            .collect();
        Ok(Some(Row::new(&self.values, &self.statement.names)))
    }
}

impl Drop for Rows<'_, '_> {
    fn drop(&mut self) {
        self.statement.inner.reset_best_effort();
    }
}

/// An iterator applying a mapping function to each streamed row.
pub struct MappedRows<'stmt, 'conn, F> {
    rows: Rows<'stmt, 'conn>,
    f: F,
}

impl<T, F> Iterator for MappedRows<'_, '_, F>
where
    F: FnMut(&Row<'_>) -> Result<T, SqlitexError>,
{
    type Item = Result<T, SqlitexError>;
    fn next(&mut self) -> Option<Self::Item> {
        match self.rows.next() {
            Ok(Some(row)) => Some((self.f)(&row)),
            Ok(None) => None,
            Err(error) => {
                self.rows.done = true;
                Some(Err(error))
            }
        }
    }
}
