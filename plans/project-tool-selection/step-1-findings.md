# Step 1 — what we can delegate

**Result:** use mise for version lookup and keep the existing exact launch environment. Change how pnpm starts before relying on it. **Do not remove the install safeguards yet.** A checkout is a useful reservation, but it is not the set of directories a manager can update.

Baseline `a0f2f62`, macOS arm64. These are command-level experiments, not Release-app acceptance or a claim that the UI currently allows these inputs.

## 1. Version lookup works in the private context

Downloaded the app-pinned mise 2026.11.10 macOS arm64 release, checked its SHA-256 against the pin, and used a fresh temporary store. Ran `mise --no-config --no-hooks` from the store's context directory with the `ManagedToolchain.privateContext` environment, including private HOME, XDG and mise paths. Set `MISE_OFFLINE=0` for intentional remote lookup and installation only. No project files or user tool installations were used for lookup.

| Arguments after the common flags | Observed result online |
| --- | --- |
| `latest core:node@lts` | `26.15.0` |
| `latest core:node@22` | `22.24.0` |
| `latest core:node@24.21` | `24.21.0` |
| `latest aqua:pnpm/pnpm@12` | `12.29.0` |
| `latest aqua:pnpm/pnpm@11` | `11.29.1` |
| `latest core:node@24.21.0`, `latest aqua:npm/cli@11.18.0`, `latest aqua:pnpm/pnpm@12.6.0` | Exact matches |
| `latest core:node@lts/*`, `latest core:node@99.99.99`, `latest aqua:pnpm/pnpm@99.0.0` | **Exit 0, empty stdout** |

`ls-remote --json` returned version records for all three backends. Before any online lookup, offline `latest` exited 0 with empty stdout and the lists were `[]`. Immediately after online lookup the same offline requests returned cached results. Cached release information is neither proof of installation nor a guarantee of freshness.

**Use in steps 2–3:** construct requests from typed choices. Map the app's LTS option to `core:node@lts`; accept simple numeric Node major or major.minor requests. Use the highest supported pnpm major for the default, not an unconstrained future major. Require one plain stable version matching the requested components. An empty result leaves a pending choice pending; offer retry or exact entry. Don't forward arbitrary aliases. Use exact pins directly for saved selections; don't re-resolve them through `latest`.

## 2. The chosen tools survived conflicts

Installed `core:node@24.21.0`, `aqua:npm/cli@11.18.0`, `aqua:pnpm/pnpm@11.29.1` and `aqua:pnpm/pnpm@12.29.0` with `mise install <pin>` in that store. Located entries offline with `which -t <pin> <command>` (including `npm` under the Node pin). Used the resolved private paths.

Compiled the unchanged `ManagedExecutionEnvironment.swift` in a disposable Swift driver with stand-in data types, passing the private context above. A harness executed the generated probes, scripts and wrappers. For Install it supplied the proposed standard arguments below instead of the current lockfile policy. This deliberately tested the manager **without** the app's repository filters, approval UI or supervisor.

| Selection | Start, after the generated controls | Install arguments |
| --- | --- | --- |
| Bundled npm 11.19.0 or standalone npm 11.18.0 | selected Node + selected npm CLI, `run-script -- dev` | selected Node + selected npm CLI, `install` |
| pnpm 11.29.1 | `run -- dev` | `install --pm-on-fail=ignore --no-runtime --ignore-pnpmfile --config.config-dependencies=false` |
| pnpm 12.29.0 | `run -- dev` | `install --pm-on-fail=ignore --no-runtime --ignore-pnpmfile` |

The test package declared `engines.node: "<23"` and the opposite manager family. A separate pnpm case requested another pnpm version. The `dev` and `postinstall` scripts recorded `process.version`, `process.execPath`, `npm_execpath` and `process.cwd()`, then ran `<manager> run inner` to repeat the check and print `<manager> --version`. The conflict fixture put failing `node` and manager executables in `node_modules/.bin`.

- All four selections reported Node **24.21.0**, the selected manager entry and version, and the selected package folder, including in nested scripts and install hooks. Do not infer actual Node identity from pnpm's user agent: it reported a different internal runtime or `?`.
- npm warned about `engines` during install. A separate `devEngines.runtime` error stopped npm Start with `EBADDEVENGINES`. With `engineStrict: true`, pnpm 11 refused Start and Install; pnpm 12 ran Start and refused Install. Preserve the actual error. No compatibility check or retry is needed.
- A marker in `.pnpmfile.cjs` was not executed in the hook fixtures. This did **not** rule out other startup effects.

