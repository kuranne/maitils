# Security Policy

## Supported Versions

Security fixes are applied to the latest minor release line and `dev`:

| Version | Supported |
| --- | :---: |
| `0.8.x` | Yes |
| `< 0.8.0` | No |

## Reporting a Vulnerability

**Please do not report security vulnerabilities through public GitHub issues.**

Instead, report them privately using [**GitHub Security Advisories**](https://github.com/kuranne/maitils/security/advisories/new).

Include as much detail as possible:

- Affected component or plugin (e.g. `maitils-core`, `kuranne/automation`, `kuranne/keep-awake`)
- Maitils and macOS versions
- Step-by-step reproduction instructions or proof of concept
- Potential impact and suggested remediation (if known)

You can expect an initial acknowledgment within **72 hours** and regular updates until a fix or mitigation is published.

## Security & Trust Model

Because Maitils runs locally with optional OS integrations, its architecture enforces explicit defense-in-depth boundaries:

- **Signed / Verified Plugin Distribution**: Store downloads are verified against SHA-256 checksums in Rust before extraction and installation. Only add third-party `plugin_registry_urls` you trust, as `.maitilsplugin` bundles load native code into the host process.
- **Opt-In Execution Gates**:
  - `kuranne/automation` defaults both `allow_shell_commands` and `allow_url_triggers` to `false`.
  - `shell` steps are **unconditionally blocked** when a rule is invoked from an external `maitils://` URL.
  - `app_command` (`sdef`) invocations validate target commands/properties against the app's scripting definition allowlist and never auto-launch closed apps.
- **Least-Privilege Permissions**: Core features, `Menu Bar`, and `Quick Look` require zero privacy permissions. Optional `Keep Awake` Closed-Lid Mode uses a `visudo`-validated `/etc/sudoers.d/maitils-pmset` rule scoped strictly to `/usr/bin/pmset -a disablesleep 0/1` (removable in one click).
- **Sandboxed Quick Look**: `Maitils Extension.app` runs read-only inside the macOS App Sandbox with bounded file inspection limits.
- **Local-Only Telemetry**: Maitils makes zero analytics or telemetry requests; external network access happens only when you explicitly refresh plugin catalogs or download plugins from configured registries.
