# Project tool selection

**Product specification · Target behavior, not a report of current behavior**

Dev Manager helps you choose a Node version and package manager, makes those tools available, and runs your project with them. **The repository suggests. You choose. Dev Manager uses what you chose.**

This replaces the project selection, saved settings, readiness, workspace and dependency-install rules in [Mise and Guided Project Setup](../mise-project-setup/spec.md). The earlier plan and evidence describe the previous design. Private mise provisioning, isolation, process supervision and recovery remain in force.

## What this should feel like

You add `shop/apps/web`. The repository suggests Node 22 and pnpm. You want to try Node 24. You choose it, keep pnpm, and select `dev`. Dev Manager shows the exact tools it needs and asks before installing anything.

The project now says **Ready**. You can start it without installing dependencies through Dev Manager. If the project rejects Node 24, you see its actual error in Output. You can switch back in Settings. Dev Manager never edits `package.json`, silently downgrades Node, or tries another manager to make the error go away.

Tomorrow you switch branches. The new branch suggests Node 26. **Your selection is still Node 24.** If the `dev` script has disappeared, choose a different script. That's a missing instruction, not a version incompatibility.

## Who decides what

| Decision                                                                                                | Owner                                       |
| ------------------------------------------------------------------------------------------------------- | ------------------------------------------- |
| Which declared script, Node version and package manager to use                                          | The user, with suggestions from Dev Manager |
| Which official releases exist, how supported selectors resolve, how tools are installed                 | App-private mise                            |
| Whether the selected tools are present and actually used                                                | Dev Manager                                 |
| Whether those tools are compatible with this project                                                    | The project and its tooling                 |
| Workspace membership, dependency resolution, lockfile changes and build policy                          | npm or pnpm                                 |
| What was approved, where commands start, which app operations may overlap, and when cleanup is complete | Dev Manager                                 |

**If the question is “will this project work?”, let the tooling answer. If it is “will Dev Manager do what it showed the user?”, the app must check.**

This retires the app's semver range evaluator, workspace YAML reader, glob matcher and workspace member inventory. Don't replace them with other parsers to reach the same compatibility verdict.

## 1. Add a project

Choose a folder containing a readable, valid `package.json` and at least one usable declared script. Git is optional. The selected folder is the working directory for both Start and Install, even inside a monorepo. Never silently substitute a parent folder.

Add and Settings use the same controls. For example:

```text
Folder            ~/Development/shop/apps/web
Primary script    dev                           ▾
Node version      24.10.0                       ▾
Package manager   pnpm                          ▾
pnpm version      Custom version                ▾
Custom pnpm version                       11.5.0
```

- Prefer `dev`; if there is just one usable script, select it. Otherwise ask. Never invent a command or offer a free-form shell editor.
- Always allow a supported choice to be changed, even when the repository specifies an exact version or only one version is installed. Include installed versions, a way to choose another official release, and **Bundled with Node** for npm.
- Choosing **Custom version** keeps that choice selected and reveals a separate input row directly below the picker. Keep suggestion sources and engine declarations in tooltips rather than extra rows. Explain unresolved conflicts where the user makes the choice.
- Opening the preview reads bounded, declarative data and cached private inventory only. No provider process, network lookup, script, install or repository write. Never evaluate file contents, follow unsafe metadata links or pass arbitrary repository strings to a provider.

### Suggestions, not requirements

Use the selected package first. If it lacks a hint, the enclosing Git root may supply a clearly labelled **repository suggestion**. Do not claim that the package belongs to a workspace. Don't search unrelated ancestors for defaults, enumerate descendants or read other packages to determine membership.

| Evidence                                                          | Suggestion                                                                                        |
| ----------------------------------------------------------------- | ------------------------------------------------------------------------------------------------- |
| `.nvmrc` or `.node-version`                                       | A plain Node version, or a simple selector mise can resolve safely, such as `22`                  |
| `packageManager` with a supported manager and plain exact version | That manager and version, including standalone npm                                                |
| `pnpm-lock.yaml` or `pnpm-workspace.yaml`                         | pnpm; presence is sufficient. Suggest the latest supported stable release if no version is given. |
| `package-lock.json` or `npm-shrinkwrap.json`                      | npm bundled with Node                                                                             |
| `engines`                                                         | Show relevant declarations as written; do not evaluate or filter choices by them                  |
| No useful hint                                                    | Node LTS and bundled npm, visibly labelled as defaults                                            |

Prefer an explicit manager declaration over file markers at the same location. Show contradictory evidence. If there is no clear winner, ask the user to choose the disputed field. Unsupported hints, including Yarn or Bun, are not instructions to use npm. Explain the limitation and allow an explicit npm or pnpm choice. Never offer an unsupported manager, custom backend or repository-supplied download URL.

A malformed optional hint is not a malformed project. A missing or invalid **selected manifest**, no usable script, or an inaccessible folder does prevent registration. Explain which problem occurred.

## 2. Save choices and prepare tools

**Add & Set Up** saves and selects the project before checking its tools. Cancelling setup leaves the registration intact. **Save** in Settings changes the selection for the next operation; it does not start setup, install anything or restart a running project.

