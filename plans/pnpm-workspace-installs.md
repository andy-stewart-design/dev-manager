# pnpm workspace installs

Follow-up from testing `apps/web` in a six-project Turborepo with pnpm 11.25.0. These are two separate issues. Both can occur when installing from a workspace member, even though pnpm operates on the wider workspace.

## 1. pnpm needs confirmation to recreate dependencies

**What happened:** pnpm stopped with `ERR_PNPM_ABORTED_REMOVE_MODULES_DIR_NO_TTY`. It wanted to recreate existing `node_modules` contents, but Dev Manager runs installs without an interactive terminal. A previous install using a different pnpm store or layout could explain this. We didn’t confirm the exact trigger.

**Proposed fix:** Detect this specific error and offer **Cancel** or **Recreate & Install**. Explain that pnpm may replace dependencies in multiple workspace projects, not just the selected app. Recheck the workspace and show the updated command for approval. Only for that retry, append `--config.confirm-modules-purge=false` to the original install command. Don’t set `CI=true`, change persistent settings, or delete the lockfile.

**Verify:** Cancel leaves existing dependencies alone. Approval permits one retry. Unrelated failures never trigger this prompt.

## 2. A successful install is labeled “Last install failed”

**What happened:** After removing `node_modules` and the lockfile, pnpm finished successfully but added `@babel/helpers@7.29.20` to `minimumReleaseAgeExclude` in `pnpm-workspace.yaml`. Dev Manager compares the entire workspace file before and after installation. That edit was enough to invalidate the review and mark the install as failed. Regenerating the lockfile alone would not trigger this warning.

**Proposed fix:** Record the command result separately from the post-install checks. If pnpm succeeds and a known configuration file changes, show **Installed — configuration changed** with the file path and a prompt to review the change. Keep the automatic project recheck. Don’t silently accept changes to the workspace scope or tool executables, or treat an incomplete check as a verified install.

**Verify:** An ordinary install or lockfile-only update shows success. A workspace YAML edit shows a warning that persists in install history. A nonzero exit still shows failure. Changes to workspace scope or tools still require a fresh review.
