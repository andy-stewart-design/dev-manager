# Dev Manager

Dev Manager is a native SwiftUI macOS app for running local web projects without leaving one workspace. Add a Node project folder, install dependencies, and optionally choose a package script to run with Start/Stop. Live output is bounded for a useful log view. When a server starts, Dev Manager discovers its actual localhost URL and can open it in the browser.

The settings gear exposes the project folder, its script and versions, and entry removal (removal does not delete anything from disk). Normal Quit stops managed processes with best-effort cleanup and attempts recovery on the next launch. Closing the window is not the same as quitting: processes remain running. Only one app instance should be used at a time.

## Requirements

- macOS 15 or later
- Apple Silicon and a logged-in administrator for optional machine-changing setup
- A readable `package.json` and npm or pnpm support. Only Start requires a script.

Open **Setup** to check Apple developer tools, Homebrew, and the optional GitHub CLI and GitHub Desktop. Setup can hand off Command Line Tools to Apple’s graphical installer and Homebrew.pkg to macOS Installer; Dev Manager does not collect passwords. Check installation again after completing or cancelling either installer. GitHub CLI can be reused or explicitly installed through Homebrew; signing in is separate.

Setup detects GitHub Desktop even if you installed it outside Homebrew. If it’s missing, choose **Install** next to **GitHub Desktop** and confirm to run `brew install --cask github`. This does not require GitHub CLI or sign you in. Normal Quit waits for an in-progress Homebrew install to finish, even if you’ve closed Setup.

Under **Project tools**, **Install** downloads and verifies the app’s private copy of mise. If that copy fails verification, **Repair** verifies a replacement before swapping it in. Neither action requires Apple developer tools or Homebrew, changes your shell, or installs Node, package managers or project dependencies. **Ready** here means only that private mise is verified.

## Running a project

1. **Add a folder** containing `package.json`. Choose Node and a package manager: npm bundled with Node, a separate npm release, or pnpm. Choose a Start script now or later in **Project Settings**. Repository files suggest choices; you can override them. Dev Manager does not decide which versions are compatible.
2. **Add & Set Up** saves the choices. If you picked a request such as **Latest LTS** or **Node 22**, review the exact versions before confirming. Installing missing tools requires approval. Cancelling the review leaves a pending request for later. Once confirmed, versions stay selected across refreshes, branch changes and relaunches. Change them in **Project Settings**. Saving settings does not install anything.
3. **Ready** on a project means Dev Manager verified the selected tools. It does not mean the project supports them or that dependencies are installed. If the saved script disappears, choose another in **Project Settings** before starting.
4. **Start** runs the selected script from the registered folder. Check **Output** for errors from the package manager or project. Start doesn't require a prior install or run a separate install command. The package manager and scripts can install dependencies automatically, just as they can in a terminal.

Use **Open in GitHub Desktop** in the project toolbar to switch to the nearest Git checkout, even for a project nested in a monorepo. If the repository is new to GitHub Desktop, confirm **Add Repository** there. If the app is missing, the button offers to open Setup. If no enclosing checkout is found, **Initialize & Open** creates a local Git repository in the displayed project folder using Apple Git, then opens it in GitHub Desktop. This requires Xcode or the Command Line Tools. Dev Manager does not stage files, make a commit, or publish anything. If the folder is unavailable or the checkout cannot be inspected, the button is disabled.

If Dev Manager can’t confirm that Git stopped during initialization, it saves a workspace restriction before quitting. Conflicting operations remain blocked until Dev Manager verifies a Mac restart. Check the repository before trying again; restarting doesn’t repair a partial initialization.

### Project environment

**Only use projects you trust.** Start and Install use your home directory, user and project configuration (including `.npmrc`), and exported environment variables, including credentials. To pick up shell settings even when launched from Finder, Dev Manager starts your login shell in interactive mode before each command. If startup fails or takes longer than three seconds, it uses the app's inherited environment. Shell aliases and functions aren't imported.

Dev Manager launches the selected tools directly and puts them first on `PATH`. It prevents pnpm from switching the selected tools. If local binaries would shadow them, a script-shell wrapper restores their priority. Internal provisioning and version checks use a separate, private environment.

## Installing dependencies

**Install dependencies** is a separate approval. Review the command, tools, working folder and reservation. Dev Manager runs `npm install` or `pnpm install` from the registered folder, even in a monorepo. **An install can create or update lockfiles and shared dependencies.** Project and dependency scripts can run with your permissions. Cancelling does not undo changes. A successful install is a record of that run, not a check that dependencies are current.

