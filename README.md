# Dev Manager

Dev Manager is a native SwiftUI macOS app for running local web projects without leaving one workspace. Add a supported Node project folder, choose a declared package script, and use Start/Stop to manage the process and its children. Live output is bounded for a useful log view. When a server starts, Dev Manager discovers its actual localhost URL and can open it in the browser.

The settings gear exposes the project folder, its script and versions, and entry removal (removal does not delete anything from disk). Normal Quit stops managed processes with best-effort cleanup and attempts recovery on the next launch. Closing the window is not the same as quitting: processes remain running. Only one app instance should be used at a time.

## Requirements

- macOS 15 or later
- Apple Silicon and a logged-in administrator for optional machine-changing setup
- A readable `package.json` with a usable script and npm or pnpm support
- Project dependencies installed separately from tool setup

Open **Setup** to check Apple developer tools, Homebrew, and the optional GitHub CLI. Setup can hand off Command Line Tools to Apple’s graphical installer and Homebrew.pkg to macOS Installer; Dev Manager does not collect passwords. Check installation again after completing or cancelling either installer. GitHub CLI can be reused or explicitly installed through Homebrew; signing in is separate.

Under **Project tools**, **Install** downloads only the pinned mise binary and verifies it for use in the app’s private store. This action does not require Apple developer tools or Homebrew. **Ready** means private mise is verified, not that Node, package managers, or project dependencies are installed. Setup does not read or edit shell profiles or migrate existing tools or projects.

**Add & Set Up** reads repository metadata, suggests a declared script and compatible Node and npm or pnpm versions, then saves the project and checks requirements. A compatible project can be added even when its tools are missing. Before installing missing tools through private mise, Dev Manager shows the exact versions and asks for separate approval. When project tools are verified, **Install dependencies** reviews the exact command, versions, working folder, and possible shared workspace changes. Approve that review only if you trust the project and its dependency scripts. Cancelling does not undo changes already made.

Adding a project, setting up tools, and starting a project never install dependencies automatically. Start does not require a prior install through Dev Manager, and a successful install does not mean dependencies are still current. Conflicting work in the same workspace is blocked while an install owns it.

There is no arbitrary command editor or shell fallback. Previously saved projects with a declared script keep their selection, subject to the current project requirements. If a project says **Needs re-adding**, remove the saved entry and add its folder again if supported. Removing an entry does not change the repository, dependencies, or installed tools.

Dev Manager is not a full interactive PTY terminal.

GitHub CLI is optional. When available, browser-based sign-in can be started from the provisioning UI for GitHub.com or an Enterprise host; login requires canonical stable CLI 2.x version 2.81 or newer, the required login flags, and verified post-login status. There is no arbitrary upper minor-version limit; unrecognized output fails closed, and future versions are not blanket-verified. Discovery prefers a version eligible for authentication and retains an older working installation for diagnostics if necessary. Refresh rediscovers `gh`. Each authentication status check reads the current `gh --version` and runs one JSON status command: plain `--json hosts` on stable 2.81–2.102, with `--no-refresh` on stable 2.103+ within major version 2. The CLI may store credentials in plaintext. The user reports successful GitHub.com and Enterprise login happy paths; this is not full acceptance. Cancellation, expiry, privacy, and local regression manual cases are not all confirmed; see the [verification status](plans/_completed/github-cli/plan.md#current-status).

## Build from source

1. Open `dev-manager.xcodeproj` in Xcode. The project was created with Xcode 27.2, so use a current Xcode.
2. Select the `dev-manager` app scheme and run or build the app. The app target and scheme are both `dev-manager`; the product is **Dev Manager**.

The deployment target is macOS 15.0; numeric Version and Build are configured in the app target’s General settings.

## Distribution

1. In the app target’s **General** settings, set numeric **Version** and **Build** values (for example, `0.1.0` and `1`). Keep the minimum macOS version at 15 and confirm the **AppIcon** asset is selected. Do not put an alpha suffix in Apple’s numeric version; use it only in the ZIP filename.
2. In **Signing & Capabilities**, choose the paid Apple Developer Program team and a valid **Developer ID Application** certificate with its matching private key available. Keep **Hardened Runtime** on and **App Sandbox** off.
3. Edit the app scheme and set **Archive** to **Release**. Choose **Product > Archive**. In Organizer, choose **Distribute App**, then **Direct Distribution** (or **Custom Developer ID** if that is the available UI). Select the paid team and **Developer ID Application** signing—not Development or App Store—then sign, notarize, wait for acceptance, and export the notarized app.
4. Quit Xcode’s running copy normally before opening the exported app from Finder. Do a quick Finder check of Start, log output, Open, Stop, and Quit; this is not a full test suite.
5. In Finder, compress the exported `Dev Manager.app` and rename the ZIP, for example, `DevManager-0.1.0-alpha.1.zip`. Share the ZIP, not the `.xcarchive` or a Debug build; keep the archive for debugging. For the next alpha, increment the numeric Build value and the filename.

Do not commit private keys, `.p12` files, credentials, or build artifacts.

## Known limitations

- The initial baseline covers Vite, Next, and Astro HTTP projects, including delayed startup wrappers; multi-site projects, silent-server fallback, and HTTPS verification remain deferred.

- Existing project settings are read without rewriting them. Explicit saves write schema 3, which older builds reject without replacing the file.

Plan evidence records are local-only and ignored; historical evidence links in archived plans are not available in a fresh clone. Never commit evidence, authentication transcripts, device codes, tokens, or private authentication JSON.
