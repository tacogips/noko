"""Which files of a case a secret scan may leave unread. A credential record
holds its secret by design. A file is not a record because of its name, so only
the exact records that the fixtures of a case write are left out."""


def expected(root, service, accounts):
    """The exact paths of the records of these accounts under this root. Each
    root has its own accounts: a union of calls, never their product."""
    return frozenset(root / service / f"{account}.cred" for account in accounts)


def to_scan(directory, exempt):
    """Every file under directory but the exempt paths."""
    return (path for path in directory.rglob("*") if path.is_file() and path not in exempt)
