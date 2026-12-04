# Mise and Guided Project Setup Specification

## Problem and intended behavior

Installing a machine-wide Node/pnpm pair does not tell Dev Manager how to run a particular checkout. Development Setup will instead prepare an app-managed copy of mise. The app will automatically inspect a project and suggest how to run it, but will install project tools and dependencies only with separate approval. Guided runs use the project's resolved tools; custom commands continue to use the user's existing shell environment.

## Readiness and sources

- Readiness: Ready for planning. No material product decision blocks planning; supported-platform, supply, isolation, and recovery evidence is required before rollout.
- Agreement: One statement of work and one user-facing rollout. The provisioning capability is built and verified before automatic project setup is built on it. Automatic means detection and suggestions, not installation. This work makes the app work, not Terminal.
- [Overview](overview.md). The older [repo-aware specification](../repo-aware-execution/spec.md) and [overview](../repo-aware-execution/overview.md) are historical context, not prerequisites or the new contract.
- Static source observations, not runtime results: [Development Setup](../../dev-manager/Provisioning/Views/ProvisioningStatusView.swift) groups Node tools alongside Apple developer tools, Homebrew and GitHub; [its consent UI](../../dev-manager/Provisioning/Views/ProvisioningView.swift) includes optional `.zshrc` configuration and restoration. [The runtime installer](../../dev-manager/Provisioning/ProvisioningRuntimeInstaller.swift) uses Homebrew for fnm, fnm for Node, and npm global installation for pnpm in that Node context. [Folder registration](../../dev-manager/App/ContentView.swift) uses the [project model's](../../dev-manager/Projects/Project.swift) `pnpm dev` default without inspecting package metadata. [Project storage](../../dev-manager/Projects/ProjectStore.swift) uses atomic settings writes and protects unreadable or unsupported settings. [The launcher](../../dev-manager/Runs/ProcessLauncher.swift) runs a login/interactive zsh command with noninteractive stdin from the registered folder, and [the supervisor](../../dev-manager/Runs/ProcessSupervisor.swift) owns startup, logs and process-group cleanup.

## Scope

Guided support is Node with npm or pnpm. Guided Yarn and Bun, interpretation of `mise.toml`, shell integration, Terminal provisioning, version overrides, workspace browsing or recursive discovery, multi-service orchestration, dependency freshness or upgrades, and interactive terminal sessions are out of scope. An approved package script or dependency lifecycle hook still runs with the user's usual access: mise and controlled invocation are not a sandbox.

## Requirements and acceptance

Acceptance describes future observable checks; none are claimed as runtime results. Each AC belongs to the R heading above it.

### R1 — Safe recognition

Automatically inspect an accessible folder when added and when relevant project actions refresh it. A readable, parseable `package.json` in the registered folder is the primary Node signal; Git is not required. Inspect declarative data only, with finite file and ancestor bounds (see A2). Do not evaluate version files, execute binaries or hooks, follow metadata symlinks outside the selected package and established workspace, or recurse into descendant packages. Diagnose unrecognized, inaccessible, malformed, oversized or unsupported input rather than inferring executable behavior.

- **AC1:** Add a package with a marker-writing script. Metadata and suggestions appear, but no script executes, no tool or dependency is downloaded or installed, and no project file changes.
- **AC2:** Add a folder with no manifest or a malformed one, or a valid package without Git. The first two have explanations and remain addable as Custom; the third is recognized without Git.
- **AC16:** Inspect oversized input, shell-like version content and an escaping metadata symlink. See bounded diagnostics, no read of the escaping file, and no evaluation or writes.

### R2 — Explainable resolution

Keep the registered folder as the working directory. Inherit only from the nearest containing declared workspace that establishes membership (`package.json` workspaces or `pnpm-workspace.yaml`), stopping at the enclosing Git boundary if present. An unrelated ancestor is not a source. The more specific package selector takes precedence over an inherited selector where compatible; incompatible exact declarations and incompatible applicable package/workspace engine constraints block Guided readiness. Use the nearest applicable `.nvmrc` and `.node-version` as Node selectors; competing selectors at that scope must agree, and all applicable `engines.node` constraints must hold.

An applicable `packageManager` declaration determines the manager and version; conflicting explicit package/workspace manager requirements need attention. Otherwise use applicable npm (`package-lock.json` or `npm-shrinkwrap.json`) or pnpm (`pnpm-lock.yaml`) evidence, or propose npm with a visible default label when there is no manager evidence. Surface conflicting lockfiles: a supported authoritative declaration can take precedence with a warning; absent that declaration do not guess. Yarn/Bun declarations or markers explain unsupported guidance or a conflict with the selected manager; they never silently imply npm/pnpm. Do not run expressions or accept arbitrary download URLs as selectors.

A supported compatible exact pin always wins, and an unavailable or incompatible one blocks Guided readiness. With no constraint use the app default: configured Node/pnpm versions and the npm bundled with selected Node. With a supported constraint but no exact pin, pick the highest supported compatible version already available in the app-managed store, otherwise the highest supported compatible stable candidate the app can provision. Resolve concrete versions before approval; unsupported syntax or no compatible available candidate produces an explanation and a Custom option. Show Node, manager, versions, proposed command and sources, including inherited or defaulted choices. An exact npm pin different from bundled npm never falls back to bundled or global npm.

- **AC3:** A package declaring `dev` gets that suggestion when resolution succeeds; without it, offer actual declared scripts and Custom, not a fabricated `dev`. Unusual script names are treated as single data arguments or rejected with a diagnostic if they cannot be passed safely.
- **AC4:** Compare a compatible exact pin, a range with several installed matches, a range without an installed match, and no constraint with a newer managed tool present. The selected version and visible source match the rules above, including the app default in the last case.
- **AC5:** Try conflicting selectors, impossible engines, ambiguous lockfiles, Bun/Yarn evidence, an unsupported selector and a missing unavailable pin. Each shows a useful warning or attention state as appropriate and none causes a guessed install or substitution. A valid supported manager declaration with contradictory lower-priority lockfile evidence shows the warning.
- **AC6:** Compare a workspace member with a package under an unrelated ancestor. Only the member inherits workspace requirements with provenance. Neither discovery nor launch substitutes the root for the registered folder or scans descendant packages.

### R3 — Explicit approval for project tools

In Guided mode, a top-of-project requirements banner separates tool readiness from dependency status. It shows resolved and missing exact versions, inspection, waiting, setup progress, ready, attention, and failed/cancelled outcomes as appropriate. If app-managed mise is missing, setup points to Development Setup and does not fetch it. Otherwise one approval of the displayed missing versions authorizes that exact set in the shared app store; use already verified matching copies across projects. Project tool setup does not install dependencies, run repo scripts, or change declarations.

- **AC7:** Add or Run a project with missing tools: neither installs anything. Attempt setup without mise: get a Development Setup route with no fetch. With mise verified, approve the displayed tool set once, see progress and reinspection, then see a second project requiring the same tools reuse them without downloading again. Ready means the resolved tools are usable, not that dependencies are current.

### R4 — Stable toolchain isolation

Use one app-owned store for verified tools shared across projects, not per-project copies or terminal defaults. Guided Run and dependency installation select resolved absolute binaries or entry points, with a structured argument vector and controlled child tool selection. A JavaScript manager entry point uses the selected Node interpreter. Verify actual effective versions in the managed invocation context. Do not use login-shell startup, shell evaluation of generated commands, or shell/Homebrew/fnm PATH fallback for managed tools; normal shell semantics inside an approved package script remain intact. Disable hidden tool installation or switching by the provider, shims or manager, including pnpm's native package-manager switching and runtime downloads. If the chosen invocation cannot enforce this, report attention rather than launch with weaker guarantees.

- **AC8:** Prepare two projects pinning two supported pnpm versions on the **same Node** in **one store**. Run project 1, then 2, quit and relaunch offline, then run 1 again. Record actual Node and manager paths/versions, including Node selected by a child script, in the sequence 1 → 2 → 1. User/Terminal tools, defaults and configuration remain unchanged even if they select a different toolchain. Try a missing exact pin offline and with network available: Run reports the missing tool, makes no download, and does not fall back. Verify bundled npm by default, at least one supported exact non-bundled npm pin actually running with the selected Node, and an unavailable npm pin producing attention without bundled/global fallback. Include fixtures where pnpm config would otherwise request a manager switch or runtime download; no hidden fetch or switch occurs.

### R5 — Predictable execution

Guided mode runs a selected declared script from the registered cwd without interactive stdin. Custom mode runs an arbitrary command through the existing shell path independently of Guided readiness or provider availability. Keep output, Stop, owned process cleanup on quit, and overlapping-run protection; a change in command or requirements applies on next start rather than replacing a live run. Preserve existing run output and status behavior.

- **AC10:** Run and stop Guided and Custom commands from their registered folders. Verify logs and process cleanup, reject overlapping starts, quit with an active run, and change a command/requirements during a run without restarting it. Custom runs remain usable with missing mise or unresolved metadata.

### R6 — Separate dependency approval

For a Guided project with verified tools, disclose and separately approve the exact command, manager, cwd, potential shared-workspace effects, and lifecycle script execution. Use the same resolved toolchain as Run. Use `npm ci` with an applicable npm lockfile or `npm install` without one; use `pnpm install --frozen-lockfile` with an applicable pnpm lockfile or `pnpm install` without one. Never retry a locked failure unlocked. Even if the manager acts on the workspace, launch from the registered folder. Show output and result; use a finite operation budget independent of the dev-server shell readiness timeout. No interactive stdin; if input is required, fail usefully rather than hang.

- **AC11:** On a fresh checkout, prepare tools and click Run without using Install dependencies. Neither action installs dependencies or retries after a script failure; lack of install history is not a launch gate. Run initiates no download or repository mutation beyond what the user-selected script itself does.
- **AC12:** Approve npm and pnpm installs with and without lockfiles. Compare the disclosed command, cwd, tool version, scope and script warning with actual execution. A failed locked install has no unlocked retry.
- **AC13:** Exercise a long-running, nonzero, input-requiring and cancelled install. Observe its own finite lifecycle, output, useful failure/cancel result and owned cleanup without false success or rollback claims.

### R7 — Honest state and recovery

Reinspect relevant metadata and actual tool availability before Run, setup or dependency installation, including after waiting, and refresh after mutations or failure. Bind approval to the displayed operation, resolved inputs and target identity/scope. Changed inputs before work begins require refreshed approval; changed inputs during work cannot inherit successful completion. No file watcher or atomic snapshot of an externally mutable checkout is promised.

- **AC14:** Change declarations or target identity after display, while waiting and during work. No stale approval starts changed work, old completion cannot mark new requirements ready, and the app refreshes and offers fresh approval where appropriate without restarting a live run.
- **AC17:** Fail or cancel project tool setup after a partial install. Observe cleanup and reinspection, report residual state or unresolved outcome without claiming rollback, and base any retry on a fresh summary and approval.

### R8 — Project and Custom compatibility

Keep existing IDs, paths, saved commands, Custom defaults and settings protections. Existing projects start in Custom, may show advisory detection and an explicit opt-in to Guided, and do not offer managed setup or dependency actions until adopted. Preserve the saved Custom command when opting into Guided; selecting an arbitrary command selects Custom visibly. New projects may accept a suggested Guided script or use the existing Custom defaults/command path. Do not silently migrate an existing Custom row or setup support to managed behavior.

- **AC9:** Load existing schema-1 settings and opt one project into Guided. Verify unchanged IDs, paths, saved commands, Custom defaults, and unrelated settings; switch back to the retained command. Verify unreadable or unsupported settings stay protected and read-only, not replaced or rewritten by discovery or migration.

### R9 — Bounded operation ownership

Own and report app-started operations through completion, cancellation and quit; stop owned process groups using existing identity checks and cleanup discipline. Do not signal merely by a reused PID or promise cleanup of deliberately detached descendants. Serialize shared store mutations; waiting approvals are visible and cancellable. Prevent overlapping mutations in the same project or workspace, and prevent dependency installation while a Guided **or Custom** run in that scope is pending or active (and vice versa). Use conservative filesystem identity: aliases must not bypass conflicts, and when overlap cannot safely be ruled out, block and explain rather than assuming paths are distinct. Do not replace in-use versions; unrelated ready projects may still run. External work is outside complete app visibility. Keep a provider transaction unresolved and block conflicting work until its outcome is confirmed or safely reconciled; report cleanup failures, not rollback.

- **AC15:** Try duplicate work, a dependency install against a running Custom workspace member via a path alias, and a run during a conflicting install. Observe conflict explanations and no overlapping work. Submit two unrelated tool setups, cancel the waiting one, and run an unrelated ready project; only the first setup starts and no in-use version changes. On quit or uncertain provider completion, verify owned cleanup or an explicit unresolved outcome that prevents a conflicting retry until reconciliation.

### R10 — App-private mise provisioning

Replace the Node environment/fnm/Node/pnpm rows with one **Project tools** section. **Install mise** appears when absent and downloads the app-managed provider only after explicit approval in Development Setup. **Ready** means that copy is installed and verified, not that any project tool is installed. Reopening setup reuses the verified copy; no routine refetch or automatic install of Node, npm, pnpm or Bun. No new Homebrew or Apple developer tools prerequisite merely to use a supported private prebuilt mise. Preserve the existing Apple developer tools, Homebrew, and general optional GitHub CLI/auth flows.

- **AC18:** On a supported machine without app mise, open Development Setup and decline installation. No fetch occurs. Approve with Homebrew and Apple developer tools absent: only mise is downloaded and verified; reopening reports Ready without a new download or project tools. Compare the other setup actions to their existing flows.
- **AC19:** Cancel or interrupt provider preparation, including while quitting, or supply a failed integrity check. No unverified copy becomes Ready; show progress, failure/cancellation or unresolved state as appropriate. On reopening reconcile the actual provider state and require fresh approval for any missing install. Verify artifact provenance and integrity on each supported target before rollout.

### R11 — Trusted provider operations and unchanged Terminal

Run provider operations in a controlled, trusted app-owned context using explicit paths and app-owned storage/configuration only, without loading user or repository mise configuration or using discovered executables, shell startup, Homebrew or fnm fallback. Remove **Optional shell configuration** from the new flow. Do not write profiles, activate mise, install shell hooks/shims, change terminal defaults, or migrate or uninstall existing fnm, Homebrew pnpm, user mise or prior shell setup. Custom continues to use the historical shell environment rather than this provider context.

- **AC20:** Supply detectable user and repo mise config, shell hooks and competing tools that would change behavior if loaded. Inspect and approve provider/tool setup: no such config or hooks are consulted by provider operations, no unapproved binaries are used, no repo scripts run, and setup touches only app-owned state. Compare user tools, files, Terminal resolution and Custom invocation before and after provisioning and guided use; they are unchanged by the app's setup. Verify there is no optional shell configuration action in the new flow.

## Assumptions, risks, and open decisions

- **A1 — Distribution assumption:** The app download is agreed. Assume a pinned, integrity-verified upstream prebuilt mise in app-private storage, not Homebrew (whose formula has a fish activation hook). Confirm supported platform/architecture, exact artifact provenance and verification, owned cancellation and interruption/relaunch reconciliation. Confirm trusted sources and version verification for supplied project artifacts as well. Do not fall back to a user/global installer if this approach fails.
- **A2 — Bounded first-version parsing:** Use the historical 1 MiB per parsed metadata file limit; lockfiles need only existence checks for discovery. Assume plain versions, numeric Node partials and common semver constraints, with simple relative literal and segment-wildcard workspace patterns. Validate the precise finite ancestor/declaration limits and supported grammar (including exclusions and ambiguous workspace selectors) against representative fixtures. Diagnose unsupported membership or selectors that could change the answer rather than ignoring them. Do not interpret mise configuration as another source. Default/compatibility ordering above is an inferred policy, not a separately agreed preference; validate concrete supported app defaults and compatibility rules for Node/npm/pnpm.
- **A3 — Compatibility defaults carried forward:** Explicit Guided adoption for existing projects, suggested `dev`, inferred npm, the lockfile commands and conservative workspace conflict behavior carry forward where supported. Check adoption and conflict messages with existing Custom projects and path aliases; no migration or external-process exclusion guarantee is implied.
- **Risks and required evidence:** Same-Node manager coexistence is not established by the current installer; AC8 is required supported-machine evidence, not merely a PATH assertion. Verify that provider context and manager controls hold against user/repo configuration and hidden downloads (AC8, AC20), and that cancellation or interruption cannot leave a falsely verified provider/tool or an overlapping installer (AC15, AC17, AC19). If safe capability cannot be demonstrated on a target, report that limitation rather than weakening pins, approval or isolation. Approved scripts may mutate shared dependencies or have other user-access side effects, and external changes can race reinspection. Documentation authoring did not run implementation tests, builds, installs or live acceptance.
