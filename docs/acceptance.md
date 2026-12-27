# Vele Acceptance Harness

Vele uses a side-by-side deployment and gated promotion workflow so new builds are validated before replacing the installed application bundle.

## Workflow

1. **Deploy side-by-side**: `scripts/deploy-next.sh` builds a release bundle with bundle ID `org.vele.app.next` and installs it to `$VELE_NEXT_APP` (default `~/Applications/Vele-next.app`). It never modifies `$VELE_APP` (default `~/Applications/Vele.app`).
2. **Run acceptance**: `scripts/accept.sh` launches `$VELE_NEXT_APP` with `--selftest` and `--snapshot`, inspects AppKit layout conflicts for that PID in the macOS unified log, evaluates all threshold checks, prints each check as `PASS` or `FAIL`, and writes `accept-result.json`.
3. **Gated promote**: `scripts/promote.sh` refuses to run unless `accept-result.json` has `"pass": true` and its `binarySha256` matches the current SHA-256 of `$VELE_NEXT_APP/Contents/MacOS/Vele`. On success, it saves the current `$VELE_APP` as `Vele.prev.app` in the same directory and replaces `$VELE_APP`.

## App CLI Flags

```text
Vele --selftest <out.json> [--snapshot <out.png>] [--selftest-timeout <seconds>]
```

- `--selftest <out.json>`: Launch normally, wait until the home refresh finishes, write JSON v1 to `<out.json>`, and exit `0`. Exits non-zero on timeout or failed home refresh (`1`, still writing the report when refresh failed), when no window is visible on screen (`2`), or when snapshot rendering fails (`3`).
- `--snapshot <out.png>`: Render the key window content view to PNG via `bitmapImageRepForCachingDisplay(in:)` (no Screen Recording permission required).
- `--selftest-timeout <seconds>`: Timeout in seconds (default `40`).

### Side-by-Side Defaults Seeding

Seeding runs at most once per installed side-by-side copy, before `AppState` is initialized in `Sources/Vele/main.swift` (using the Foundation-only rule in `Sources/VeleCore/SideBySideDefaults.swift`):

- On the first launch of a side-by-side copy (such as `org.vele.app.next`), Vele checks `vele.sideBySideSeeded` in the copy's `UserDefaults.standard`. If unset, it copies missing `vele.session` and/or `vele.deviceId` first from `org.vele.app` and then from `org.moonfin.fast` (unless legacy migration is already marked complete). Existing values in the copy are never overwritten.
- Immediately after that first-launch check, Vele sets `vele.sideBySideSeeded = true` in the copy's defaults — even when there was nothing to copy or values were already present.
- On every later launch, the marker prevents seeding from running again, so logging out in the side-by-side copy stays logged out.
- The production app (`org.vele.app`) never runs side-by-side seeding and never copies from itself.

## Selftest JSON Schema (v1)

Selftest output contains only generic operational metrics and never includes server URLs, tokens, user names, device IDs, or media/library titles.

| Field | Type | Description |
| --- | --- | --- |
| `version` | integer | Schema version (`1`). |
| `bundleId` | string | Running bundle identifier (for example `org.vele.app.next`). |
| `pid` | integer | Process ID of the running `Vele` instance. |
| `launchedAtISO` | string | Launch timestamp in UTC ISO-8601 format. |
| `binarySha256` | string | Lowercase hex SHA-256 of the running executable binary. |
| `window.visible` | boolean | A visible, non-miniaturized window has a content view and overlaps at least one display by a positive area. |
| `window.width` | integer | Window width in points (`0` if not visible). |
| `window.height` | integer | Window height in points (`0` if not visible). |
| `timing.firstPaintMs` | integer | Milliseconds from launch to first non-empty home content paint (`-1` if not painted). |
| `timing.refreshMs` | integer | Milliseconds from refresh start to home refresh completion (`-1` if not finished). |
| `timing.endpoints` | array | Latest up to `500` recorded `VeleClient` calls (`request`, `confirmedWrite`, `publicInfo`, `login`) in chronological order as `{ "name", "ms", "status" }`. `name` is a fixed generic category (`public_info`, `login`, `views`, `resume`, `nextup`, `latest`, `items`, `item`, `seasons`, `episodes`, `playback_info`, `playing_start`, `playing_progress`, `playing_stopped`, or `other`), `ms` is elapsed duration in milliseconds, and `status` is the HTTP status code (`2xx` only after the response body is read successfully, with an empty `2xx` body counting as success) or `-1` when no HTTP response arrived, the call was cancelled, a `2xx` body was damaged, or a `login` response lacked required fields. |
| `home.libraries` | integer | Number of libraries returned by the server. |
| `home.refreshFailures` | array | Ordered list of generic failure names from the running home refresh (`views`, `resume`, `nextup`, `latest-N`, or `home` when a home error occurred with no failed call). Empty (`[]`) when home refresh succeeded cleanly; never contains library names, library IDs, addresses, or error text. |
| `home.rows` | array | Generic row summaries `{ "id", "items", "realPosters", "placeholders", "failedImages" }`. `items` is the full row item count; the poster counts cover up to the first 20 items in the row. |
| `images` | object | Cumulative `VeleDiagnostics` image outcome counters `{ "memory", "disk", "network", "failed", "placeholder" }` recorded during the run, including both UI image loads through `ImageCache` and the self-test's own poster check. |

