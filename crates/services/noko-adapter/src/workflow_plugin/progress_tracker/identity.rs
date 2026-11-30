use super::*;
pub(super) fn run(prior: Option<&Obj>, event: Option<&Obj>, maximum: usize) -> Result<Value> {
    let (mut n, mut done, mut known, mut excluded, mut eligible, mut seen) = if let Some(s) = prior
    {
        if !exact(
            s,
            &[
                "version",
                "mode",
                "maximumTurns",
                "count",
                "done",
                "known",
                "excluded",
                "eligible",
                "seen",
            ],
        ) || s.get("version") != Some(&json!(1))
            || s.get("mode") != Some(&json!("identity-sweep"))
            || s.get("maximumTurns") != Some(&json!(maximum))
        {
            return Err(invalid());
        }
        let n = count(s.get("count"), maximum)?;
        let known = ids(s.get("known"), n * 5)?;
        let excluded: BTreeSet<_> = ids(s.get("excluded"), known.len())?.into_iter().collect();
        let eligible: BTreeSet<_> = ids(s.get("eligible"), known.len())?.into_iter().collect();
        let all: BTreeSet<_> = known.iter().cloned().collect();
        if !excluded.is_subset(&all) || !eligible.is_subset(&all) {
            return Err(invalid());
        }
        let rows = s
            .get("seen")
            .and_then(Value::as_array)
            .filter(|a| a.len() == known.len())
            .ok_or_else(invalid)?;
        let mut seen = BTreeMap::new();
        for row in rows {
            let row = row
                .as_object()
                .filter(|r| exact(r, &["identity", "tokens"]))
                .ok_or_else(invalid)?;
            let key = id(row.get("identity"))?.ok_or_else(invalid)?;
            if !all.contains(&key)
                || seen
                    .insert(
                        key,
                        ids(row.get("tokens"), maximum * 2)?
                            .into_iter()
                            .collect::<BTreeSet<_>>(),
                    )
                    .is_some()
            {
                return Err(invalid());
            }
        }
        if seen.values().map(BTreeSet::len).sum::<usize>() > n * 5 {
            return Err(invalid());
        }
        (n, boolean(s, "done")?, known, excluded, eligible, seen)
    } else {
        (
            0,
            false,
            Vec::new(),
            BTreeSet::new(),
            BTreeSet::new(),
            BTreeMap::new(),
        )
    };
    if let Some(e) = event {
        if !keys(
            e,
            &[
                "identity",
                "token",
                "advanced",
                "accepted",
                "idle",
                "published",
                "boundary",
                "proofs",
            ],
        ) {
            return Err(invalid());
        }
        let identity = id(e.get("identity"))?;
        let token = id(e.get("token"))?;
        let accepted = boolean(e, "accepted")?;
        let published = boolean(e, "published")?;
        let advanced = boolean(e, "advanced")?;
        let idle = boolean(e, "idle")?;
        let boundary = boolean(e, "boundary")?;
        let empty = vec![];
        let proofs = e
            .get("proofs")
            .map_or(Some(&empty), Value::as_array)
            .filter(|a| a.len() <= 4)
            .ok_or_else(invalid)?;
        let mut proofs_out = Vec::new();
        let mut unique = BTreeSet::new();
        for p in proofs {
            let row = p
                .as_object()
                .filter(|r| exact(r, &["identity", "token"]))
                .ok_or_else(invalid)?;
            let key = id(row.get("identity"))?.ok_or_else(invalid)?;
            let value = id(row.get("token"))?.ok_or_else(invalid)?;
            if !unique.insert(key.clone()) {
                return Err(invalid());
            }
            proofs_out.push((key, value));
        }
        let reported = if accepted && published {
            proofs_out
        } else {
            vec![]
        };
        let fresh: Vec<_> = reported
            .iter()
            .filter(|(k, v)| !seen.get(k).is_some_and(|t| t.contains(v)))
            .cloned()
            .collect();
        if n < maximum && !done {
            n += 1;
            if boundary {
                done = true;
            } else {
                if let Some(identity) = identity.as_ref() {
                    if excluded.contains(identity) {
                        done = true;
                    } else {
                        if !known.contains(identity) {
                            known.push(identity.clone());
                            seen.insert(identity.clone(), BTreeSet::new());
                        }
                        excluded.insert(identity.clone());
                        if accepted
                            && advanced
                            && token
                                .as_ref()
                                .is_some_and(|t| !seen.get(identity).is_some_and(|s| s.contains(t)))
                        {
                            eligible.insert(identity.clone());
                        } else {
                            eligible.remove(identity);
                        }
                        if let Some(token) = token {
                            seen.entry(identity.clone()).or_default().insert(token);
                        }
                    }
                } else if !published {
                    if idle && accepted && !eligible.is_empty() {
                        excluded = known
                            .iter()
                            .filter(|k| !eligible.contains(*k))
                            .cloned()
                            .collect();
                        eligible.clear();
                    } else {
                        done = true;
                    }
                }
                if !reported.is_empty() && fresh.is_empty() && identity.is_none() {
                    done = true;
                }
                for (key, value) in fresh {
                    if !known.contains(&key) {
                        known.push(key.clone());
                        seen.insert(key.clone(), BTreeSet::new());
                    }
                    excluded.insert(key.clone());
                    eligible.insert(key.clone());
                    seen.entry(key).or_default().insert(value);
                }
            }
        }
    }
    let ex: Vec<_> = known
        .iter()
        .filter(|k| excluded.contains(*k))
        .cloned()
        .collect();
    let el: Vec<_> = known
        .iter()
        .filter(|k| eligible.contains(*k))
        .cloned()
        .collect();
    let rows: Vec<_> = known
        .iter()
        .map(|k| json!({"identity":k,"tokens":seen.get(k).cloned().unwrap_or_default()}))
        .collect();
    Ok(
        json!({"state":{"version":1,"mode":"identity-sweep","maximumTurns":maximum,"count":n,"done":done,"known":known,"excluded":ex,"eligible":el,"seen":rows},"count":n,"canContinue":!done && n<maximum,"excludedIds":ex}),
    )
}
