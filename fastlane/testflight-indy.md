# Daily build trigger for dev-Indy (fork only)

GitHub keeps disabling build workflows in forks that have a `schedule:` trigger, so
`4. Build Trio` has none. The app starts it instead: Trio wakes for every CGM reading, and once a
day inside a chosen window (default 1–5 pm) it runs Trio's own dev version check
(`AppVersionChecker`, cached 24 h):

- upstream dev is newer than the installed build → workflow_dispatch with `run_type: weekly`
  (sync upstream, then build because there are new commits or the head is unbuilt);
- otherwise, the TestFlight build expires within 14 days → `run_type: manual` (always builds);
- otherwise nothing is sent, and the status shows "up to date".

A run started by hand from the Actions tab defaults to `manual` and always builds. The workflow's
own "2nd Sunday" monthly build only applies to weekly runs, so the expiry check replaces it.

Code: `Trio/Sources/Services/IndyBuildTrigger/IndyBuildTrigger.swift`, started from
`IndyOverrideAutomation.start`, with one line in `SettingsRootView` for its settings screen.
A failed try (version check or request) is retried after 15, then 30, then 60 minutes. If the
fourth try fails too, it stops until the next day and shows one notification with the reason.

## Setup in the app

1. Create the token (below).
2. Trio → Settings → dev-Indy → Daily Build Trigger: paste the token, Save Token, turn on
   Trigger Daily Build, pick the window.
3. Tap Check for Updates Now. The status should say GitHub accepted the request, and the Actions
   tab should show a run (grey if there was nothing new).

## Token

github.com → Settings → Developer settings → Personal access tokens → Fine-grained tokens →
Generate new token:

- Repository access: Only select repositories → `jattinc/Trio`
- Permissions → Repository permissions → Actions: **Read and write**
- Set an expiry and put a reminder in your calendar to renew it.

This is separate from the `GH_PAT` secret; don't reuse that one. It is stored in the iPhone's
Keychain and only sent to api.github.com.

## Fallback: iPhone Shortcut

If the in-app trigger is off, a Shortcut can send the same request.
Shortcuts app → Automation → New Automation → Time of Day, Daily, **Run Immediately**:

1. **Get Contents of URL**
   - URL: `https://api.github.com/repos/jattinc/Trio/actions/workflows/build_trio.yml/dispatches`
   - Method: POST
   - Headers:
     - `Accept`: `application/vnd.github+json`
     - `Authorization`: `Bearer <token>`
     - `X-GitHub-Api-Version`: `2022-11-28`
   - Request Body: JSON
     - `ref` (Text): `dev-Indy`
     - `inputs` (Dictionary): `run_type` (Text): `weekly`
2. **If** Contents of URL **has any value**
   - **Show Notification**: `Trio build trigger failed: ` + Contents of URL

On success GitHub returns nothing, so the notification shows only on errors (expired token,
workflow disabled, typo).

## Time

Pick a time when US runners are free: weekdays 8 pm–4 am US Eastern, or any time at the
weekend. 1:00 pm AEDT is 02:00 UTC (9 pm Eastern); under AEST it is 03:00 UTC.
Dispatched runs start within seconds, unlike GitHub's schedules, which ran hours late.