### What Each Number Counts

- **Home refresh failures (`home.refreshFailures`)**: Judged from the final outcome of each home call in `VeleHomeController` for the running refresh rather than by counting `timing.endpoints` records:
  - Names appear in fixed order: `views`, `resume`, `nextup`, and `latest-N`, where `N` is the 0-based position of the library in the current eligible list (`movies` / `tvshows`, deduplicated by ID).
  - Each library is judged by the final result of `latest` after the legacy `/Users/{id}/Items/Latest` fallback has been tried.
  - When `views` succeeds, libraries removed by the fresh list count as neither success nor failure (a cancelled call for a removed library may still appear as `-1` in `timing.endpoints` and is not a failure).
  - When `views` fails, the current eligible list is the cached library list and its libraries are judged the same way.
  - `home` is recorded when the home page ended with a home error and no individual call failed.
- **Row poster check (`home.rows[*]`)**: Row IDs are normalized to generic identifiers (`resume`, `nextup`, `latest-N`, `row-0`..`row-n`), where `latest-N` uses the same 0-based eligible library position `N` as `home.refreshFailures` so one name refers to one library across the whole report. For each row, the self-test samples up to the first 20 items via `VeleImageURLs.cardURL(for:client:)` and loads each URL through `ImageCache.shared.image(for:maxPixel: 360)`:
  - `items`: Total items in the row (before the 20-item sampling cap).
  - `realPosters`: Sampled items whose image loaded successfully.
  - `failedImages`: Sampled items whose URL carries a non-empty, non-blank `tag` query parameter (regardless of item or image type) and failed to return an image.
  - `placeholders`: Sampled items with no URL (`nil`), or whose URL has no non-empty, non-blank `tag` query parameter and returned no image.
- **Image outcome counters (`images.*`)**: The self-test's own poster check uses `ImageCache.shared` and `VeleDiagnostics.shared`, so its loads are included alongside UI image loads (for example, a poster already loaded by the UI and checked again by the self-test adds another `memory` hit). Each finished `ImageCache` call records once, each caller sharing an in-flight load records its own outcome, and cancelled calls record nothing. `ImageCache` and the row poster check use the same `tag` test, and `images.failed` and `images.placeholder` remain two separate counters:
  - `memory`: Finished `ImageCache` calls served from the in-memory cache.
  - `disk`: Finished `ImageCache` calls decoded from the on-disk image cache.
  - `network`: Finished `ImageCache` calls completed via a network fetch (including callers that shared an in-flight load).
  - `failed`: Finished `ImageCache` calls whose address has a non-empty, non-blank `tag` query parameter and failed to fetch or decode an image (including callers that shared a failed load or hit the negative cache; cancelled calls are not counted).
  - `placeholder`: Finished `ImageCache` calls whose address has no non-empty, non-blank `tag` query parameter and returned no image, plus self-test poster check entries that had no image URL (`nil`).

### Example Selftest JSON

```json
{
  "binarySha256": "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
  "bundleId": "org.vele.app.next",
  "home": {
    "libraries": 2,
    "refreshFailures": [],
    "rows": [
      {
        "failedImages": 0,
        "id": "resume",
        "items": 6,
        "placeholders": 0,
        "realPosters": 6
      },
      {
        "failedImages": 0,
        "id": "latest-0",
        "items": 20,
        "placeholders": 0,
        "realPosters": 20
      }
    ]
  },
  "images": {
    "disk": 4,
    "failed": 0,
    "memory": 26,
    "network": 22,
    "placeholder": 0
  },
  "launchedAtISO": "2026-01-01T00:00:00Z",
  "pid": 12345,
  "timing": {
    "endpoints": [
      {
        "ms": 18,
        "name": "views",
        "status": 200
      },
      {
        "ms": 24,
        "name": "resume",
        "status": 200
      }
    ],
    "firstPaintMs": 120,
    "refreshMs": 340
  },
  "version": 1,
  "window": {
    "height": 840,
    "visible": true,
    "width": 1320
  }
}
```

## `accept-result.json` Schema

Written by `scripts/accept.sh` (default `~/Library/Logs/Vele/accept/accept-result.json`):

