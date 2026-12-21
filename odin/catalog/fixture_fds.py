"""Open private fixture directories for explicitly authorized child access."""
import os
from contextlib import contextmanager, ExitStack


@contextmanager
def fixture_fds(root):
    with ExitStack() as stack:
        fds = []
        for name in ("config", "store", "project"):
            fd = os.open(root / name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
            stack.callback(os.close, fd)
            fds.append(fd)
        yield tuple(fds)


def fd_env(env, fds):
    env.update(zip(("NOKO_CATALOG_CONFIG_FD", "NOKO_CATALOG_STORE_FD",
                    "NOKO_CATALOG_PROJECT_FD"), map(str, fds)))
