## Summary

<!-- Describe what this PR changes and why. Link related issues: Closes #123 -->

## Type of Change

- [ ] Bug fix (`fix`)
- [ ] New feature or plugin (`feat`)
- [ ] Documentation (`docs`)
- [ ] Refactoring (`refactor`)
- [ ] Tooling / CI / chore (`ci` / `chore`)

## Verification

<!-- Note which checks you ran locally (e.g. cargo test, swift test, build-app.sh, or run check --json) -->

- [ ] Pull request targets **`dev`** (not `main`)
- [ ] `RUSTFLAGS="-D warnings" cargo test --workspace` passes with zero warnings
- [ ] `swift test --package-path platforms/macos` passes (if macOS shell or FFI changed)
- [ ] `./platforms/macos/scripts/build-app.sh release dev` builds cleanly (if app or plugin changed)
- [ ] `bash scripts/ci/lint-repo.sh` passes (shell syntax, plists, and no `MenuBarExtra` / `LSUIElement` UI)
- [ ] `python3 scripts/ci/check-versions.py` passes (if versions or manifests changed)
- [ ] No hardcoded personal paths, URLs, or bundle IDs; disabled modules have zero idle overhead
- [ ] Documentation (`README.md`, `docs/*.md`) updated if user-facing behavior changed

## Screenshots / Demo (if UI changed)

<!-- Attach before/after screenshots or a short recording for UI changes -->