### Start can install from cache even when offline

Served a local, data-only package from a loopback registry. Warmed the private cache using an install, then created a separate clean project with `configDependencies` in `pnpm-workspace.yaml`. Checked the filesystem immediately after the version probe and again after `run`. The scripts only recorded identity and invoked a nested script; none invoked Install.

| Existing script controls | After `--version` in the package | After `run` |
| --- | --- | --- |
| pnpm 11.29.1 | Created `pnpm-lock.yaml` and `node_modules/.pnpm-config/dm-local-config` | Files present |
| pnpm 12.29.0 | No such writes | Created both |

No registry request was needed on these warm starts. A cold offline cache instead produced a resolution error. An install-only override did not protect the nested pnpm 11 process launched by `postinstall`.

**Candidate fix for step 4:** probe only in the private context. Apply the control to **both** the direct Start command and the generated nested pnpm wrapper. A top-level-only change still allowed the nested command to install.

- **11:** `--config.config-dependencies=false` prevented both writes and preserved `pnpm -w run root-task`. Blanket `--ignore-workspace` broke that command.
- **12:** the same config override did not prevent writes. `--ignore-workspace` prevented them in both root and member fixtures. The explicit `-w` script still worked in the tested version. This flag changes workspace discovery; don't assume it preserves every workspace script or setting.

Retested the candidate controls with conflicting declarations, local shadows, nested scripts, a workspace and a worktree. The selected paths and versions held. Before enabling them, repeat on the supported version range with real workspace-dependent scripts. If a launch cannot meet the no-install guarantee, stop that launch with a specific reason. Don't disable all pnpm workspaces or claim that offline mode alone is safe.

## 3. A checkout reservation does not bound Install

Ran the standard commands above from `repo/apps/web` unless noted. Each disposable workspace had a root, `apps/web` and a sibling. npm used `workspaces: ["apps/*"]`; pnpm used `apps/**`, an exclusion and an ordinary `allowBuilds` entry. Marker files recorded which packages' `postinstall` scripts actually ran.

| Fixture | Observed effects |
| --- | --- |
| Standalone package, no Git or enclosing workspace | All four wrote the local lockfile. |
| Ordinary checkout, linked Git worktree, or enclosing workspace without Git | All four wrote the workspace root lockfile and ran the root hook. Both pnpm versions also ran the sibling hook. The child script's working folder remained `apps/web`. |
| `git init` inside `apps/web`, still in the parent workspace | **All four** updated the outer lockfile and ran the outer root hook despite the inner `.git`. |
| Root `.npmrc` with `prefix` | npm reported that project config could not change prefix but still completed. Adding `global=true` made the npm workspace install fail. Neither result establishes safe handling of other overrides. Retain the restriction. |
| Workspace includes `../outside` | Both pnpm versions ran the outside package hook from a member install. Bundled npm included it in the root lockfile from a member install and ran its hook when installing from the root. |
| `apps/out` links to an external package matched by the normal glob | Both pnpm versions ran the external hook, without any `..` in the workspace patterns. |
| Root `node_modules` links outside | Both pnpm versions wrote installation metadata in the external directory. |
| pnpm `lockfileDir: ../outside` or absolute equivalent | Both versions wrote the lockfile and modules outside. `modulesDir` and `virtualStoreDir` could also redirect independently. |
| Force `--lockfile-dir=<root>` | Prevented that lockfile redirect, **but** changed a valid `sharedWorkspaceLockfile: false` install from separate package lockfiles to a single root lockfile on both majors. Not a neutral safeguard. |

### Decision needed before step 5

Keep the registered working folder and the physical checkout reservation distinct. Block known unsafe redirects, ambiguous parent workspaces and unresolved aliases. A standalone non-Git case must also rule out an enclosing workspace. Never use an install or a project-context version command to find the boundary.

**The remaining choice is what to promise about other projects.** A bounded check of the selected folder and its ancestors cannot distinguish an ordinary pnpm workspace from the same workspace with a sibling symlink to another checkout. Rejecting the entire category would exclude ordinary monorepos. Forcing manager paths changes normal install behavior. Neither meets the current spec.

My recommendation is to keep the checkout reservation for ordinary installs and **reserve the app exclusively for ambiguous workspace installs**, with that scope shown before approval. This protects other Dev Manager operations without a member inventory. It does not confine writes. It would require an explicit change to the spec's unrelated-project concurrency and disclosure rules. Keep blocking known unsafe overrides; do not use a broader reservation to bypass tool or configuration protections. Until that decision is made, leave the current install path in place.
