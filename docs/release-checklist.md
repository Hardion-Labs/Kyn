# Release checklist

Kyn releases are cut only from a validated commit on `main`. A release is a
public promise, even for an alpha. Tags are never moved and releases are never
published for a different commit.

## Promotion path

Ongoing development is integrated into the `review` branch first. Once the
combined result is complete and validated there, promote `review` to `main` via a
pull request. Run the release gate against the exact `main` commit and publish
the release from that commit only; never release directly from `review`. The
release gate and final human authorization below still apply.

## Command

From the repository root:

```sh
tools/release-check.sh <version> [expected-sha]
```

Example:

```sh
tools/release-check.sh 0.1.0-alpha.6 <approved-sha>
```

If `expected-sha` is omitted, the script uses the current `HEAD`.

## What the gate verifies

1. The checkout is on `main` and the working tree is clean.
2. `HEAD` matches the requested SHA.
3. `origin/main` matches the same SHA.
4. The local clone is not shallow.
5. GitHub Actions ran the Kyn workflow successfully for that exact SHA.
6. `CHANGELOG.md` contains the requested version.
7. The tag and GitHub Release do not already exist.
8. A fresh clone of the requested SHA:
   - passes `zig fmt --check`;
   - builds the toolchain;
   - passes unit/regression tests;
   - has consistent metadata and `--version` output;
   - passes the full integration and robustness suite.

## What the gate does not decide

The gate cannot authorize a release. A human still decides:

- whether the release boundary is correct;
- whether the release notes accurately describe implemented functionality;
- whether `AGENTE.md` and other repository files should be public;
- whether the tag should be created and pushed;
- whether the GitHub Release should be published.

## Creating the release

After the gate passes and the decision is made:

```sh
git tag -a v0.1.0-alpha.6 <approved-sha> -m "Kyn v0.1.0-alpha.6"
git push origin v0.1.0-alpha.6
```

Then create the GitHub Release from the tag with notes that state:

- release version and commit;
- tested Zig and Clang/LLVM versions;
- platform and architecture coverage;
- implemented syntax and semantics;
- commands to build and run examples;
- known limitations and excluded features;
- experimental status and lack of source/ABI stability guarantees.

If any step fails, do not tag and do not release. Fix the problem or record
the blocker explicitly.

## Current alpha status

`v0.1.0-alpha.6` is the current principal release, cut from `main` at
`329b9b84ec7d9add9454551a46982c839b5e12ac` and gate-validated at that commit:
https://github.com/Hardion-Labs/Kyn/releases/tag/v0.1.0-alpha.6

Its archives are built and attached by `.github/workflows/release.yml`, not by a
developer machine. The workflow refuses to publish a version that disagrees with
`build.zig.zon`, and re-running it with `workflow_dispatch` is how a release with
missing assets is repaired.

`v0.1.0-alpha.5` refers to a commit that is not in `main`'s history and carries
no release assets; it is kept only because tags are never moved. `v0.1.0-alpha.4`
and `v0.1.0-alpha.3` remain published and untouched. New work builds from
`alpha.6`. No `beta.1` pre-release exists. The release-readiness gate remains
enforced by `tools/release-check.sh` for any future release.