Save the script, Node version, manager family and manager version or bundled-npm choice **per registration**, including choices that originally matched exact repository declarations. Two projects can use different manager versions with the same Node installation.

- An exact choice can be saved even when missing locally. A label such as **Latest LTS**, **Node 22** or **Latest supported pnpm** is a pending choice, not an exact version or a permanent update policy.
- Only an explicit version lookup or setup action may query mise for releases. Resolve pending choices through supported provider operations. Show the exact result before committing the choice. Approval of the displayed missing tools can confirm that result in the same step. If lookup fails, keep the choice pending and offer retry or manual selection. Don't guess.
- Reuse verified private installations. If tools are missing, show the exact missing versions and require **Install tools**. If private mise is missing or needs repair, direct the user to Setup. **Install** prepares a missing copy; **Repair** replaces only a safely owned copy that fails verification, and only after verifying its replacement. Neither runs automatically. Approval for mise, project tools and dependencies remains separate.
- Once confirmed, reuse the exact choices until the user changes them. Never float to a newer version on refresh, relaunch or branch change. If a tool disappears, offer to restore that version or change the selection. Never substitute a global tool, a different version or bundled npm for standalone npm.
- Bundled npm is a deliberate choice to use the npm shipped with the selected Node. Show its actual version once verified. Changing Node can change that version; it does not change an explicitly selected standalone npm version.

Every new registration needs a script and both tool choices. An explicit pending request is a choice, not a missing field. Opening a project checks locally without downloading or rewriting settings. Save changes atomically. Removing a registration never removes project files or tools.

### Projects from the old setup

**Recognise old projects, but don't migrate their configuration.** Keep each project's identity and folder so it stays visible in the sidebar. This applies even if the old registration specified an exact script and both tool versions. Show the existing banner with **Remove Project**:

> This project uses the old setup. Remove it and add its folder again to set it up.

Don't check tools, offer Settings, run setup, start scripts or install dependencies for these entries. Saving another project must leave them visible and inactive. Adding the folder again uses the normal Add flow, with fresh suggestions and no selections carried over.

Only recognised older formats get this treatment. If settings are unreadable, malformed or from an unknown version, leave the file untouched and explain the problem.

## 3. Ready and Start

**Ready means the selected tools have been verified for use by Dev Manager.** It does not mean the project supports them, dependencies are installed, or the script will succeed. Keep tool status, script availability, last dependency-install result and current run status distinct.

Start and Install use the same verified selection shown in the UI. Neither action runs suggestion logic to choose tools again. Check the actual Node and manager entry points and effective versions in the private store. Use the same pair for nested commands such as `npm run build` or `pnpm run serve`, while keeping ordinary project binaries available. No shell-profile fallback, automatic runtime downloads or silent package-manager switching. If a tool version cannot be invoked with these controls, explain that **Dev Manager cannot run it**, not that the project is incompatible.

**Start** runs only the selected declared script from the registered folder. It does not resolve new versions, install dependencies, require an install history or retry on failure. Preserve live output, site discovery, Stop and owned process cleanup. Show the package manager's error when it refuses to run. A script can itself download or change files; managed execution is not a sandbox.

### What invalidates an operation?

| Change                                                                                              | Behavior                                                                                    |
| --------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------- |
| A version hint, engine range or preferred manager changes                                           | Keep the user's selection. Update the suggestion on inspection. No compatibility gate.      |
| A different release becomes available                                                               | Nothing changes for a saved project.                                                        |
| The selected script is removed or becomes unusable                                                  | Disable Start and explain how to choose another. Do not select a replacement automatically. |
| The target, saved selection, selected script body or verified executable changes during preparation | Do not launch the changed operation. Refresh and require a fresh action.                    |
| The reviewed install command, tools, folder or possible shared scope changes before dispatch        | Discard approval and show a fresh review.                                                   |
| Settings or files change during a live run                                                          | Do not restart it. Recheck before the next action.                                          |

Recheck after waiting and immediately before launch. Compare the facts relevant to that action, not every piece of suggestion metadata. An old completion must not mark a new selection Ready. No continuous file watching or atomic snapshot of external changes is promised.

## 4. Install dependencies

**Install dependencies** is a separate, explicit action. Use the selected pair and the registered folder, just as for Start.

| Selected manager | Operation, with or without a lockfile |
| ---------------- | ------------------------------------- |
| npm              | `npm install`                         |
| pnpm             | `pnpm install`                        |

Do not choose `npm ci`, force frozen or unfrozen mode, infer the applicable lockfile, or retry with a different policy. Let the manager apply its normal defaults and project configuration. Keep only the invocation controls needed to honor the selected tools and approved operation. Disclose any additional arguments in the command details.

Before approval show the project, command, possible lockfile changes and script permissions. Always show any app-wide pause. Keep exact tool versions, working folder, reservation, full command, shared dependency changes and cancellation limits available under **Details**. For example:

> **Install dependencies for web?**
>
> `pnpm install` may update lockfiles and run scripts with your permissions.

