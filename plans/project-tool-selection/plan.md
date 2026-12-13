# Implement user-selected project tools

[Product spec](spec.md) · **Step 6 cleanup and automated checks complete · manual Release acceptance pending** · Baseline: `mise-project-management` at `a0f2f62`

The first milestone is a project that **still starts with the user's chosen tools after a branch switch**. The second is a nested package that **installs dependencies without Dev Manager understanding the workspace**. Ship them together, but review them separately.

Keep the four boundaries already in place: `ManagedToolchain` talks to mise, `ManagedExecutionEnvironment` builds invocations, `VerifiedProject` binds actions to the displayed selection, and `WorkspaceOperations` owns conflicts and recovery. Change what goes through those boundaries. Don't build a second execution path.

## 1. Establish what we can delegate

[Step 1 results and reproduction notes](step-1-findings.md) · Checks complete. See the approved reservation policy below.

Do this before committing to the UI or deleting install safeguards. Use disposable checkouts, an isolated app store and the pinned mise release. Record the actual versions, commands, working folders and observed effects. Don't use a developer's global tools as evidence that the app-managed path works.

- [x] **Version lookup.** Exercise Node LTS, a numeric Node selector such as `22`, latest supported stable pnpm, and exact Node, npm and pnpm releases. Establish which documented provider calls work in the private context, online and offline. Accept only plain exact results from official backends. If a selector isn't supported, ask for an exact release; don't implement a range resolver.
- [x] **Tool identity.** Try an explicit manager choice contrary to `packageManager` and a Node version outside `engines`. Check both pnpm majors currently supported, bundled npm and standalone npm. Observe the actual tools used by the command, a nested script and an install hook. Distinguish a normal refusal by the manager from an unwanted tool switch, download or config-driven execution during a probe.
- [x] **Install scope.** From a nested package, exercise standard installs with the existing private environment and only the controls needed for safe invocation. Include an ordinary monorepo, a Git worktree, a standalone non-Git package, a nested checkout inside a parent workspace, a project `.npmrc`, and configuration that redirects installation. Observe which roots and files the manager uses. Include ordinary pnpm build settings alongside redirect cases.

**Approved for step 5:** use an app-wide reservation when the selected manager might use a workspace inside the normal reservation. Otherwise reserve the physical checkout or standalone folder. A reservation protects other Dev Manager operations, not the filesystem. Keep blocking enclosing workspaces outside that boundary, unsafe redirects and configuration that cannot be checked. Never run a package manager in the project to discover the scope.

## 2. Give a saved selection a complete meaning

**Change:** `Projects/Project.swift`, `ProjectStore.swift`, `ProjectWorkflow.swift` and their storage tests.

- [x] Replace the optional Node/pnpm preferences with one per-registration selection. Represent Node as exact or a pending supported request; represent the manager as bundled npm, exact standalone npm, or pnpm with an exact or pending version. Reuse the existing typed pins. Bundled npm follows Node; never persist its observed version as an independent npm choice.
- [x] Support explicit pending requests without treating them as verified releases.
- [x] Add a schema 4 reader and atomic writer. Keep protections for invalid, unsupported and externally changed settings. Never persist readiness, review tokens or executable paths.
- [x] Keep new writes behind the completed selection flow in step 3. Verify round trips and rejection by the previous reader using disposable settings.

**Verified:** migrated disposable schema 1, 2 and 3 files through the new store, then ran the reader from `9f4bd81` against those schema 4 files. It refused writes and left all three unchanged. The final full run passed 264 tests. The known intermittent `failedIntegrityNeverBecomesReady` failure appeared on an earlier run and passed on recheck.

