---
name: trio-fork-workflow
description: Work in the public drewmacneil/Trio fork with no prior chat context. Use when branching, syncing nightscout/Trio, resolving upstream conflicts, running the local test gate, dispatching Build Trio, checking a GitHub Actions run, opening or merging a pull request, or pushing. Covers the dev branch model, conflict handling, the test gate before TestFlight, dispatch usage, and public-repo hygiene.
---

# Trio fork workflow

Use this skill at the start of a session on this fork. Mechanical build, test, screenshot, and signing rules live in `.cursor/skills/trio-build/SKILL.md`. Do not invent `xcodebuild` or workflow-dispatch commands when the shared scripts apply.

## Branch model

`dev` is this fork's default branch (`origin/HEAD` is `origin/dev`). Upstream is `nightscout/Trio`, which also uses `dev`. Do feature work on a branch off `dev`.

`.github/workflows/build_trio.yml` (Build Trio) sets both `TARGET_BRANCH` and `UPSTREAM_BRANCH` to `github.ref_name`. When the repository owner is not `nightscout` and the `SCHEDULED_SYNC` variable is not `false`, the workflow runs `aormsby/Fork-Sync-With-Upstream-action` before certificates and the archive.

- A Build Trio run on `dev` syncs this fork's `dev` with `nightscout/Trio` `dev` first. A clean sync can push new upstream commits to `dev`. A conflict fails the run and does not build or upload to TestFlight. The scheduled run also fires on `dev`.
- A feature-branch build does not sync upstream `dev`. The same step still runs, but it looks for an upstream branch of the same name. Those names are not on `nightscout/Trio`, so the step reports no new commits and the archive is built from the feature-branch tip. Observed on `cursor/health-uploader-ea73` runs: the sync step finished in the same second and "No new commits" succeeded. Do not dispatch a feature branch in order to update `dev`.

## Upstream-sync conflicts

When a `dev` sync conflicts, resolve it in a pull request. Do not retry the failing dispatch and expect the conflict to clear.

1. Fetch `origin` and `upstream` (`nightscout/Trio`).
2. Branch from current `origin/dev` and merge `upstream/dev`.
3. When the resolution is clear, prefer upstream structure and keep fork-only steps and features. A conflict on a value the fork deliberately set is not a clear "take upstream" case. That includes the toolchain or Xcode version, the runner label, and fork-only steps or settings. Keep the fork's value when it is known to work. Adopt upstream's value only when there is a clear reason, such as upstream code that requires it. If unsure, flag it to the repository owner. Do not switch it silently.

   Merge `38d943997` ("Merge upstream nightscout/Trio dev into the fork", November 2026) is the structural precedent and the toolchain counterexample. Keep the fork's pre-archive test step in `build_trio.yml`, and take upstream's synchronized Xcode project so fork sources stay members of the Trio and TrioTests folders. In that sync the Xcode path was switched from the fork's working 27.2 (`/Applications/Xcode_27.2.app`) to upstream's 27.0 (`/Applications/Xcode_27.0.app`). That path should have been kept, or flagged to the owner. The failed sync just before that merge conflicted in `.github/workflows/build_trio.yml` and `Trio.xcodeproj/project.pbxproj`.

   The Build Trio runner split is fork-pinned and must be kept through upstream syncs, the same way as the toolchain and other fork-only settings above. Hosted `xcode-27` runners are scarce. Only the archive job may use that label:

   - In `.github/workflows/build_trio.yml`, `build` (Build) stays on `xcode-27` and keeps its current Xcode selection (`/Applications/Xcode_27.0.app`). Do not change that runner or that selection unless the owner asks.
   - `check_status` (Check status) and `cancel_when_no_build` (Cancel run when there is nothing to build) in `build_trio.yml`, and `validate-access-token` (Access) in `.github/workflows/validate_secrets.yml`, stay on `ubuntu-26.04`. They do not need macOS or Xcode.
   - `validate-fastlane-secrets` (Fastlane) in `validate_secrets.yml`, and `create_certs` (Certificates) and `nuke_certs` (Nuke certificates) in `.github/workflows/create_certs.yml`, stay on `macos-26`. They need macOS for Fastlane Match, the keychain, and `sntp`. They do not select an Xcode. The stock toolchain on `macos-26` is enough.
   - Upstream commit `c4da92f55` moved this whole macOS set onto `xcode-27`. On the next sync, keep this split. Do not put Fastlane validation, certificates, or nuke certificates back on `xcode-27`.