Dev Manager lets the package manager interpret registry settings, workspace rules, hooks and install paths. An install reserves the enclosing workspace, Git checkout or standalone folder. Unrelated projects can keep running. If the ancestor search hits its limit, the review shows an app-wide reservation instead. These checks prevent detected conflicts in Dev Manager, not writes outside the project.

Use the reply field below **Output** for install prompts. Send a blank reply for Return, or use the arrow, Space and EOF buttons. The field hides your reply, but the program can print it. This supports standard input, not a full terminal emulator. Installs have no fixed time limit; use **Cancel** to stop one. Changes to reviewed settings before launch require a new approval. Changes during a successful install are reported separately, not as a failed install.

## GitHub CLI

GitHub CLI is optional. Setup marks GitHub authentication complete when the CLI verifies a login on any GitHub host. If you use only GitHub Enterprise, you don’t need to sign in to github.com.

When available, browser-based sign-in can be started from the provisioning UI for GitHub.com or an Enterprise host; login requires canonical stable CLI 2.x version 2.81 or newer, the required login flags, and verified post-login status. There is no arbitrary upper minor-version limit; unrecognized output fails closed, and future versions are not blanket-verified. Discovery prefers a version eligible for authentication and retains an older working installation for diagnostics if necessary. Refresh rediscovers `gh`. Each authentication status check reads the current `gh --version` and runs one JSON status command: plain `--json hosts` on stable 2.81–2.102, with `--no-refresh` on stable 2.103+ within major version 2. The CLI may store credentials in plaintext. The user reports successful GitHub.com and Enterprise login happy paths; this is not full acceptance. Cancellation, expiry, privacy, and local regression manual cases are not all confirmed; see the [verification status](plans/_completed/github-cli/plan.md#current-status).

## Build from source

1. Open `dev-manager.xcodeproj` in Xcode. The project was created with Xcode 27.2, so use a current Xcode.
2. Select the `dev-manager` app scheme and run or build the app. The app target and scheme are both `dev-manager`; the product is **Dev Manager**.

The deployment target is macOS 15.0; numeric Version and Build are configured in the app target’s General settings.

### Source layout

The app is one target. Tests in `dev-managerTests/` mirror the feature folders in `dev-manager/`.

- **App** wires up windows and handles launch and quit.
- **Projects** manages registration, project settings, tool selection and dependency installs.
- **Runs** supervises servers, tracks workspace ownership and recovers interrupted runs.
- **Execution** launches processes, handles command input and output, and reads the project shell environment.
- **Toolchains** manages private mise, tool versions and the environment for the selected tools.
- **Provisioning** handles machine setup, installer handoffs and GitHub sign-in.
- **Discovery** finds local sites served by running projects.

## Distribution

1. In the app target’s **General** settings, set numeric **Version** and **Build** values (for example, `0.1.0` and `1`). Keep the minimum macOS version at 15 and confirm the **AppIcon** asset is selected. Do not put an alpha suffix in Apple’s numeric version; use it only in the ZIP filename.
2. In **Signing & Capabilities**, choose the paid Apple Developer Program team and a valid **Developer ID Application** certificate with its matching private key available. Keep **Hardened Runtime** on and **App Sandbox** off.
3. Edit the app scheme and set **Archive** to **Release**. Choose **Product > Archive**. In Organizer, choose **Distribute App**, then **Direct Distribution** (or **Custom Developer ID** if that is the available UI). Select the paid team and **Developer ID Application** signing—not Development or App Store—then sign, notarize, wait for acceptance, and export the notarized app.
4. Quit Xcode’s running copy normally before opening the exported app from Finder. Do a quick Finder check of Start, log output, Open, Stop, and Quit; this is not a full test suite.
5. In Finder, compress the exported `Dev Manager.app` and rename the ZIP, for example, `DevManager-0.1.0-alpha.1.zip`. Share the ZIP, not the `.xcarchive` or a Debug build; keep the archive for debugging. For the next alpha, increment the numeric Build value and the filename.

Do not commit private keys, `.p12` files, credentials, or build artifacts.

## Known limitations

- The initial baseline covers Vite, Next, and Astro HTTP projects, including delayed startup wrappers; multi-site projects, silent-server fallback, and HTTPS verification remain deferred.

- Projects saved with settings schemas 1–3 remain visible but inactive. Use **Remove Project** and add the folder again to choose tools. Removal does not delete project files, dependencies or tools. Opening the app does not rewrite settings. Explicit saves use schema 4, which older builds reject.

Plan evidence records are local-only and ignored; historical evidence links in archived plans are not available in a fresh clone. Never commit evidence, authentication transcripts, device codes, tokens, or private authentication JSON.
