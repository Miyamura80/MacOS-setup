# usagebar

A native macOS 14+ menu bar app. Each provider shows the weekly and five-hour limits reported by your current subscription. If only one window is available, the menu bar and panel show just that bar.

| Provider | Weekly | 5 hours |
| --- | --- | --- |
| Codex | Mint | Green |
| Claude | Orange | Blue |
| Gemini · Antigravity | Purple | Pink |

The menu bar stacks Codex first, then Claude, then Gemini. Each pair shows weekly usage above five-hour usage. The menu bar and popover share locally bundled icons from [Eito’s gallery](https://eito.me/icons/).

Bars show **percent used**, not remaining. Click them for percentages, reset times, refresh, account usage pages, and Launch at Login. When reset data is available, each meter shows a countdown and the reset date/time in your local time zone. Hover over that line for the full reset timestamp and last-check details. There is no Dock icon. Hover over the menu bar bars for a labeled summary. Unknown readings use a dash; stale readings turn gray and are labeled in the popover.

The usage-history graph plots up to six meters on a shared time axis and 0–100% scale, with **24h**, **7d**, and **30d** controls. Select a time to inspect each provider’s nearest recorded check, including the plan when known. A dash in the legend means that check has no reading for that window.

### Subscription changes

UsageBar uses the percentages each provider reports. A change in recognized plan or available windows starts a new line for that provider, marked with a diamond. Each earlier reading retains its original percentage. Normal quota resets and overnight gaps stay connected. Only successful checks are recorded, with one reading per meter per five-minute interval for each segment. Older history has no plan labels, and UsageBar cannot reconstruct readings from before a meter was tracked.

Codex supplies its plan with the limits. Claude can also supply a tier through the Claude Code login. Manual refresh rereads that login without requesting Keychain access. Antigravity may omit the plan name entirely. If you change plans and the provider reports the same windows without a distinct tier, choose **Options → Mark Plan Change** and select the provider. This requests a refresh and starts a new line on its next successful check.

Up to 30 days of percentages, check timestamps, reset times, recognized plan labels, and quota change times are saved locally in `~/Library/Application Support/UsageBar/usage-history.json`, with user-only file permissions. Credentials are never included. Reconnecting Claude and updating the app preserve all recorded history. Ordinary saves merge existing readings rather than deleting absent ones. Before replacing the file, the app keeps a daily snapshot in `~/Library/Application Support/UsageBar/usage-history-backups/`, retaining seven daily backups. Use **Options → Clear Usage History** to explicitly remove readings and backups; this action asks for confirmation. If you intentionally switch to another provider account, clear history manually if you want separate graphs.

## Build and run

Requires Apple's Command Line Tools (Swift 6+), with no third-party package dependencies.

```sh
cd usagebar
./scripts/build.sh
ditto dist/UsageBar.app /Applications/UsageBar.app
open /Applications/UsageBar.app
```

To keep the app, copy `dist/UsageBar.app` to `/Applications` or `~/Applications` before enabling **Launch at Login** in its options menu. The build is locally ad-hoc signed; set `CODE_SIGN_IDENTITY` when building if you have a signing identity. Claude credential reads use the stable Apple-signed `/usr/bin/security` tool rather than registering the changing UsageBar build in Claude’s Keychain ACL. The app is not notarized for distribution.

When using Hidden Bar on macOS 27, run the installed copy from a stable Applications location. A development copy can be classified as visible by Hidden Bar but still disappear when its visibility rule is applied if macOS has not registered the menu bar item's application identity correctly. Installing and relaunching the app corrected this in local testing. Expand Hidden Bar and place UsageBar to the right of its arrow to keep it visible.

The sign-in code field supports standard macOS editing shortcuts: **⌘V**, **⌘C**, **⌘X**, **⌘A**, **⌘Z**, and **⇧⌘Z**. These use AppKit’s normal Edit menu and responder chain.

## Accounts

Click **Sign in…** beside Claude to open its authorization link in your normal browser. UsageBar removes explicit `reauth` and `from=logout` parameters from the launch URL; Claude may still redirect you to a fresh sign-in. If Claude displays an authorization code, paste it into UsageBar and click **Finish sign-in**. Usage refreshes automatically on completion. Claude Code must be installed: it runs in the background and owns OAuth and credential storage. **Cancel sign-in** stops the pending flow. Browser cookies are not copied.

- **Codex:** install Codex CLI and sign in with `codex login` using ChatGPT. UsageBar calls the [documented app-server account interface](https://learn.chatgpt.com/docs/app-server) over local stdio, using the CLI's existing sign-in and refresh handling. It finds the CLI in Homebrew, `~/.local/bin`, the standard Codex app bundle, or inherited `PATH`. It identifies the 10,080-minute weekly window and the 300-minute session window by duration in the `codex` bucket, in either order. API-key billing does not provide subscription quota bars.
- **Gemini · Antigravity:** install the Antigravity CLI and run `agy login` in Terminal. Check that `agy usage --json` works with your account. UsageBar finds `agy` in `~/.local/bin`, Homebrew, or the inherited `PATH`. It uses the CLI’s existing sign-in, converts the `gemini-weekly` and `gemini-5h` remaining fractions to percent used, and shows each reported reset time. Antigravity’s separate third-party quota is excluded. Missing limits are omitted from the live bars.
- **Claude:** sign in to the default Claude Code profile with `/login`. UsageBar reads Claude Code’s selected Keychain service, including its SHA-256 profile suffix when a configuration directory is explicitly selected. It also recognizes the explicitly selected default profile created by earlier UsageBar builds. Credential reads use the same Apple-signed `/usr/bin/security` reader trusted by Claude Code, with exact service/account arguments and private pipes. Routine checks do not launch the reader when the login Keychain is locked; only an explicit access action may attempt to unlock it. Reads have bounded output and timeouts, and helper output is never logged. Routine checks reuse approved access tokens in memory until expiry. Manual refresh, sign-in changes and rejected tokens clear the cache. Refresh tokens are never cached. Only the explicit Keychain access action or completed sign-in can request permission. If access needs approval, click **Allow Keychain Access…** in the Claude section. If that item does not exist, it checks the Claude Code `.credentials.json` file. It calls Anthropic's subscription usage endpoint at `https://api.anthropic.com/api/oauth/usage`. This endpoint is not a documented public API and can change. The integration prefers unscoped `weekly_all` and `session` entries in the response’s `limits` array, with `seven_day` and `five_hour` as fallbacks when a matching entry is absent. The `is_active` flag does not determine whether a window’s usage is displayed. Requests bypass caches, and positive usage below 1% is displayed as `<1%`. Provider headings show when their readings were updated. Missing windows are omitted from the live bars. API-key billing is not supported. `CLAUDE_CONFIG_DIR` selects only that profile’s Keychain service and credentials file; it never falls back to another profile’s account. `CLAUDE_SECURESTORAGE_CONFIG_DIR` is respected when present. Sign-in preserves an unset default profile instead of introducing a profile-specific Keychain service.

Checks run independently for each provider at launch, after wake, every five minutes, and on manual refresh. A blocked Claude sign-in cannot prevent Codex refreshes. Claude HTTP 429 responses trigger at least a 15-minute cooldown, including for manual refresh. Failed checks retain previous values in memory and mark them stale; stale values are not replaced by zero. Values also become stale when their reset time passes or their last check is over ten minutes old.

UsageBar never prints credentials or independently writes Claude tokens. Renewal secrets are passed only to the local Claude CLI through its environment, not command arguments, files, or logs. When a saved Claude access token expires, UsageBar asks the unmodified Claude CLI to renew it in the background and then rereads the updated credential once. The CLI owns refresh-token rotation and credential writes; UsageBar does not implement its own OAuth refresh exchange. If renewal is unavailable or fails, the Claude action changes to **Reconnect…**. Codex keeps updating independently, and old Claude readings remain visibly stale rather than being recorded as zero. No browser cookies are read. Requests go directly to Anthropic; HTTP redirects are refused. There is no app telemetry. Usage history stays on this Mac.

## Development

```sh
./scripts/verify.sh  # Full credential-free CI suite, release build, and relocated bundle/render checks
# Or only the regression tests:
./scripts/test.sh
# Live integration check: only plan labels, percentages and actionable errors are printed.
# Uses the stable system credential reader; skips a locked Keychain.
swift run UsageBar --check
# Exercise the same refresh action as the panel twice, with no permission dialogs.
dist/UsageBar.app/Contents/MacOS/UsageBar --check-refresh
# Visual preview with labeled sample data; makes no account requests.
open -n dist/UsageBar.app --args --demo --preview
# Render sample light/dark panels and the tray icon; also checks bundled SVG loading.
dist/UsageBar.app/Contents/MacOS/UsageBar --render-preview .build/previews
```

The Swift package can be opened in Xcode. `scripts/build.sh` produces the background `.app` bundle, including `LSUIElement` and a stable bundle identifier. Launch at Login should be configured from that bundle rather than `swift run`.

`scripts/verify.sh` also runs on macOS CI runners. The 24 regression groups use fake credentials, a mocked HTTP transport, local RPC and Antigravity CLI fixtures, injected provider closures, a fake sign-in executable, temporary history files, mocked renewal processes, native keyboard-event dispatch, and a mocked Keychain reader; they never query your accounts or read Keychain.