```json
{
  "binarySha256": "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
  "checks": [
    {
      "detail": "exitCode=0",
      "name": "exit 0",
      "pass": true
    }
  ],
  "pass": true,
  "selftest": "/path/to/selftest.json",
  "snapshot": "/path/to/snapshot.png"
}
```

## Scripts Reference

### `scripts/deploy-next.sh`

Builds and installs `org.vele.app.next` via `scripts/bundle.sh`.

- `VELE_NEXT_APP`: Destination bundle path (default `~/Applications/Vele-next.app`).
- `VELE_APP` sets the production bundle path (default `~/Applications/Vele.app`). Deployment rejects equal or nested bundle paths, including aliases through symlinks or case-insensitive volumes. For missing paths the guard also compares case-folded names.

### `scripts/accept.sh`

Runs `$VELE_NEXT_APP/Contents/MacOS/Vele` with `--selftest` and `--snapshot`, counts AppKit layout conflicts (`subsystem == "com.apple.AppKit"`, `category == "Layout"`, `eventMessage CONTAINS "Unable to simultaneously satisfy constraints"`) for the launched PID via `/usr/bin/log show`, evaluates checks, writes `accept-result.json`, and exits non-zero if any check fails.

- `VELE_NEXT_APP`: Next app bundle path (default `~/Applications/Vele-next.app`).
- `VELE_ACCEPT_DIR`: Directory for acceptance artifacts (default `~/Library/Logs/Vele/accept`).
- `VELE_ACCEPT_RESULT`: Output path for `accept-result.json` (default `$VELE_ACCEPT_DIR/accept-result.json`).
- `VELE_SELFTEST_JSON`: Output path for selftest JSON (default `$VELE_ACCEPT_DIR/selftest.json`).
- `VELE_SNAPSHOT_PNG`: Output path for snapshot PNG (default `$VELE_ACCEPT_DIR/snapshot.png`).

The selftest PID must match the launched process. The SHA-256 recorded at app startup must match the candidate binary both before launch and after exit. A failed log query or malformed log record fails the layout check.

Pass requires a fresh, non-empty, decodable PNG snapshot written by the current run; absent, empty, malformed, symlinked, or stale snapshots (including files left from an earlier run or older than the run start) fail closed. All output paths (`VELE_ACCEPT_RESULT`, `VELE_SELFTEST_JSON`, `VELE_SNAPSHOT_PNG`) must stay inside `VELE_ACCEPT_DIR` without symlink traversal, and `accept.sh` removes only those verified owned outputs before checking the binary so early failures (such as a missing or non-executable binary) never leave a stale pass or delete unrelated files. Candidate execution is bounded relative to `SELFTEST_TIMEOUT`; on timeout `accept.sh` terminates or kills only the child process it started and exits non-zero.

### `scripts/promote.sh`

Validates `accept-result.json` (either passed as `$1` or via `$VELE_ACCEPT_RESULT` / `$VELE_ACCEPT_DIR/accept-result.json`):

1. `pass` must be boolean `true`.
2. `binarySha256` must match both `$VELE_NEXT_APP/Contents/MacOS/Vele` and the staged copy of that executable.
3. The installed, candidate and backup bundles must have distinct, non-overlapping paths. `VELE_PREV_APP` defaults to `Vele.prev.app` beside the installed bundle.

If any check fails, `promote.sh` exits non-zero before moving the installed bundle. On success it sets `CFBundleIdentifier` to `org.vele.app` in the staged `Info.plist`, moves the existing `$VELE_APP` to `$VELE_PREV_APP` and installs the staged bundle at `$VELE_APP`.

## Thresholds

| Variable | Default | Check |
| --- | --- | --- |
| `SELFTEST_TIMEOUT` | `40` | Maximum seconds to wait for `--selftest` to complete. |
| `MAX_FAILED_IMAGES` | `0` | `sum(home.rows[*].failedImages) <= MAX_FAILED_IMAGES`. |
| `MAX_LAYOUT_CONFLICTS` | `0` | Unified log AppKit Layout constraint conflicts for the app PID `<= MAX_LAYOUT_CONFLICTS`. |
| `MAX_FIRST_PAINT_MS` | *(unset)* | When set, requires `0 <= timing.firstPaintMs <= MAX_FIRST_PAINT_MS`. |
| *(fixed)* | `0` | App exits with status `0` within the bounded timeout. |
| *(fixed)* | `PNG` | Snapshot is a fresh, non-empty, decodable PNG written during this run. |
| *(fixed)* | `true` | `window.visible == true`. |
| *(fixed)* | `[]` | `home refresh`: `home.refreshFailures` is present and an empty array (`[]`). |
| *(fixed)* | `1` | `home.rows.length >= 1`. |
