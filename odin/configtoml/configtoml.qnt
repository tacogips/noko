module configtoml {
  // File states of the default config.toml and the commands over them. `file`
  // is the state at the config path, `mode` its permission bits, `git` whether
  // tools.git_executable is stored, `target` stays 1 while the symlink target
  // keeps its bytes and `code` is the last exit class. `inp.op` drives the
  // production replay through odin/configtoml.
  type S = { file: str, mode: int, git: int, target: int, code: int }
  type Inp = { op: str }
  var s: S
  var inp: Inp

  pure val PRIVATE_MODE = 384 // 0o600
  pure val LOOSE_MODE = 420 // 0o644

  pure def admitted(c: S): bool = c.file == "absent" or c.file == "valid"
  pure def written(c: S, g: int): S = { ...c, file: "valid", mode: PRIVATE_MODE, git: g, code: 0 }

  action init: bool = all {
    s' = { file: "absent", mode: 0, git: 0, target: 1, code: 0 },
    inp' = { op: "start" }
  }

  action do_path: bool = all {
    s' = { ...s, code: 0 },
    inp' = { op: "path" }
  }

  action do_validate: bool = all {
    s' = { ...s, code: if (admitted(s)) 0 else 1 },
    inp' = { op: "validate" }
  }

  action do_show: bool = all {
    s' = { ...s, code: if (admitted(s)) 0 else 1 },
    inp' = { op: "show" }
  }

  action init_plain: bool = all {
    s' = if (s.file == "absent") written(s, 0) else { ...s, code: 1 },
    inp' = { op: "init_no_force" }
  }

  action init_forced: bool = all {
    s' = if (s.file == "symlink") { ...s, code: 1 } else written(s, 0),
    inp' = { op: "init_force" }
  }

  action set_git: bool = all {
    s' = if (admitted(s)) written(s, 1) else { ...s, code: 1 },
    inp' = { op: "set_valid" }
  }

  action clear_git: bool = all {
    s' = if (admitted(s)) written(s, 0) else { ...s, code: 1 },
    inp' = { op: "set_clear_optional" }
  }

  // An inadmissible file is refused before the value is judged.
  action clear_database: bool = all {
    s' = { ...s, code: if (admitted(s)) 2 else 1 },
    inp' = { op: "set_clear_required" }
  }

  action set_relative: bool = all {
    s' = { ...s, code: if (admitted(s)) 2 else 1 },
    inp' = { op: "set_invalid" }
  }

  action ext_corrupt: bool = all {
    s.file == "valid" or s.file == "loose",
    s' = { ...s, file: "corrupt", mode: PRIVATE_MODE, git: 0, code: 0 },
    inp' = { op: "ext_corrupt" }
  }

  action ext_loosen: bool = all {
    s.file == "valid" or s.file == "corrupt",
    s' = { ...s, file: "loose", mode: LOOSE_MODE, code: 0 },
    inp' = { op: "ext_chmod_loose" }
  }

  action ext_link: bool = all {
    s' = { ...s, file: "symlink", mode: 0, git: 0, code: 0 },
    inp' = { op: "ext_symlink" }
  }

  action ext_remove: bool = all {
    s' = { ...s, file: "absent", mode: 0, git: 0, code: 0 },
    inp' = { op: "ext_remove" }
  }

  // Mutant: init --force writes through a symbolic link.
  action mutant_force_link: bool = all {
    s.file == "symlink",
    s' = { ...written(s, 0), target: 0 },
    inp' = { op: "init_force" }
  }

  // Mutant: admission accepts a 0644 file.
  action mutant_accept_loose: bool = all {
    s.file == "loose",
    s' = { ...s, code: 0 },
    inp' = { op: "validate" }
  }

  action step = any {
    do_path, do_validate, do_show, init_plain, init_forced, set_git, clear_git,
    clear_database, set_relative, ext_corrupt, ext_loosen, ext_link, ext_remove
  }

  val safe = and {
    s.target == 1,
    s.file == "valid" implies s.mode == PRIVATE_MODE,
    s.file == "absent" implies s.mode == 0,
    s.code >= 0 and s.code <= 2
  }

  run create_run = init.then(do_path).then(do_validate).then(do_show).then(init_plain)
    .then(init_plain).then(do_validate).then(set_git).then(do_show).then(clear_git)
    .then(clear_database).then(set_relative).then(init_forced)
    .expect(s.file == "valid" and s.git == 0 and s.code == 0 and safe)
  run absent_set_run = init.then(clear_database).then(set_relative).then(set_git)
    .expect(s.file == "valid" and s.git == 1 and safe)
  run absent_clear_run = init.then(clear_git).then(do_validate)
    .expect(s.file == "valid" and s.code == 0 and safe)
  run absent_force_run = init.then(init_forced).expect(s.file == "valid" and safe)
  run corrupt_run = init.then(init_plain).then(ext_corrupt).then(do_path).then(do_validate)
    .then(do_show).then(set_git).then(clear_git).then(clear_database).then(set_relative)
    .then(init_plain).then(init_forced).then(do_validate)
    .expect(s.file == "valid" and s.code == 0 and safe)
  run loose_run = init.then(set_git).then(ext_loosen).then(do_validate).then(do_show)
    .then(set_git).then(init_plain).then(init_forced).then(do_validate)
    .then(ext_corrupt).then(ext_loosen).then(ext_corrupt)
    .expect(s.file == "corrupt" and s.mode == PRIVATE_MODE and safe)
  run link_run = init.then(init_plain).then(ext_link).then(do_path).then(do_validate).then(do_show)
    .then(set_git).then(clear_git).then(init_plain).then(init_forced)
    .expect(s.file == "symlink" and s.target == 1 and s.code == 1 and safe)
    .then(ext_remove).then(do_validate)
    .expect(s.file == "absent" and s.code == 0 and safe)

  // Counterexamples: the production replay must reject both mutants.
  run link_mutant_counterexample_run = init.then(ext_link).then(mutant_force_link)
    .expect(s.target == 0 and not(safe))
  run loose_mutant_counterexample_run = init.then(init_plain).then(ext_loosen).then(mutant_accept_loose)
    .expect(s.file == "loose" and s.code == 0)
}
