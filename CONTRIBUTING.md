# Contributing to Maitils

Thank you for your interest in contributing to **Maitils**! Contributions of all kinds are welcome — bug reports, feature requests, new ABI v5 plugins, documentation improvements, localization (`en` / `th`), and code fixes.

Please review our [Code of Conduct](CODE_OF_CONDUCT.md) and [Security Policy](SECURITY.md) before getting started. All code, comments, commit messages, and repository documentation must be written in **English**.

---

## Ways to Contribute

- **Report a bug**: Open a [Bug Report](https://github.com/kuranne/maitils/issues/new?template=bug_report.yml) with your Maitils version, macOS version, and reproduction steps.
- **Suggest an enhancement or new plugin**: Use the [Feature Request](https://github.com/kuranne/maitils/issues/new?template=feature_request.yml) or [Plugin Idea](https://github.com/kuranne/maitils/issues/new?template=plugin_idea.yml) template.
- **Submit a Pull Request**: Follow the fork workflow below and target the **`dev`** branch.

---

## Contributor Workflow (Fork → PR to `dev`)

Maitils uses `dev` as the active integration branch and protects `main` strictly for signed releases. **All external pull requests must target `dev`** (never `main`).

```mermaid
flowchart LR
    fork["Your Fork<br/>(feat/** or fix/**)"] -- "Squash PR" --> dev["upstream/dev"]
    dev -- "Maintainer cuts" --> release["release"]
    release -- "Merge PR + Tag vX.Y.Z" --> main["upstream/main"]
    main -- "Back-merge PR" --> dev
```

### 1. Fork & Clone

1. Fork [kuranne/maitils](https://github.com/kuranne/maitils) on GitHub.
2. Clone your fork and add `upstream`:

```bash
git clone https://github.com/<your-username>/maitils.git
cd maitils
git remote add upstream https://github.com/kuranne/maitils.git
git fetch upstream
```

### 2. Create a Branch from `upstream/dev`

Use a descriptive branch prefix:

- `feat/<topic>` — new features or plugins
- `fix/<topic>` — bug fixes
- `docs/<topic>` — documentation updates
- `refactor/<topic>` — internal cleanup with no behavior change
- `chore/<topic>` — tooling, CI, or maintenance

```bash
git checkout -b feat/<topic> upstream/dev
```

### 3. Build & Verify Locally

You do **not** need any proprietary tools to build or test Maitils — standard Rust and Swift toolchains are sufficient:

```bash
# 1. Run all Rust core, SDK, FFI, and plugin tests (warnings treated as errors)
RUSTFLAGS="-D warnings" cargo test --workspace

# 2. Build the release C-ABI static library
cargo build --release -p maitils-ffi

# 3. Run macOS Swift bridge tests
swift test --package-path platforms/macos

# 4. Build an isolated dev app bundle + plugin catalog (dist/Maitils Dev.app)
./platforms/macos/scripts/build-app.sh release dev
```

If you also use [**run**](https://github.com/kuranne/run.git), `Run.toml` wraps the full check pipeline:

```bash
run test --json     # Rust workspace + macOS Swift tests
run build --json    # Release Rust core + macOS app bundle + plugin catalog
run check --json    # Full lint + test + build + bundle verification
```

See [docs/development.md](docs/development.md) for Xcode project setup, signing (`Local.xcconfig`), `AppIntents`, and TCC Accessibility tips.

### 4. Commit & Open a Pull Request

Use [Conventional Commits](https://www.conventionalcommits.org/) in English:

```text
<type>(<scope>): <imperative summary>
```

Examples: `feat(quicklook): add zstd archive header preview`, `fix(automation): cancel previous run on re-trigger`, `docs(readme): add installation guide`.

Push your branch to your fork and open a PR against **`kuranne/maitils:dev`**:

```bash
git push -u origin feat/<topic>
```

Pull requests into `dev` are merged via **Squash and merge** to maintain a clean linear history.

---

## Contributing a New Plugin (ABI v5)

Official plugins live under `plugins/<id>/` as standalone pure-Rust `cdylib` crates using `maitils-plugin-sdk`. Before writing a large new plugin, consider opening a [Plugin Idea](https://github.com/kuranne/maitils/issues/new?template=plugin_idea.yml) issue first so we can align on scope and `PluginBus` contracts.

Key plugin principles:

- **Pure-Rust core & declarative manifest**: Implement `maitils_plugin_sdk::MaitilsPlugin` and export `maitils_plugin_manifest_json()` with ABI v5. Declare any `triggers`, `conditions`, `url_actions`, `automation_actions`, `workspace_overrides`, or `services` in your manifest instead of hardcoding peer plugin IDs.
- **No hardcoding**: Never hardcode personal paths, bundle IDs, URLs, or hotkeys in logic. Persist settings in `~/.config/maitils/modules/<author>/<plugin>.toml` with safe defaults.
- **Zero idle overhead**: Disabled plugins must release all timers, listeners, event taps, and background assertions immediately. Prefer event-driven OS APIs over polling.
- **Independent SemVer**: Track your plugin's own version in `plugins/<id>/Cargo.toml` and inherit `license`, `repository`, and `homepage` from the workspace root.
- **Update docs**: Add your plugin to [docs/plugins.md](docs/plugins.md) and [README.md](README.md).

See [docs/plugin-development.md](docs/plugin-development.md) and [`examples/demo-plugin/`](examples/demo-plugin/) for a step-by-step ABI v5 guide and runnable demo plugin, or [docs/architecture.md](docs/architecture.md) for the full ABI v5 and `PluginBus` specification.

---

## Architecture & UI Guidelines

- **Rust core first (`core/maitils-core`, `core/maitils-ffi`)**: Keep config schemas, validation, migrations, atomic persistence, and pure logic in Rust. Keep `include/maitils.h` minimal, panic-safe, and free of OS-specific types.
- **Thin native OS shells (`platforms/<os>`)**: Limit platform shells to native UI and OS APIs (`platforms/macos` in SwiftUI/AppKit; planned `platforms/windows` in C# .NET and `platforms/linux` in Rust).
- **Native macOS HIG**: Maitils is a single-window Apple System Settings-style host. Never reintroduce `MenuBarExtra` or `LSUIElement` agents into `core/` or `platforms/` (enforced in CI).
- **Zero warnings**: All Rust and Swift targets must compile and pass tests with zero warnings.

---

## Maintainer Release & Back-Merge Flow

This section applies to repository maintainers promoting `dev` to a public release.

### 1. Release Promotion (`dev` → `release` → `main`)

1. Cut `release` (or `release/vX.Y.Z`) from the latest `dev`.
2. Bump core crate versions (`core/*/Cargo.toml`), `platforms/macos/Resources/Info.plist`, and fallback version strings if needed, then verify with `run check --json` (or `scripts/build_test_workflow.py` `mode: "check"`).
3. Open a PR from **`release`** into **`main`** and merge using a **Merge commit** (do **not** squash).
4. Create an annotated tag `vX.Y.Z` on `main`, push the tag, and upload signed release artifacts (`Maitils-vX.Y.Z-macos-arm64.tar.gz`, `catalog.json`, plugin tarballs, `SHA256SUMS.txt`).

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

### 2. Back-Merge Sync (`main` → `dev`)

Immediately after merging into `main`, merge **`main`** back into **`dev`** using a **Merge commit** (never squash) so both branches share exact commit ancestry:

```bash
gh pr create --base dev --head main --title "chore(sync): back-merge main into dev" --body "Sync main back into dev."
gh pr merge --merge
```

---

## License

By contributing to Maitils, you agree that your contributions will be dual-licensed under the [MIT License](LICENSE-MIT) and the [Apache License, Version 2.0](LICENSE-APACHE), as described in [README.md](README.md#license).