4. Stop and ask when the choice is genuinely ambiguous: two fork-only behaviors collide, a deliberate fork value (toolchain, runner label, or fork-only setting) is in conflict and it is unclear whether to keep it, or it is unclear which fork behavior must survive. Do not guess.
5. Run the full local test gate below.
6. Scan the diff (see hygiene), push, and open a pull request into `dev`.
7. Merge that pull request with a merge commit so both parents stay and upstream history is kept. Do not squash and do not rebase the sync.

## Test gate

Run the full local gate before any CI TestFlight build, and before merging an upstream-sync pull request:

```sh
"$TRIO_CI_SCRIPTS/build-test.sh"
```

On this worker `TRIO_CI_SCRIPTS` is `/Users/Shared/trio-ci-scripts`. Run it from a checkout of this repo (the script walks up to `Trio.xcworkspace`). No `-only-testing` argument: that is the full `Trio Tests` scheme. A simulator UDID may be passed as the first argument; anything after that is forwarded to `xcodebuild`.

Plan on about 25–30 minutes. One full run on this machine, with no filter, finished in about 27 minutes (1172 tests, `TEST SUCCEEDED`). The script prints a short summary and the log path, restores every tracked `Package.resolved`, and does not need its output piped through `head` or `tail`.

This machine's selected Xcode is 26.3 (`/Applications/Xcode-26.3.0.app`). Build Trio's archive job on CI runs on the `xcode-27` runner and selects `/Applications/Xcode_27.0.app`. The other jobs in that workflow, and in the reusable workflows it calls, use `ubuntu-26.04` or `macos-26` and do not select an Xcode. That runner split is fork-pinned; see Upstream-sync conflicts. A green local run does not prove the CI compile. The workflow's own pre-archive step tests `TrioTests/HealthIngestTests`, `TrioTests/HealthIngestDosingIdentityTests`, `TrioTests/HealthIngestContractTests`, `TrioTests/LiveActivityChartTests`, and the OpenAPS suites. That step does not replace the local full gate.

## Pull requests

Feature-branch pull requests are not merged to `dev` without the repository owner's explicit approval in the current session. Upstream-sync pull requests are the exception in the section above: merge those with a merge commit once the resolution is clear and the full test gate has passed.

A docs-only change does not need `build-test.sh`. Do not dispatch a TestFlight build for a docs-only change.

## Dispatching builds

Dispatch only after the commit is on `origin` and the full local test gate for that commit has passed:

```sh
"$TRIO_CI_SCRIPTS/dispatch-build.sh" <branch>
```

Run it from this checkout. It refuses to start unless `git rev-parse HEAD` equals `git ls-remote` for `origin/<branch>`. On success it prints `run_id` and `html_url` for the new `workflow_dispatch` of `build_trio.yml`.

The script reads its own credential from outside the repo and outside `/Users/Shared/trio-ci-scripts`. Do not read, print, or quote that credential or the contents of its file. Do not search the process list, environment, shell history, keychain, or home directory for it. If the script cannot read its credential, ask the human.

A Build Trio run whose Build job is cancelled before GitHub assigns a hosted runner, or whose TestFlight upload fails from a transient network error (for example NSURLError -1009, "The Internet connection appears to be offline", or "No network route"), is retried by `.github/workflows/retry_build.yml` (up to four times total across both causes, waiting 10, 20, 40, then 60 minutes). Capacity cancels reuse the same run with `gh run rerun`. Upload network failures use `gh run rerun --failed` so earlier successful jobs are not repeated. Do not start another dispatch for that run while a retry is still pending. Compile, test, signing, and other upload failures (including a duplicate or already-uploaded build number) are not retried.

Check run status with the public API and no credentials. Unauthenticated `GET` returns 200 for this public repository:

```sh
curl -sS -H "Accept: application/vnd.github+json" \
  "https://api.github.com/repos/drewmacneil/Trio/actions/runs/<run_id>"

curl -sS -H "Accept: application/vnd.github+json" \
  "https://api.github.com/repos/drewmacneil/Trio/actions/workflows/build_trio.yml/runs?per_page=10"
```

Do not send an `Authorization` header for these reads. Useful fields are `status`, `conclusion`, `head_branch`, `head_sha`, `html_url`, and `event`.

## Public-repo hygiene

This fork is public. Never commit personal details:

- street or mailing addresses
- tailnet hostnames
- tokens, keys, passwords, or credential file paths
- email addresses
- health-server URLs
- home-directory paths or other machine-personal paths

Use generic wording in commits, pull requests, and skills. Keep fixture JSON and personal screenshots out of the repository (`trio-build`).

Before every push, read the full diff being pushed (`git diff`, `git diff --cached`, and `git log`/`git show` for the new commits). Confirm none of the items above appear, including in skill text and commit messages.

## Health ingest

The upload JSON contract is `HealthIngestWire` in `Trio/Sources/HealthIngest/HealthIngestWireFormat.swift`.

HealthKit samples may send optional fields beside `payload`: `sourceName`, `sourceBundleIdentifier`, `deviceName`, `deviceModel`, and `deviceManufacturer`. They come from `HKSample.sourceRevision.source` and `HKSample.device`. Omit a missing device and omit any value that is empty, longer than 256 UTF-16 code units, or contains a Unicode control character. Do not trim or truncate. `payload.source` stays `healthkit`. Trio's own records, including Trio glucose, insulin, carbs, and loop cycles, do not send these fields. Apple Health glucose, insulin, and carbs are separate record types, `hk_glucose`, `hk_insulin`, and `hk_carbs`. They use the same HealthKit provenance fields. The uploader does not filter them by source.

`HealthIngestWire.mappingVersion` is the switch that re-reads stored HealthKit history through the existing paged backfill (same page size, batch limits, and backlog pause). The local receipt hash includes the source fields, so an unchanged payload is still sent again with the same `(type, id)`.

The history horizon is 365 days (`HealthIngestHorizon.days`). It is not a mapping version and does not change the payload. A fresh install does not start that read on launch, and neither does a phone that only saved the day picker. The person chooses 365 and taps History's Backfill. A phone whose HealthKit cursors were cleared by the old short-page rule, and whose recorded horizon is already a year, re-checks those types from the start of the year on the next launch. On a phone that already finished the previous 90-day horizon, that tap reads the older gap once: HealthKit cursors and the Core Data rewind start 365 days ago and stop at the covered edge, so the last 90 days are not queried again. Live reads still run first. A phone with no HealthKit anchors yet reads the full year. A phone that already auto-started the year clears that pending pass once on the next launch, keeps the anchors that cover rows already uploaded, and waits for Backfill. Page size stays 250 rows in the background and 500 in the foreground. A background pass reads up to 5 historical pages, one per type, and stops when under 8 seconds of background time remain. A capped page or a query of 30 seconds or more halves that type's chunk, down to 15 minutes. A fast page under 60% of the cap doubles it, up to 7 days or the type's own default when that is longer. A window cut short by its bound keeps the current chunk. The chosen chunk is stored with the cursor. The backlog pause is unchanged. HealthKit reads pause at 6000 queued Health rows in the foreground and 1500 in the background, including while Trio uploads are failing. The Trio lane is not capped. The server still upserts on `(type, id)`, and the queue skips a matching receipt. Trio's own store still drops most glucose, insulin, and carb rows after about 90 days. Apple Health glucose, insulin, and carbs are read for the same 365-day HealthKit window as the other Health samples. A HealthKit backfill page that is shorter than the limit does not finish that type unless the query returned no rows or reached its end bound. Per-type backfill state is versioned; types finished under the old short-page rule are read again from the window.

## Sessions

Start a new agent session for each piece of work. Do not carry assumptions from an earlier chat. If something required to work in this repo is missing here, verify it and update this skill in that same change.
