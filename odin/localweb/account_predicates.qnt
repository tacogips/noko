module account_predicates {
  pure def currentOwner(controlHeld: bool, publication: str, pinState: str, observedLoss: bool): bool =
    controlHeld and publication == "ours" and pinState == "match" and not(observedLoss)

  pure def pinClass(fault: str): str =
    if (Set("state_directory", "publication_lock", "published_file", "cleanup_and_authority").contains(fault))
      "cleanup_pin"
    else if (fault == "match") "match"
    else "authority"

  pure def navigation(site: str, mode: str, dest: str): bool =
    Set("none", "same_origin").contains(site) and mode == "navigate" and dest == "document"

  pure def lifecycleFetch(site: str, mode: str, dest: str): bool =
    site == "same_origin" and mode == "same_origin" and dest == "empty"

  pure def lifecyclePath(routeName: str): bool =
    Set("status", "register_options", "login_options", "register_finish", "login_finish", "logout").contains(routeName)
}