**Decision after step 2:** keep the selection model and storage protections, not the migration of old choices. The results above describe the transitional build. Step 3 replaces that behavior with the [existing remove-and-re-add flow](spec.md#projects-from-the-old-setup).

## 3. Replace compatibility resolution with suggestions and choice

**Change:** `Project.swift`, `ProjectStore.swift`, `ProjectMetadata.swift`, `ProjectSuggestions.swift`, `ProjectWorkflow.swift`, the Add/Settings sheets, `ProjectVersionRows.swift` and `ProjectRequirementsBanner.swift`.

- [x] Read only the registration ID and folder from known schemas 1–3. Treat every such entry as inactive, including guided projects with exact pins. Reuse the existing old-setup message and **Remove Project** action. Don't inspect the checkout, run setup or offer in-place conversion.
- [x] Write only schema 4 on explicit changes. Keep remaining old entries as ID and folder only, alongside fully configured registrations. Never rewrite on open. Don't mistake a partial or malformed current configuration for an old entry. Keep unknown formats and invalid files protected.
- [x] Switch Add and Settings to `addProject(folderURL:guidedScript:selection:)` and `saveSelection(_:script:for:)`. Require a declared script and both choices. Keep explicit pending requests; remove unconfirmed fields, the schema 3 writer, legacy preference accessors and the temporary file-wide workflow guard. An inactive entry must not block a configured one.
- [x] Replace migration tests with checks for the inactive state behind the banner, mixed old and new registrations across saves and relaunch, removal without deleting files or tools, and fresh choices on re-add. Retain checks for failed writes, external edits and invalid settings.

- [x] Separate the required selected manifest and usable scripts from optional hints. Read hints from the selected folder first, then the enclosing checkout root only for a missing hint. Share the physical checkout lookup with step 5. Keep bounded reads, safe paths, literal script arguments and diagnostics for invalid required inputs. An unusable optional hint must not reject a valid package.
- [x] Replace `ProjectResolution` with a small suggestion function. Return a proposed value, source and any ambiguity for each field. Use the [spec's precedence rules](spec.md#suggestions-not-requirements). Treat lockfiles and `pnpm-workspace.yaml` as presence markers only. Display `engines` as text. Don't intersect constraints, filter installed choices against them, or manufacture a fallback from unsupported manager evidence.
- [x] Use one draft and one set of controls for Add and Settings. Offer installed versions, **Bundled with Node** for npm and a way to enter a plain exact official version without needing it installed. Validate the version's shape and supported invocation capability, not project compatibility. Keep the current choice visible beside a different suggestion. Allow changes even for exact declarations and single-item inventories.
- [x] Keep preview cache-only. **Save** persists without setup. **Add & Set Up** saves and selects first. Only explicit setup or lookup may resolve a pending request. Never pass raw repository text to mise. Show the exact result even if already installed: use **Use versions** when nothing is missing, or let **Install tools** confirm the displayed choices and authorize only the missing set. Cancellation before confirmation leaves the pending choice intact.
- [x] On confirmation, recheck the registration and proposed operation, save the confirmed choices atomically, and bind queued work to the resulting saved selection. A failed save dispatches nothing. A failed or cancelled install leaves confirmed choices selected and missing tools visible. Keep private mise setup, tool installation and dependency installation separately authorized.

**Review steps 2–4 as one functional change.** Don't ship a picker whose choices the old launch path can veto. Until step 5, keep the old install-only checks isolated from Add, tool setup and Start; if they can't safely handle a selection, refuse Install rather than execute a different command.

## 4. Make Ready and Start consume the saved choice

**Change:** `VerifiedProject.swift`, `ProjectWorkflow.swift`, `ManagedStoreOperations.swift`, `ManagedToolchain.swift`, `ProcessSupervisor.swift` and `ProjectDetailView.swift`.

- [x] Run all tool probes in the private context. Reproduce the [warm-cache pnpm case](step-1-findings.md#start-can-install-from-cache-even-when-offline). Verify protections in both the direct and nested manager commands across supported releases, including workspace scripts. A probe or Start that installs configuration dependencies or creates a lockfile fails this check, even offline.
- [x] Accept only configured registrations in the execution path. A pending request needs setup, not a repository fallback. Remove the second call to repository resolution in `VerifiedProject`. Verify the exact saved pair offline using the existing inventory, containment, executable and effective-version checks. Use the same result for display, Start and dependency review. Opening a project never resolves a pending choice remotely or modifies settings.
- [x] Separate tool readiness from script availability. If the selected script disappears, keep the tool selection, disable Start and link to Settings. Do not pick another script. A project-tool refusal belongs in Output; an inability to enforce the selected toolchain belongs in the app's status.
- [x] Replace whole-metadata equality in `ProjectSnapshot.validate` and workflow checks with comparisons of the facts each action depends on. Keep the registration, physical target, saved choice and relevant ownership checks. For Start include the selected script name and body and verified pair. For Install use the separate review facts in step 5. A hint-only edit must not cancel work or make a verified choice disappear.
- [x] Preserve the final check immediately before launch, after queue waits and before publishing results. A material change stops the pending operation, refreshes the display and requires a new action. Do not restart a live process. Keep nested tool selection, streaming output, site discovery, Stop and Quit unchanged.

**Step 4 results:** The verified tools stay Ready if a script disappears. Start checks its body and executable identities again at launch. Hint-only changes no longer cancel Start, setup or a reviewed install. Install still checks workspace members, lockfiles and non-hint manifest contents pending step 5.

**Private-tool check:** Repeated the step 1 warm-cache fixture with Node 24.21.0 and the app's actual `ManagedExecutionEnvironment` in a standalone driver. Tested pnpm 11.1.0, 11.5.0, 11.20.0, 11.28.0, 11.29.0, 11.29.1, 12.4.0, 12.5.0, 12.6.0, 12.15.0 and 12.29.0. Checked root and member scripts, nested commands (including entering another workspace), shadowed binaries, existing and absent lockfiles, redirected caches, `-w` and `--filter`. No probe or Start installed configuration packages, changed a lockfile or contacted the local registry. Some filtered runs wrote pnpm task history, not dependencies.

- pnpm 11 needs the CLI override on direct and nested commands. Some releases ignore it for `--version`, so plain nested version queries also run in the private directory.
- pnpm 12 uses an empty per-launch metadata cache **and** package store offline. A separate store alone still let pnpm write a lockfile. `--ignore-workspace` silently skipped a filtered script, so don't use it. A workspace requiring config dependencies can fail in Output even after Install; don't retry with the shared cache.
- pnpm 12.0.0 through 12.3.0 rejected the existing `--ignore-pnpmfile` control in private probes. They cannot become Ready. mise did not install 11.0.0 in the fixture because of an escaping symlink. These checks are not the Release-app acceptance in step 6.

## 5. Replace workspace interpretation and lockfile policy together

**Change:** `WorkspaceLease.swift`, `WorkspaceOperations.swift`, `ProjectMetadata.swift`, `DependencyInstall.swift`, `ManagedToolchain.swift`, `ManagedExecutionEnvironment.swift` and `DependencyInstallView.swift`.

- [x] Resolve the [install scope decision](step-1-findings.md#decision-needed-before-step-5) and update the spec if the promise changes. Do not replace existing checks until the agreed boundary can be enforced. Keep the registered working folder separate from the physical reservation. For installs reserve the enclosing checkout, or the selected folder for a proven standalone package. Recognize `.git` directories and worktree files without loading Git configuration. Keep alias, ancestry and target-replacement checks. Never infer membership from file patterns.
- [x] Have `WorkspaceOperations` compare the proposed reservation with pending, active and recovered claims in both directions. An install must conflict with an existing sibling run or setup, and vice versa. Preserve existing overlap protections and readable recovery records. Keep unrelated checkouts usable for checkout-scoped installs. Use the same registry for any approved broader scope.
- [x] Generate one standard `install` operation per manager. Remove the `locked` input, `npm ci`, forced frozen/unfrozen flags, lockfile selection and fallback logic. Preserve the verified execution environment, project `.npmrc` restriction and proven startup safeguards. Use the same literal invocation for disclosure and dispatch.
- [x] Replace the member and lockfile inventory in dependency review with the exact command, tool identities, working folder, reservation and safety-relevant inputs. Keep single-use approval, revalidation after preparation and the final directory identity check. Disclose possible lockfile changes, shared effects, script privileges and cancellation limits. A normal manager-written lockfile is not an invalidation.
- [x] Remove the YAML reader, workspace glob matcher, member walk, lockfile stamps and special handling for an expected new lockfile. Keep the checks needed for unsafe overrides, changed targets and executable replacement. Keep finite execution, output, cancellation, history and recovery. If scope cannot be established, show the reason on **Install**, not as a global project failure.

**Step 5 results:** Review now shows the registered folder, exact command and tools, and the reservation. Workspace installs reserve all projects through cleanup and recovery; ordinary installs leave other checkouts usable. The app no longer interprets membership or chooses a lockfile policy. Install still screens possible configuration roots for unsafe paths, project `.npmrc` and startup overrides. The pnpm check is deliberately conservative: it can refuse escaped YAML or a reserved setting name even when it isn't an active override.

**Verification:** Tested scopes in both directions, aliases, worktrees, recovery, stale approval, changed configuration, ordinary lockfile writes and no retry after failure. Using the production command builder and execution environment in a disposable workspace with recursive patterns, exclusions and pnpm build settings, ran Node 24.21.0 with bundled npm 11.19.0 and pnpm 11.1.0, 11.29.1, 12.4.0, 12.6.0 and 12.29.0. All 18 installs used the same registered nested folder and per-manager arguments with absent, current and stale locks. The managers created and updated root lockfiles. A separate temporary test ran the real review, preparation and dispatch path with npm 11.19.0, pnpm 11.29.1 and pnpm 12.29.0, confirming all nine outcomes and the selected tools in lifecycle hooks. The repository suite passed 249 tests in 25 suites. This is not a substitute for step 6.

## 6. Remove obsolete behavior and verify the release

- [x] Review remaining uses of `requirements`, `compatible`, `workspace`, `frozen` and `lockfile` in product code, tests and UI copy. Remove dead paths and tests that enforce the old policy. Keep protections for untrusted inputs, unavailable tools, stale approvals, settings and process ownership. Update `README.md` with the new choices, the meaning of Ready and a clear warning that installs can update lockfiles.
- [x] Run focused suites with each change. Before rollout run the full `dev-manager` test scheme and Debug and Release builds using isolated derived data. Record any intermittent failures separately; a passing retry isn't an explanation.
**Automated results:** 47 focused tests passed across the project workflow, dependency install and guided run suites. All 249 tests in 25 suites passed on the full run. Debug and Release builds succeeded with isolated derived data. The earlier intermittent integrity test failure did not recur on this run; its cause remains unresolved.

**Private mise follow-up:** A temporary store with the real pinned executable and a legacy commit marker from a different device number reopened without a download. After damaging that copy, explicitly repairing from a local copy of the pinned release passed verification and the real version probe. No VM or production store was used.

The first full run failed the immediate post-repair recheck. A separate stress test reproduced false lock contention during unrelated child launches (522 of 16,000 checks before explicit unlock, zero afterward). This may also explain the older intermittent recheck failure, but its original error was not captured. After the fix, all 255 tests in 25 suites passed.

**Workspace install follow-up:** Allow blank `.npmrc` files and leave `devEngines` enforcement to npm. All 260 tests passed, including checks that changes to reviewed configuration prevent dispatch. In a disposable `apps/web` workspace with a blank root `.npmrc`, Node 26.15.0 and npm 11.21.3 produced the expected results in six real installs through review and dispatch. Matching, warning, ignored and member-only policies succeeded with the selected tools in the install hook. Root mismatches with `error` or `download` returned npm’s `EBADDEVENGINES` without a retry, lockfile or hook execution.

### Manual Release acceptance — pending

The project owner will perform these checks in a VM. They are separate from the automated test scheme and builds.

- [ ] Walk all [eight acceptance scenarios](spec.md#acceptance-before-rollout) in the normal Release app on a supported Mac. Use real private tools, a fresh profile and copies of older settings. Compare displayed selections with child paths and versions, approved commands with actual working directories, and checkout changes before and after each operation. Include offline relaunch, cancellation, Quit and restart recovery.
- [ ] Record results by scenario, including manager versions and any intentionally blocked cases. Keep personal paths, credentials and raw project output out of committed evidence. Don't mark a case passed based only on a mocked launch or a successful build.

| Release evidence                                       | Spec scenarios |
| ------------------------------------------------------ | -------------- |
| Saved overrides, setup consent and older registrations | 1, 2, 8        |
| Actual tool identity and stale-operation handling      | 3, 7           |
| Monorepos, standard installs and uncertain boundaries  | 4, 5, 6        |

**Stop rollout** if a tool can silently switch or download on Start, a reviewed operation can run against a changed target, an install can bypass the disclosed reservation or a required safety check, or saving one project removes another registration or changes its saved choices. Fix the affected path or keep it unavailable. Never recover by weakening verification, overwriting settings or discarding an unresolved ownership record.