Stream output in the existing project output pane. Keep cancellation, a finite timeout, noninteractive input and confirmed cleanup. Report the actual outcome. An expected lockfile creation or update is not a stale approval or a failed install. Success means the command completed successfully, not that dependencies will remain current.

### Reserve a repository, don't interpret a workspace

Keep the registered working folder separate from the physical reservation. Do not parse `packages`, match globs, walk workspace members or decide which packages the manager will update. A reservation limits **other Dev Manager operations**, not where the manager or scripts can write.

- For an ordinary install, reserve the enclosing physical Git checkout, including worktrees. Without Git, reserve the selected folder only after ruling out an enclosing workspace. Resolve aliases without changing the working folder. Other checkouts stay usable.
- When the selected manager may use a workspace within that boundary (npm `workspaces` or a pnpm workspace file), **reserve all projects in Dev Manager**. Even ordinary globs can reach another checkout through a sibling symlink. Explain the app-wide pause before approval. Do not infer that a package is excluded or that a workspace file contains only build settings.
- An install cannot begin while a conflicting run, setup or install is pending, active or held for recovery. The reverse also applies. For an exclusive install this covers every project until cleanup is confirmed. Opening or declining a review takes no reservation.
- A manager may discover a parent workspace above the proposed boundary, even across a nested `.git`. Block Install for such a parent, known unsafe redirects, unresolved aliases or safeguards that cannot be enforced. Explain why on Install; don't block Add or an otherwise safe Start. Exclusivity is not a way to bypass a safety check.
- Ordinary manager settings and build policy belong to the manager. For example, let npm enforce `devEngines` and report warnings or failures in Output. Recheck the reviewed policy before launch without evaluating it or forcing a retry. Keep user and global configuration private. Allow empty or ASCII whitespace-only project `.npmrc` files for Install. Recheck them before dispatch and block nonblank files. Never expose registry credentials.

## 5. Guarantees that remain unchanged

- Use the pinned, verified app-private mise installation and official tool sources. Verify installed mise by its checksum, ownership and permissions, not by a device number or file ID recorded on a previous boot. Use the setup transaction only to recover unfinished staging and probe work. Unsafe paths and uncertain cleanup block replacement. Keep provider operations out of repository and user mise configuration. No shell-profile changes, global installs or changes to Terminal defaults.
- Keep one shared private tool store. Serialize mutations, make waiting work cancellable and never replace tools in use. An interrupted operation requires reinspection, not an automatic retry.
- Keep workspace ownership through cleanup, including cancellation and Quit. Recover using verified process identity or a verified boot change for an unresolved reservation. Never signal by PID alone. Don't claim rollback or control over deliberately detached processes.
- Support Node projects with npm or pnpm and one primary declared script. No arbitrary command editor, interactive terminal, workspace browser, automatic upgrades or dependency freshness checks.

## Acceptance before rollout

These are manual checks for the project owner to run in a VM using the Release app. They are not part of the automated test suite.

1. **Override a declaration.** On a project specifying Node 22, `engines.node: "<23"` and pnpm, choose Node 24 and npm. Save, relaunch and switch branches. The choices persist. A manager refusal is visible in Output; Dev Manager neither substitutes tools nor edits declarations.
2. **Start from an empty store.** Preview a project offline, save it, cancel setup, then resume. See exact versions before installation. Approving tools does not install dependencies. Start on a fresh checkout never initiates an install.
3. **Exercise real tools.** Run two projects on the same Node with different pnpm versions, relaunch offline and run the first again. Verify actual versions in nested scripts and install hooks. Repeat with bundled and standalone npm. Remove a selected version and confirm no fallback or download on Start.
4. **Use a real monorepo.** Include exclusions, recursive globs and ordinary pnpm build settings. Add a nested package without interpreting those patterns. Verify the actual working folder, app-wide disclosure, conflicts in both directions and alias handling. Repeat with no workspace declaration: sibling packages must still conflict, but an unrelated checkout stays usable.
5. **Let the manager own lockfiles.** Install with npm and pnpm, with absent, present and out-of-date lockfiles. Compare review to execution. Show ordinary lockfile changes as normal outcomes and report failures without retrying.
6. **Exercise uncertain boundaries.** Cover a standalone non-Git folder, a nested checkout, an enclosing workspace outside the checkout and configuration that redirects installation. Verify ordinary folder ownership, exclusive workspace ownership through recovery, and actionable Install-only refusals for enclosing workspaces and unsafe redirects. This is a release condition, not permission to assume Git confines the manager.
7. **Change inputs and interrupt work.** Change a suggestion alone, then separately replace the target, change the selected script or switch tools during preparation. Only material changes stop the operation. Cancel and quit during installs; confirm conflict protection, recovery and no false success.
8. **Remove and re-add an old project.** Open a mix of old registrations, including one with exact versions. Confirm the banner appears without rewriting settings or checking tools. Save a new project and relaunch: old entries remain inactive. Remove one, verify its files and tools are untouched, then add its folder again and choose different tools. Confirm those choices survive relaunch. Separately verify that corrupt or unknown settings cannot be overwritten.
