# Releases

ris is raw: before 1.0 no release promises stability.

* Until 1.0, ris ships alphas: `0.N.0-alpha.K`, tagged `ris-v0.N.0-alpha.K`.
  We change, ship, test and change again; any alpha may break code.
  `ris check --fix` rewrites what a breaking change can rewrite.
* An alpha is a GitHub prerelease: install_ris.sh's default stays on the
  last full release; `RIS_VERSION=0.3.0-alpha.1` pins an alpha.
* Every release passes the full gate (test/ris/full.sh) before its tag.
* The tag equals `RIS_VERSION` in src/compiler/iyi/config.cr and the
  newest `## VERSION (DATE)` heading in CHANGELOG.md.

From 1.0 (planned, not in force): a stable release each April and
October, a `release-1.N` branch with fix-only releases, supported one
month past the next stable; breaking changes wait for the next one.
