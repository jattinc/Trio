# Daily build trigger for dev-Indy (fork only)

GitHub keeps disabling build workflows in forks that have a `schedule:` trigger, so
`4. Build Trio` has none. A daily iPhone Shortcut starts it instead, with `run_type: weekly`:
the run syncs upstream and builds only if there are new commits, the branch head has not been
built yet (tag `last-build-dev-Indy`), or it is the 2nd Sunday of the month. Otherwise it
cancels itself (grey). A run started by hand from the Actions tab defaults to `manual` and
always builds.

## Token

github.com → Settings → Developer settings → Personal access tokens → Fine-grained tokens →
Generate new token:

- Repository access: Only select repositories → `jattinc/Trio`
- Permissions → Repository permissions → Actions: **Read and write**
- Set an expiry and put a reminder in your calendar to renew it.

This is separate from the `GH_PAT` secret; don't reuse that one.

## Shortcut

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
