# Mise and Guided Project Setup Implementation Plan

## Build sequence

Build on the verified private provider and managed project workflow, remove the superseded arbitrary-command paths in Step 4.3, then verify the complete app. Steps 1.1–4.2 (including completed follow-ups) and their evidence remain as historical records; their Custom and adoption promises are superseded for rollout by the current spec and Step 4.3.

1. [Establish the baseline](#phase-1--establish-the-baseline)
2. [Prove mise and switch Development Setup](#phase-2--prove-mise-and-switch-development-setup)
3. [Suggest a run command when you add a project](#phase-3--suggest-a-run-command-when-you-add-a-project)
4. [Add dependency approval and operation ownership](#phase-4--add-dependency-approval-and-operation-ownership)
5. [Verify the complete app](#phase-5--verify-the-complete-app)

Delivery boundary: one SOW and one user-facing rollout after final acceptance. Intermediate builds are private review increments, not launches. No deployment or publication is part of this plan.
Governing spec: [spec.md](spec.md). The neighboring overview summarizes it; repo-aware-execution is historical, not a dependency.

## Execution constraints

- Work from the repository root and preserve unrelated work. During execution only check boxes unless the user explicitly agrees to a plan change; record the change, rationale and actual agreement in [evidence/changes.md](evidence/changes.md). Escalate material conflicts before affected work; do not relax exact pins, consent or isolation to pass a gate.
- Record check/action, outcome and material caveat in each step's linked evidence; no empty notes or routine transcripts. Check verification only when required checks pass and evidence is recorded. Leave failed, blocked, skipped or waived checks unchecked; record why, who can unblock where known, and next action. Keep actual manual approvals in supervised workflow state where applicable; a box is not approval, acceptance or release.
- Deterministic checks use fakes, temp trees, isolated homes and benign local processes. No real downloads or machine changes by default. Separately obtain supported-machine/disposable-host access and explicit approval for each live gate's downloads, installs, interruption, network toggles and any credential/installer handoffs. This plan does not grant them. No skipped or zero-test result counts as proof.
- Use the checked-in `dev-manager` shared scheme and hosted `dev-managerTests` test target. `xb` below is a proposed execution-shell helper, not a repo command or new file. Confirm installed Xcode, destination and a disposable derived-data path in Step 1.1. Unsigned builds do not prove installed-app behavior.

```sh
xb() {
  /usr/bin/xcodebuild -project dev-manager.xcodeproj -scheme dev-manager \
    -configuration "${CONFIGURATION:-Debug}" -destination 'platform=macOS,arch=arm64' \
    -derivedDataPath "${DEV_MANAGER_DERIVED_DATA:?set an isolated derived-data path}" \
    CODE_SIGNING_ALLOWED=NO "$@"
}
```

For named suites below use `xb test -only-testing:dev-managerTests/<Suite>` (repeat the flag for combined suites) and check that intended cases actually execute. Suites marked proposed are added and named in their owning steps. Existing `ProjectStoreTests.swift` uses free functions; use the whole target for those regressions, not a filename selector. The live gates are separately supervised manual workflows, not default-suite tests.

## Phase 1 — Establish the baseline

**Do:** Establish the current contract and test environment without changing source, settings or the machine's provisioning state.

**Don't:** Fix baseline failures or invoke real setup actions.

**Done when:** Step 1.1 records the baseline and a reviewer can distinguish known failures from regressions; unresolved blockers stop affected phases.

### Step 1.1 — Record supported targets, behavior and consumers

Requirements / acceptance: R5, R8, R10, R11 (comparison inputs only).

**Do**

- [x] Read the README, project/scheme, `App/ContentView.swift`, `Projects/ProjectStore.swift`, `Runs/` and `Provisioning/` (paths under `dev-manager/`), and their tests. Inventory setup actions, fnm/optional shell/debug fixture producers and consumers, schema and saved defaults, Custom environment and run/quit ownership. Confirm documented Apple Silicon/macOS 15+ scope and current CLT and Homebrew GUI handoffs, prerequisites and optional gh/auth; do not extend support.
**Done when**

- [x] Record Xcode/destination and run `xb build` and `xb test` on the existing checkout before edits, using isolated build/test outputs. Capture intended test execution and failures without inferring a green baseline. Identify Terminal/profile, tool and app-state comparison points for approved live checks without invoking setup or editing the user's files.

Evidence location: [evidence/step-1.1.md](evidence/step-1.1.md)

## Phase 2 — Prove mise and switch Development Setup

**Do:** Implement real private mise acquisition, verified managed storage and exact tool invocation. Wire them into normal Development Setup in Step 2.3 and prove them on the supported target in Step 2.4 before auditing and removing superseded code in Step 2.5.

**Don't:** Add repo inspection or auto-setup, fetch mise from a project action, or roll out the new screen separately. Keep Custom and unaffected setup routes working. Use the normal Development Setup screen for manual proof, not a separate UI entry point.

**Done when:** Steps 2.1–2.3 pass and Step 2.4 records the accepted early feasibility proof and combined deterministic results before Step 2.5 begins. Step 2.5 then records the source audit, obsolete code removal and setup parity before Phase 3.

### Step 2.1 — Acquire and reconcile a verified private mise

Requirements / acceptance: R10/R11; AC18, AC19, AC20 (provider/backend portions; normal setup parity in Step 2.5 and final UI/comparison in Step 5.2).

**Do**

- [x] Propose a private provider service under `Provisioning/` with injectable download, integrity and process seams; use `ProvisioningCommandRunner`/`ProvisioningOwnedProcess` where their ownership and controlled environment suffice. Validate A1: select a pinned upstream prebuilt artifact for each supported target; record official source, immutable identity, provenance, expected integrity anchored to trusted reference material, and version verification before approving real acquisition. Verify no installer script/hooks/shims, Homebrew or CLT dependency; no user/global fallback or platform expansion.
- [x] Stage only after explicit Development Setup authorization, verify before atomic promotion, and reuse verified copies. Persist transaction ownership and reconcile on launch/reopen and quit, including cancellation during acquisition, interruption near promotion and unconfirmed cleanup. Never mark partial/unverified state Ready or automatically repair/refetch; isolate staging and require fresh consent for missing work. Set explicit app-private cwd, environment, storage and config; exclude user/repo config, shell startup and discovered binaries.
**Done when**

- [x] Limit the automated acquisition checks in proposed `PrivateMiseProvisioningTests` to three: no download without explicit approval; an integrity failure never shows Ready; interrupted staging cannot show Ready after relaunch. Use local files and a minimal downloader stand-in, not a fake HTTP server, large mocks or a test per progress state. These checks cover safety invariants, not real downloads or the full acquisition experience; see [Step 2.4](#step-24--prove-provider-supply-and-exact-invocation-on-the-supported-machine).

Evidence location: [evidence/step-2.1.md](evidence/step-2.1.md)

### Step 2.2 — Resolve and invoke exact managed tools without network fallback

Requirements / acceptance: R2/R4/R11; AC4, AC5 (inventory/policy inputs), AC8, AC20 (backend portions; Steps 3.1, 2.4 and 5.2 complete the checks).

**Do**

- [x] Replace the accepted prototype's catalog and installer with a managed service under `Provisioning/` using documented mise CLI operations. Keep Step 2.1's pinned, verified bootstrap unchanged. Let mise own official version discovery, acquisition, built-in source/integrity checks, install layout and inventory. Keep versions side by side in one app-private context; block repo/user config, custom URLs and alternate backends without disabling provider checks. Do not write tool lockfiles or receipts, copy installs into app-owned staging layouts, rely on internal paths, or claim separate per-tool checksum enforcement. After interruption, re-inspect mise's actual inventory and validate before reuse; Step 2.3 owns unresolved operation coordination and fresh consent, not indefinite app-managed staging.
- [x] Support Node/npm/pnpm based on actual invocation capability, not a patch-version list. Feed recognition already available verified facts and cached candidates only; propose valid exact pins directly. For a range/default lacking a viable installed/cached choice, provide a separate read-only mise version query for **Set up requirements**, not for recognition or Run. Apply R2's range/default policy and return an exact proposal for fresh approval before mutation; report offline/no-match failures with retry or Custom, no guessing or narrowing. Accept only approved exact install requests. No separate version browser.
- [x] Add the minimum structured invocation primitive in `Runs/ProcessLauncher.swift` or a narrowly shared helper. Validate selected exact versions with mise's offline inventory and absolute returned paths, containment and effective version checks. Discover bundled npm from the selected installed Node; a standalone npm pin never falls back. Use explicit argv, registered workload cwd, controlled child selection and noninteractive stdin; JS entry points use selected Node. Prevent provider/shim auto-install and pnpm switching/runtime downloads even with conflicting repo settings, using only understood major-specific safeguards; fail closed for unknown majors or unverified controls. Leave Custom and approved package-script semantics intact. Run never fetches tools or installs dependencies; the manager must not download tools implicitly even during approved dependency installation.

**Done when**

- [x] `ManagedToolchainTests` and `ManagedInvocationTests` use local helpers and fake CLI responses to prove trusted inputs, containment and exact inventory/path validation; offline selection and cache-only recognition inputs; exact pins outside cached candidates; range/default discovery only on explicit setup, with no install before exact approval and no offline substitution; interrupted installs require reinspection; bundled and standalone npm/no fallback; same-Node manager coexistence; supported pnpm safeguards and fail-closed unknown majors; literal args, cwd/stdin, child selection and owned cleanup. Check `ProjectRunnerTests` for unchanged Custom. Fakes do not establish live provider compatibility (Step 2.4).

Evidence location: [evidence/step-2.2.md](evidence/step-2.2.md)

### Step 2.3 — Bind consent and own shared store transactions

Requirements / acceptance: R3/R7/R9/R10; AC7, AC14, AC15, AC17–AC19 (private provider, queue and normal setup wiring; legacy cleanup in Step 2.5, project workflow in Steps 3.3 and 4.2, and composed proof in Step 5.2).

**Do**

- [x] Add proposed shared-store transaction coordination under `Provisioning/` and wire the real provider into `ProvisioningModel`, `ProvisioningView`/`ProvisioningStatusView` and quit ownership (`App/DevManagerApp.swift`, `App/AppLifecycle.swift`). The initial wiring composed the Project tools section with an injected owner; the normal-screen follow-up below replaces that entry strategy without deleting the legacy implementation or adding repo actions. Preserve independent Apple developer tools, Homebrew and optional gh/auth routes.
- [x] Accept only the authorized exact artifact set and bound target/inputs; support revalidation before starting (including after waiting) and before publishing completion. Serialize mutations including provider preparation, retain unresolved ownership across restart, cancel waiting work without starting it and never replace verified in-use versions. Treat partial success as inventory to reverify, not rollback; fresh inspection and approval for retry. Expose progress, verified readiness, failed/cancelled and unresolved states.
- [x] Independently review the normal Setup → Development Setup wiring: one production managed store owner shared with Quit, **Project tools** replacing the legacy runtime and shell rows in Debug and Release with no fallback, mise-only consent, and hidden obsolete Advanced actions. Run a small deterministic presentation/consent check, focused setup/auth/Custom regressions and isolated Debug and Release builds. The user approved this wiring before Step 2.4, not a live install or rollout.

**Done when**

- [x] Proposed `ManagedStoreOperationTests` exercise coordination deterministically: two setups with cancellable waiting, stale consent, partial success requiring reinspection and fresh approval, uncertain ownership blocking conflicting work across restart, and independent read/use of unrelated verified versions. Leave acquisition lifecycle proof to [Step 2.1](#step-21--acquire-and-reconcile-a-verified-private-mise) and [Step 2.4](#step-24--prove-provider-supply-and-exact-invocation-on-the-supported-machine). Run existing `ProvisioningModelOperationTests`, `GitHubGroupPresentationTests` and `GitHubLoginCoordinatorTests` for unaffected routes and quit coordination.

Evidence location: [evidence/step-2.3.md](evidence/step-2.3.md)

### Step 2.4 — Prove provider supply and exact invocation on the supported machine

Requirements / acceptance: R4/R9/R10/R11; AC8 (early feasibility, not composed acceptance), AC15/AC18–AC20 (partial evidence; Step 5.2 owns composed proof).

**Do**

- [x] Record the user’s real mise installation through normal **Setup → Development Setup**, before Command Line Tools or Homebrew, and the verified mise shown in the screenshot. This used the prior consent UI, not the current one-click flow.
- [x] Record the approved live production-service compatibility proof: same exact Node with pnpm A → B → fresh process A offline, effective paths and versions, bundled and exact standalone npm, and missing exact pins without fallback. Record the offline conflict observations and their limits; online pnpm protections remain for Step 5.2.

**Done when**

- [x] Record the combined deterministic checks and isolated Debug build alongside live artifacts, approvals, logs and caveats. The user accepted this narrowed early feasibility proof and cleared Step 2.5 to begin. This is not composed acceptance or rollout approval.

Evidence location: [evidence/step-2.4.md](evidence/step-2.4.md)

### Step 2.5 — Audit setup consumers and remove superseded wiring

Requirements / acceptance: R5/R8/R10/R11; AC18–AC20 (normal setup source and deterministic parity; Step 5.2 owns composed live acceptance).

**Do**

- [x] With Step 2.4 early feasibility accepted, audit producers and consumers across Debug and Release, tests, previews and README before deleting any old paths. Confirm normal setup can use the proved production provider and Custom remains independent; no Guided consumer or fixture from a later phase is required.
- [x] Remove the now-unreachable fnm/Node/pnpm and shell presentation code, obsolete runtime installer/policy/context, profile mutation code, and obsolete `ProvisioningFixture`/debug handoff wiring in `Provisioning` views/model and `ContentView`. Retire only tests tied to removed contracts. Keep shared runners/inspectors and `ShellEnvironment` behavior for surviving consumers. Update README setup instructions to reflect the normal setup flow without documenting Guided as available yet. Do not modify terminals or profiles or remove user legacy shell blocks, installed tools or fixture files.
**Done when**

- [x] Account for surviving consumers and confirm no legacy mutators, setup actions or debug fixture wiring remain reachable. Rerun the Step 2.3 deterministic setup check with isolated fixed states to verify **Project tools** presentation, **Install** click wiring to explicit mise-only consent, and that Ready reflects verified provider state independently of projects or dependency status. Confirm no shell action or legacy file migration/removal. Compare Apple developer tools, Homebrew, optional gh/auth and independent Custom with Step 1.1. This proves wiring and parity, not the acquisition lifecycle covered by [Step 2.1](#step-21--acquire-and-reconcile-a-verified-private-mise) and [Step 2.4](#step-24--prove-provider-supply-and-exact-invocation-on-the-supported-machine). Run these checks with the existing setup operation/presentation and Custom regressions, and build Debug and Release before Phase 3; no Guided implementation or live actions are needed for these checks.

Evidence location: [evidence/step-2.5.md](evidence/step-2.5.md)

## Phase 3 — Suggest a run command when you add a project

**Do:** Add bounded detection, explicit Guided adoption, tool approval and managed Run on the production provider and normal Development Setup screen already wired in Step 2.3 and exercised for early feasibility in Step 2.4.

**Don't:** Offer dependency installation yet or expose an intermediate default flow outside private review. No detection-time process, network or project writes; no project-side mise acquisition.

**Done when:** Run this phase's suites together with the managed store/launch suites and `xb build`. Compose add → missing → Run blocked → approve exact tools → reinspection → Guided launch and second-project reuse, alongside an independently usable Custom project. Verify no dependency action or implicit setup and record in Step 3.3 evidence.

### Step 3.1 — Read bounded metadata and explain a concrete resolution

Requirements / acceptance: R1/R2; AC1–AC6, AC16 (core portions; actions, cwd and visible provenance in Steps 3.2–3.3 and 5.2).

**Do**

- [x] Add proposed read-only metadata/resolution code under `Projects/`. Bound parsed files to 1 MiB and validate finite ancestor, declaration and pattern limits against representative A2 fixtures before fixing the grammar. Inspect lockfile presence only; enforce file containment including symlink/alias escapes, stop at enclosing Git boundary if present, require membership in nearest applicable declared workspace, never scan descendants. Diagnose unsupported/ambiguous or unsafe inputs without interpreting shell or mise config.
- [x] Keep detection purely declarative; resolve separately using already available verified inventory and cached candidate facts from Step 2.2 (no network or execution during local recognition or suggestions). Apply package/workspace selector and engine rules, exact pins first, highest compatible installed then compatible stable candidates for ranges, and R2 default policy when unconstrained. Leave missing candidate discovery to explicit **Set up requirements** before exact approval. Explain manager selection, warnings, default/ancestral sources and blocked states; offer real scripts only, with `dev` suggested where valid and unusual names treated literally or diagnosed.
**Done when**

- [x] Proposed `ProjectMetadataTests` and `ProjectResolutionTests` cover the AC1–AC6 and AC16 fixture cases: non-Git/missing/malformed, true vs unrelated workspace, selector and engine conflicts, lockfile authority and Yarn/Bun, unavailable pin, installed and provisionable ranges/defaults, oversized and shell-like data, and an escaping symlink with no open of the target. Assert no network/process/write calls, no descendant scans and unchanged registered cwd.

Evidence location: [evidence/step-3.1.md](evidence/step-3.1.md)

### Step 3.2 — Keep Custom settings and lease run scope while adding Guided dispatch

Requirements / acceptance: R4/R5/R7–R9; AC6/AC8 (dispatch), AC9, AC10, AC14/AC15 (run/storage portions; full composition in Steps 4.2 and 5.2).

**Do**

- [x] Update `Project.swift`, `ProjectStore.swift` and consumers atomically: read schema-1 projects as Custom with unchanged IDs, paths and saved commands/default; persist explicit Guided selection without replacing the Custom command. Keep unsupported/unreadable files protected and atomic writes; discovery alone never saves. Review format choice and downgrade behavior against these guarantees before implementation.
- [x] Wire `ProjectRunner`, `ProcessSupervisor`, `ProcessLauncher` and `RunJournal` as needed to select the structured path only for Guided. Keep normal Custom zsh/`ShellEnvironment` and stdin/log/Stop behavior; use existing process identity and recovery discipline, not just PID, and do not use shell readiness signaling to infer managed startup. Revalidate Guided inputs before start; snapshot running command so edits apply next start. Introduce proposed project/workspace lease registry, with both modes claiming conservative identity/scope before pending start and retaining ownership until confirmed cleanup. Admit no conflicting mutation; ambiguous overlaps block with explanation.
**Done when**

- [x] Whole test target covers `ProjectStoreTests.swift` regressions and new schema/adoption/write-failure cases; `ProjectRunnerTests` plus proposed `GuidedRunTests` and `WorkspaceLeaseTests` exercise structured and Custom launch from registered cwd, output, stop/quit cleanup, double-start, changed inputs, independent Custom with missing mise, path aliases and ambiguous scope. No provider installation on Run or script failure.

Evidence location: [evidence/step-3.2.md](evidence/step-3.2.md)

### Step 3.3 — Present suggestions and approve project tools from the project

Requirements / acceptance: R1–R3/R5/R7–R9; AC1–AC7, AC9/AC10, AC14/AC15/AC17 (workflow portions; composed live checks in Step 5.2).

**Do**

- [x] Wire `ContentView`, project detail/settings views and a proposed workflow model to inspect on add/relevant refresh, offer Guided or Custom, and never silently adopt existing rows. Preserve retained Custom command; choosing an arbitrary command visibly selects Custom. Guided banner separates tools from dependency status and shows versions, sources, command, missing tools and inspection/wait/progress/outcome states. Route missing mise to Development Setup without fetch.
- [x] Bind **Set up requirements** consent once to the displayed missing exact versions and target identity/workspace scope. Reinspect metadata and verified availability before setup/Run and after mutations/failure; revalidate on dequeue and before completing to reject stale approval/result. Compose with the shared store queue and project/workspace ownership; no dependency install or repo scripts in setup. Reuse verified shared tools.
**Done when**

- [x] Proposed `ProjectWorkflowTests` drive add and project actions with fake services and temp fixtures: show useful suggestions and diagnostics without side effects, guard missing provider/tools, approve once, show visible waiting/cancel/reinspection and reuse, invalidate declarations or replaced target before/while waiting/during work, and preserve Custom behavior/adoption. Check partial failure and fresh retry rather than readiness from stale completion.

**Approved follow-up — Compact Add Project and installed-version choices (AC4, AC9)**

- [x] Apply the updated R1–R3/R8 contract: compact Add with no mode toggle; usable script suggestion or editable Custom fallback; installed-only flexible Node/pnpm choices from cached managed inventory; exact per-project preferences editable in existing Project Settings; and deferred exact resolution only through explicit requirements setup.
- [x] Extend existing focused checks for compact Add and Custom compatibility, zero/one/multiple eligible versions, pins and bundled npm, cache-only Add and offline Run, preference persistence after another project installs a newer version, and exact approval and verified persistence for deferred choices without stale Ready. Record results in Step 3.3 evidence. No new harness required. A manual user preview need not be performed now; Step 5.2 retains normal-app acceptance.

**Approved Add handoff:** Keep preview cache-only. **Add & Set Up** saves and selects a Guided project before requesting its existing requirements setup; **Add** for Custom only saves. Present any exact missing-tool review after Add closes. Its separate **Install** approval is unchanged, and cancelling leaves the project saved. Already verified tools go Ready without a review.

Evidence location: [evidence/step-3.3.md](evidence/step-3.3.md)

## Phase 4 — Add dependency approval and operation ownership

**Do:** Add separately approved dependency installation and complete conflict/quit handling across operation types.

**Don't:** Gate Run on dependency history, install on Run, retry unlocked, or claim rollback of manager side effects.

**Done when:** Run Phase 4 suites with `ProjectWorkflowTests`, `WorkspaceLeaseTests`, `ProjectRunnerTests` and `xb build`. Compose an approved fake/local install and subsequent Run, plus stale approval, Custom alias conflict, queued tool setup cancellation and quit during owned work. Record in Step 4.2 evidence.

### Step 4.1 — Run the approved dependency command on the selected toolchain

Requirements / acceptance: R4/R6/R7; AC11–AC14 (backend portions; integrated approval in Step 4.2 and live proof in Step 5.2).

**Do**

- [x] Add a proposed dependency operation in `Projects/` using the managed invocation/owned process seams. Implement the install policy in [R6](spec.md#r6--separate-dependency-approval): resolve the operation for approval and pass that same command, exact toolchain, registered cwd and workspace scope to execution after revalidation. Stream bounded output with a finite install deadline independent of dev-server readiness and no interactive stdin.
**Done when**

- [x] Proposed `DependencyInstallTests` capture argv, manager, exact tool version and cwd at the launch seam for npm and pnpm with and without applicable lockfiles, and compare them with R6 and the approved operation. Inject a locked failure and verify the launch trace contains no unlocked retry; benign local processes exercise output, long-running timeout, nonzero, EOF/input-required failure and cancellation with owned cleanup or explicit uncertainty. No implicit install on Run.

Evidence location: [evidence/step-4.1.md](evidence/step-4.1.md)

### Step 4.2 — Connect install approval to leases and quit

Requirements / acceptance: R5–R9; AC10–AC15/AC17 (composed deterministic portions; final live in Step 5.2).

**Do**

- [x] Connect **Install dependencies** in project detail/workflow only for adopted Guided with verified tools. Disclose exact command/version/cwd, shared-workspace impact and lifecycle script execution before separate approval. Use the same scope leases for both run modes and mutations, conflict in either direction including pending work, revalidate stale approval/identity and re-inspect after failure or mutation without restarting live runs.
- [x] Compose ProjectRunner and operation termination in `AppLifecycle`/`DevManagerApp` with provider and gh/auth cleanup. Cancel queued work, prevent racing starts/removals from losing ownership, keep unresolved provider transactions blocked until safely reconciled, report cleanup failures and detached/external limitations. Show bounded install output and result separately from tool readiness and dev-server status. Update README to distinguish Guided, Custom and the separate approvals for mise, project tools and dependencies.
**Done when**

- [x] Proposed `ProjectOperationLifecycleTests` exercise duplicate operations, Custom workspace alias vs install and inverse, ambiguous overlap, independent ready run during serial store work, waiting cancellation, declarations/identity changing before/dequeued/during work, partial setup and fresh approval, output/cancel/quit and unresolved ownership across relaunch; assert no overlapping work, false ready or fabricated rollback. Compare disclosure to executed operation and confirm no unapproved launch.

Evidence location: [evidence/step-4.2.md](evidence/step-4.2.md)

**Approved follow-up — Dashboard continuity**

- [x] Check only the selected reopened Guided project once per session via the offline requirements flow, joining startup inventory warm if in progress. Show the last launched, settled dependency install result and date in the existing Dependencies icon/Info when no live state takes precedence. Verify with the existing local workflow and operation fixtures; no live work or Phase 5 checks.

### Step 4.3 — Remove arbitrary-command projects and protect legacy registrations

Requirements / acceptance: R1–R9, R11; AC1–AC17, AC20 where affected by the removal. Step 5 retains full composed acceptance.

**Do**

- [x] Remove the Custom fallback, command editor, mode controls and shell project launcher, including obsolete consumers and tests. Keep a single primary declared script and versions in Add/Settings; reject unsupported new folders with a clear reason, but keep compatible missing tools on the existing exact approval path.
- [x] Read schema 1/2 without rewriting, preserving identity/path and usable Guided selections and preferences. Keep scriptless registrations inert with short remove/re-add guidance and no migration or auto-adoption. On explicit save write schema 3 atomically without obsolete commands; verify older readers reject it safely and unreadable files stay untouched. Removing a registration must not change or delete the repository or tools.
- [x] Preserve direct managed launch and existing operation ownership (streaming, cwd, EOF, Stop, quit, old journal recovery and scope conflicts), all setup and dependency consent, exact version behavior and unchanged Terminal. Update user-facing documentation to match the new contract.

**Done when**

- [x] Run focused local workflow, launch/ownership and storage regressions with existing fixtures (use the whole test target for free-function store tests). Cover unsupported Add, compatible missing tools, retained Guided intent and inert legacy rows without side effects, protected files and schema saves, and two managed workspace members with alias conflicts. Check affected Debug and Release wiring with isolated builds. Record results and limits; no live work in this step.

Evidence location: [evidence/step-4.3.md](evidence/step-4.3.md)

**Approved follow-up — pnpm dependency review (R6/AC12)**

- [ ] Read pnpm workspace membership without validating unrelated settings. Let pnpm own ordinary install settings and build policy; keep only install-review checks needed for the approved tools, folder, scope and lock mode. Leave npm, the `.npmrc` boundary and Start unchanged.
- [ ] Exercise normal review and approval with an unchanged bill-split-shaped fixture, ancestor membership with ordinary settings, and targeted scope/lock/tooling rejections. Run isolated hosted Debug tests and an unsigned Release build; no live installs or Phase 5 work.

## Phase 5 — Verify the complete app

**Do:** Verify the complete, production-composed app as the single rollout candidate. Start after Step 4.3 passes. Normal setup wiring and setup cleanup are already complete from Steps 2.3 and 2.5.

**Don't:** Switch setup screens again, remove user files, installed tools, legacy profile blocks, fixture files or historical docs, or publish or deploy.

**Done when:** Step 5.1 full deterministic regression and Debug/Release builds and Step 5.2 composed live proof pass; review each AC against its linked evidence before rollout. Missing live proof blocks rollout even with passing deterministic checks.

### Step 5.1 — Run full deterministic app regression and build both configurations

Requirements / acceptance: R1–R11; full deterministic regression after composition, not a substitute for Step 5.2.

**Do**

- [ ] Verify managed project routes, provider/tool and dependency approval, ownership and quit, unsupported Add and inert legacy registrations. Rerun unaffected Step 2.5 setup presentation/operation checks and Step 4.3 regressions against the full app; confirm tool readiness remains separate from dependency status and no legacy files are migrated or removed. Review README for accurate supported-project, remove/re-add and separate approval instructions.
**Done when**

- [ ] `xb test`, `xb build`, and `CONFIGURATION=Release xb build` pass with intended deterministic coverage. Record full app regression and both build results before Step 5.2.

Evidence location: [evidence/step-5.1.md](evidence/step-5.1.md)

### Step 5.2 — Exercise the rollout candidate through the normal app UI

Requirements / acceptance: R1–R11; composed live acceptance, not a substitute for earlier gates.

**Do**

- [ ] Obtain separate supported disposable-host approval/access for running the production-composed Release app, clean and populated state fixtures, approved downloads/installs, quit/interruption, network control and any required installer/auth access. Use normal app entry points rather than injected services; record app revision, artifact identity and host. Exercise the current Development Setup from clean state without private mise, CLT or Homebrew: opening without clicking **Install** does not fetch; clicking **Install** installs only mise; reopening shows verified Ready without refetch. Check cancellation/interruption (including quit and relaunch), checksum rejection and reconciliation without automatic repair or false Ready. Compare preserved setup flows against Step 1.1 and confirm no shell action remains.
- [ ] Through the normal UI exercise AC8 with real registered projects (same Node for pnpm A → B → quit/relaunch offline → A, child paths/versions and cwd, online/offline missing pins without fetch or fallback, bundled and working exact nonbundled npm, unavailable npm without substitution, and pnpm switch/runtime-request configs, including with network available to confirm protections). Use observable request/process/store results; record official source and built-in verification observations and limits without inferring universal independent checksums. Compare Terminal/profile, legacy tools and repository files before/after; confirm provider/tool setup ignores competing configs/hooks and touches only app state. No skipped AC8 case qualifies; no separate verifier is required.
- [ ] Walk Add/detection with supported and rejected folders, visible resolution sources, workspace vs unrelated ancestors, retained Guided choices, inert schema-1/2 registrations, protected settings and explicit schema-3 saves. Verify remove/re-add guidance and no folder or tool changes on removal. Exercise exact tool approval, reuse, stale/partial/cancel recovery and workspace alias conflicts with retained and newly added managed workspace members. Walk Run without dependencies, Run/Stop/quit/logs and changed script on next run, then separate dependency consent for the four commands, locked failure, finite lifecycle and cleanup from Phase 4. Use disposable projects and observed process/request/file results; distinguish app actions from approved script effects.
**Done when**

- [ ] Actual observations cover the AC index below, including no unexpected fetch, execution, profile or project mutation and no false cleanup/readiness claims. Report missing access, inability to prove no hidden work or any failed criterion as a rollout blocker, not a deterministic substitute.

Evidence location: [evidence/step-5.2.md](evidence/step-5.2.md)

## Final acceptance

Each row names the focused owner evidence; [Step 5.2](evidence/step-5.2.md) adds normal-app acceptance for every row. Earlier proof is partial wherever it uses fakes, local stand-ins or provider-level live invocation.

| Acceptance | Requirement | Focused owner evidence |
| --- | --- | --- |
| AC1 | R1 | [3.1 read-only inspection](evidence/step-3.1.md), [3.3 add action](evidence/step-3.3.md) |
| AC2 | R1 | [3.1 diagnostics and non-Git](evidence/step-3.1.md), [4.3 rejected unsupported Add](evidence/step-4.3.md) |
| AC3 | R2 | [3.1 declared scripts](evidence/step-3.1.md), [3.2 literal launch](evidence/step-3.2.md), [3.3 suggestions](evidence/step-3.3.md) |
| AC4 | R2 | [2.2 inventory and policy inputs](evidence/step-2.2.md), [3.1 resolution](evidence/step-3.1.md), [3.3 visible sources](evidence/step-3.3.md) |
| AC5 | R2 | [3.1 conflicts and unsupported inputs](evidence/step-3.1.md), [3.3 attention/warnings](evidence/step-3.3.md) |
| AC6 | R2 | [3.1 membership/provenance](evidence/step-3.1.md), [3.2 registered cwd](evidence/step-3.2.md) |
| AC7 | R3 | [2.3 authorization and shared store](evidence/step-2.3.md), [3.3 missing tools, routing and reuse](evidence/step-3.3.md) |
| AC8 | R4 | [2.2 offline and structured seams](evidence/step-2.2.md), [2.4 accepted early feasibility](evidence/step-2.4.md), [3.2 managed dispatch](evidence/step-3.2.md) |
| AC9 | R8 | [3.2 schema and protected files](evidence/step-3.2.md), [4.3 inert legacy, schema 3 and retained Guided choices](evidence/step-4.3.md) |
| AC10 | R5 | [3.2 managed run lifecycle](evidence/step-3.2.md), [4.2 composed quit](evidence/step-4.2.md), [4.3 direct launch and legacy journal recovery](evidence/step-4.3.md) |
| AC11 | R6 | [3.2 Run without installs](evidence/step-3.2.md), [4.1 separate operation](evidence/step-4.1.md) |
| AC12 | R6 | [4.1 command matrix](evidence/step-4.1.md), [4.2 disclosure and approval](evidence/step-4.2.md) |
| AC13 | R6 | [4.1 finite lifecycle](evidence/step-4.1.md), [4.2 output and outcome](evidence/step-4.2.md) |
| AC14 | R7 | [3.3 stale tool approval/completion](evidence/step-3.3.md), [4.2 stale install and run interactions](evidence/step-4.2.md) |
| AC15 | R9 | [2.3 store ownership](evidence/step-2.3.md), [3.2 run leases](evidence/step-3.2.md), [4.2 composed conflicts and quit](evidence/step-4.2.md), [4.3 managed workspace conflicts](evidence/step-4.3.md) |
| AC16 | R1 | [3.1 bounded read and symlink fixtures](evidence/step-3.1.md) |
| AC17 | R7 | [2.3 partial transactions](evidence/step-2.3.md), [3.3 reinspection and renewed approval](evidence/step-3.3.md) |
| AC18 | R10 | [2.3 consent/presentation](evidence/step-2.3.md), [2.4 user-reported mise install](evidence/step-2.4.md), [2.5 normal setup parity](evidence/step-2.5.md) |
| AC19 | R10 | [2.1 integrity and reconciliation](evidence/step-2.1.md), [2.3 normal setup readiness wiring](evidence/step-2.3.md) |
| AC20 | R11 | [2.4 isolated live compatibility and limits](evidence/step-2.4.md), [2.5 shell-action removal and parity](evidence/step-2.5.md) |

## Rollback and recovery

- If the supply/isolation gate fails, stop before legacy cleanup and Phase 3; revert the normal setup wiring and its private provider changes together if needed. On partial provider/tool acquisition, reconcile recorded ownership and actual verified inventory first. Keep verified usable copies; isolate unverified staging and block conflicting work while ownership is uncertain. No automatic repair, uninstall or legacy shell changes; retry only under fresh approval.
- Keep the project schema, readers, writers and consumers together. Confirm downgrade compatibility or a separately reviewed data recovery path before rollout; do not overwrite protected settings or discard Guided selection by blindly reverting a reader/writer. Older readers reject schema 3 safely; recovery must not rely on restoring discarded commands or automatically converting registrations.
- Cancel dependency work through owned cleanup, report residual workspace state and reinspect before another approved attempt. Lifecycle scripts and shared dependency changes are not reversible by the app. If reverting the Step 2.3 setup replacement or Step 2.5 cleanup, keep its wiring/tests/docs together and account for dependent Guided consumers if already composed; do not leave a broken setup route or Guided references to a removed provider. Do not use rollback as a reason to delete the user's tools, profiles, legacy blocks or fixture files/directories.
