use super::*;
pub(super) fn run(config: &Obj, prior: Option<&Obj>, maximum: usize) -> Result<Value> {
    let items = config
        .get("items")
        .and_then(Value::as_array)
        .filter(|a| a.len() <= 16)
        .ok_or_else(invalid)?;
    let budget = match config.get("budgetAvailable") {
        None => true,
        Some(Value::Bool(v)) => *v,
        _ => return Err(invalid()),
    };
    let mut names = Vec::new();
    let mut allowed = Vec::new();
    let mut unique = BTreeSet::new();
    for item in items {
        let item = item
            .as_object()
            .filter(|o| exact(o, &["id", "eligible"]))
            .ok_or_else(invalid)?;
        let name = id(item.get("id"))?.ok_or_else(invalid)?;
        if name
            .chars()
            .any(|c| (c as u32) < 32 || (127..=159).contains(&(c as u32)))
            || !unique.insert(name.clone())
        {
            return Err(invalid());
        }
        names.push(name);
        allowed.push(
            item.get("eligible")
                .and_then(Value::as_bool)
                .ok_or_else(invalid)?,
        );
    }
    let (mut n, mut cursor) = if let Some(s) = prior {
        if !exact(
            s,
            &["version", "mode", "maximumTurns", "ids", "count", "cursor"],
        ) || s.get("version") != Some(&json!(1))
            || s.get("mode") != Some(&json!("round-robin"))
            || s.get("maximumTurns") != Some(&json!(maximum))
            || s.get("ids") != Some(&json!(names))
        {
            return Err(invalid());
        }
        let n = count(s.get("count"), maximum)?;
        let cursor = count(s.get("cursor"), names.len().max(1) - 1)?;
        if (n < names.len() && cursor != n) || (names.is_empty() && n != 0) {
            return Err(invalid());
        }
        (n, cursor)
    } else {
        (0, 0)
    };
    let first = n < names.len();
    let (selected, reason) = if !budget {
        (None, "budget")
    } else if n >= maximum {
        (None, "limit")
    } else if names.is_empty() {
        (None, "empty")
    } else if first {
        (Some(n), "selected")
    } else if let Some(i) = (0..names.len())
        .map(|i| (cursor + i) % names.len())
        .find(|&i| allowed[i])
    {
        (Some(i), "selected")
    } else {
        (None, "no-eligible")
    };
    if let Some(i) = selected {
        n += 1;
        cursor = (i + 1) % names.len();
    }
    Ok(
        json!({"state":{"version":1,"mode":"round-robin","maximumTurns":maximum,"ids":names,"count":n,"cursor":cursor},"count":n,"item":selected.map(|i|&names[i]),"firstTurn":selected.is_some()&&first,"reason":reason}),
    )
}
