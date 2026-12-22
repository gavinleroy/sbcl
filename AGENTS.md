# Working on SBCL

Use the Nix flake for everything. It provides the bootstrap Lisp, C compiler,
libraries and documentation tools. Do not install tools on the host machine or
use the ones already there. If something is missing, add it to `flake.nix`.

Run each command below from the repository root. `nix develop -c` runs a single
command in the dev shell; plain `nix develop` opens an interactive one, where
the `nix develop -c` prefix can be dropped.

## Commands

| Task | Command |
| --- | --- |
| Full build | `nix develop -c sh make.sh --fancy` |
| Quick partial rebuild | `nix develop -c sh slam.sh` |
| Run the built SBCL | `nix develop -c sh run-sbcl.sh` |
| Run all tests | `nix develop -c sh -c 'cd tests && sh run-tests.sh'` |
| Run one test file | `nix develop -c sh -c 'cd tests && sh run-tests.sh list.pure.lisp'` |
| Build info and HTML manuals | `nix develop -c sh -c 'cd doc/manual && make info html'` |
| Build all manuals, including PDF | `nix develop .#docs -c sh -c 'cd doc/manual && make'` |
| Clean build output | `nix develop -c sh clean.sh` |
| Format `flake.nix` | `nix fmt flake.nix` |

## Notes

- Inside the shell, `sbcl` is the bootstrap compiler from nixpkgs, not your
  build. Use `run-sbcl.sh` to try your changes.
- `slam.sh` needs an earlier `--fancy` build. It does not notice when a changed
  macro, constant or structure affects other files; do a full build for those,
  and before running the full test suite.
- `make.sh` gets the version from release tags. If it fails with
  `Can't 'git describe' SBCL source`, fetch them:
  `git fetch https://github.com/sbcl/sbcl.git 'refs/tags/sbcl*:refs/tags/sbcl*'`
- Building the manuals regenerates tracked `.texinfo` files from docstrings.
  Do not commit those changes unless they belong to your work.
- See `HACKING` for coding style and how to write tests.
