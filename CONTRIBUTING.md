# Contributing to Maitils

Thank you for contributing to **Maitils**. Please follow the branch, commit, and release workflow below so repository history stays clean and easy to audit.

## Git Workflow

Maitils uses a structured promotion and back-merge flow:

```text
feat/**  ──(squash PR)──▶  dev  ──▶  release  ──(merge PR)──▶  main  ──(merge PR)──▶  dev
```

```mermaid
flowchart LR
    feat["feat/**"] -- "Squash PR" --> dev["dev"]
    dev -- "Cut branch" --> release["release"]
    release -- "Merge PR + Tag vX.Y.Z" --> main["main"]
    main -- "Back-merge PR" --> dev
```

### 1. Feature / Fix Branches (`feat/**` → `dev`)

- Always branch from the latest `dev`:
  - `feat/<topic>` — new features or modules
  - `fix/<topic>` — bug fixes
  - `docs/<topic>` — documentation changes
  - `refactor/<topic>` — internal restructuring without behavior changes
  - `chore/<topic>` — tooling, CI, or maintenance tasks
- Open a pull request targeting **`dev`** and merge using **Squash and merge** so `dev` keeps a linear commit history.
- Delete the feature branch after merging.

```bash
git checkout dev && git pull origin dev
git checkout -b feat/<topic>
# ...make changes, run checks, commit...
git push -u origin feat/<topic>
gh pr create --base dev --head feat/<topic> --title "feat(scope): summary" --body "Description"
gh pr merge --squash --delete-branch
```

### 2. Release Promotion (`dev` → `release` → `main`)

- Cut `release` (or `release/vX.Y.Z`) from `dev` once changes are ready for release.
- Finalize version bumps (for example `Cargo.toml`, `platforms/macos/Resources/Info.plist`, and fallback defaults in `GeneralSettingsView.swift`) and release notes on `release`.
- Open a pull request from **`release`** into **`main`** and merge using a **Merge commit** (do **not** squash).
- Create an annotated tag `vX.Y.Z` on `main` and push it.

```bash
git checkout dev && git pull origin dev
git checkout -b release
git push -u origin release
gh pr create --base main --head release --title "chore(release): vX.Y.Z" --body "Promote release to main."
gh pr merge --merge --delete-branch
git checkout main && git pull origin main
git tag -a vX.Y.Z -m "Release vX.Y.Z"
git push origin vX.Y.Z
```

### 3. Back-Merge Sync (`main` → `dev`)

- Immediately after merging a release into `main`, open a pull request from **`main`** back into **`dev`** and merge with a **Merge commit** (never squash).
- This keeps `dev` sharing exact commit ancestry with `main` and prevents recurring conflicts on subsequent releases.

```bash
gh pr create --base dev --head main --title "chore(sync): back-merge main into dev" --body "Sync main back into dev."
gh pr merge --merge
```

## Commit Messages

Use Conventional Commits in English:

```text
<type>(<scope>): <imperative summary>
```

Common types: `feat`, `fix`, `docs`, `refactor`, `test`, `chore`.

## Architecture Boundaries

- **Shared core (`core/maitils-core`)**: Put configuration models, XDG TOML persistence, module descriptors, and pure business logic in Rust.
- **C ABI (`core/maitils-ffi`)**: Keep the C header (`include/maitils.h`) minimal, panic-safe, and free of OS-specific types.
- **Native OS shells (`platforms/<os>`)**: Keep UI and OS-specific APIs native per platform (`platforms/macos` in Swift/SwiftUI; planned `platforms/windows` in C# .NET and `platforms/linux` in Rust).

## Verification Before Opening a PR

Run the declared task checks via `run-cli` or `/run-workflow`:

```bash
# Individual tasks
run test --json
run build --json

# Full lint + test + build + bundle verification
run check --json
```

For multi-stage orchestration (parallel Rust tests + macOS lint, Rust release build, then sequential Swift test/build/verify), run [scripts/build_test_workflow.py](scripts/build_test_workflow.py) with `/run-workflow` (`mode: "check"`).

Ensure there are **zero compiler warnings**, **all tests pass**, and **no menu bar extra / `LSUIElement` UI** is reintroduced into macOS targets.
