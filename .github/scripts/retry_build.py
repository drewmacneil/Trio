#!/usr/bin/env python3
"""Retry a Build Trio run that GitHub cancelled before assigning a hosted runner.

The decision function is pure: a run snapshot (the run, its jobs, and the
Build job's check-run annotations) plus the attempt we believe we are looking
at. The workflow calls the orchestration loop, which uses the GitHub CLI.

A retry is allowed only when all of the following are true:

- the run has finished with conclusion ``cancelled`` or ``failure``
- there is exactly one job named ``Build``
- that job's conclusion is ``cancelled``
- that job recorded no steps
- that job has no runner (``runner_id`` 0 or missing, and an empty runner name)
- one of its check-run annotations contains ``not acquired by Runner``
- ``run_attempt`` is 1, 2, 3, or 4

``run_attempt`` starts at 1. ``gh run rerun`` keeps the same run id and
increments ``run_attempt``. The wait before rerunning attempt 1/2/3/4 is
10/20/40/60 minutes. Attempt 5 is not retried, so one original run is rerun
at most four times.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import shutil
import subprocess
import sys
import time
import urllib.error
import urllib.request
from dataclasses import dataclass
from typing import Callable, Dict, List, Mapping, Optional, Sequence


CAPACITY_MARK = "not acquired by Runner"
BUILD_JOB_NAME = "Build"
# Minutes before rerunning the attempt that just failed: 10, 20, 40, 60.
WAIT_SECONDS = {1: 10 * 60, 2: 20 * 60, 3: 40 * 60, 4: 60 * 60}
MAX_ATTEMPTS_TO_RETRY = 4
POLL_SECONDS = 30
# Observed capacity cancels finish about 20 minutes after the rerun
# (certificate jobs, then the Build job sits for 15 minutes). Stay above that
# without holding the job open for a real archive.
MAX_POLL_SECONDS = 40 * 60
RERUN_VISIBLE_SECONDS = 5 * 60
MAX_POLLS = 120
API_ROOT = "https://api.github.com"
REPO_RE = re.compile(r"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$")
RunCommand = Callable[[Sequence[str]], str]


@dataclass(frozen=True)
class Decision:
    retry: bool
    wait_seconds: int
    reason: str
    run_attempt: Optional[int]


@dataclass(frozen=True)
class Snapshot:
    run: Mapping[str, object]
    jobs: Sequence[Mapping[str, object]]
    annotations_by_job_id: Mapping[str, Sequence[Mapping[str, object]]]


class GitHubError(RuntimeError):
    pass


class AlreadyRunning(GitHubError):
    pass


class Clock:
    def monotonic(self) -> float:
        return time.monotonic()


def _attempt(run: Mapping[str, object]) -> Optional[int]:
    value = run.get("run_attempt")
    if isinstance(value, bool) or not isinstance(value, int):
        return None
    return value


def _runner_missing(job: Mapping[str, object]) -> bool:
    runner_id = job.get("runner_id")
    runner_name = job.get("runner_name")
    # `False == 0`, so exclude bools. The capacity-cancel payload uses integer 0
    # and an empty runner_name. Skipped jobs use JSON null for both.
    id_missing = runner_id is None or runner_id == "0" or (
        runner_id == 0 and not isinstance(runner_id, bool)
    )
    if isinstance(runner_name, str):
        name_missing = runner_name.strip() == ""
    else:
        name_missing = runner_name is None
    return id_missing and name_missing


def _annotation_matches(annotations: Sequence[Mapping[str, object]]) -> bool:
    for annotation in annotations:
        message = annotation.get("message") if isinstance(annotation, Mapping) else None
        if isinstance(message, str) and CAPACITY_MARK in message:
            return True
    return False


def _build_jobs(jobs: Sequence[Mapping[str, object]]) -> List[Mapping[str, object]]:
    return [job for job in jobs if job.get("name") == BUILD_JOB_NAME]


def _steps_empty(job: Mapping[str, object]) -> bool:
    # The capacity-cancel payload has `"steps": []`. A missing or non-list
    # value is not treated as empty, so a partial payload cannot retry.
    steps = job.get("steps")
    return isinstance(steps, list) and len(steps) == 0


def _jobs_attempt(snapshot: Snapshot) -> Optional[int]:
    """Highest ``run_attempt`` recorded on the jobs, if the API sent one.

    The run object can move to the next attempt before the jobs list does.
    Callers must not treat that stale list as the result of the rerun.
    """

    found: List[int] = []
    for job in snapshot.jobs:
        value = job.get("run_attempt")
        if isinstance(value, int) and not isinstance(value, bool):
            found.append(value)
    if not found:
        return None
    return max(found)


def build_has_started(snapshot: Snapshot) -> bool:
    """True when Build recorded a step or was given a runner.

    A capacity cancel has an empty steps array and no runner. A compile
    failure, a signing failure, or a cancel after the job started does not.
    """

    builds = _build_jobs(snapshot.jobs)
    if len(builds) != 1:
        return False
    job = builds[0]
    if not _steps_empty(job):
        return True
    return not _runner_missing(job)


def decide(snapshot: Snapshot, expected_attempt: Optional[int] = None) -> Decision:
    """Return whether this snapshot should be rerun, and how long to wait."""

    run = snapshot.run
    attempt = _attempt(run)
    if expected_attempt is not None and attempt != expected_attempt:
        return Decision(False, 0, "stale_attempt", attempt)
    if run.get("status") != "completed":
        return Decision(False, 0, "run_not_finished", attempt)
    if run.get("conclusion") not in ("cancelled", "failure"):
        return Decision(False, 0, "run_conclusion", attempt)

    builds = _build_jobs(snapshot.jobs)
    if len(builds) != 1:
        return Decision(False, 0, "build_job_missing", attempt)
    job = builds[0]
    if job.get("conclusion") != "cancelled":
        return Decision(False, 0, "build_conclusion", attempt)
    if not _steps_empty(job):
        return Decision(False, 0, "build_has_steps", attempt)
    if not _runner_missing(job):
        return Decision(False, 0, "build_has_runner", attempt)

    job_id = job.get("id")
    annotations = snapshot.annotations_by_job_id.get(str(job_id), ())
    if not _annotation_matches(annotations):
        return Decision(False, 0, "annotation_missing", attempt)
    if attempt not in WAIT_SECONDS:
        return Decision(False, 0, "attempt_limit", attempt)
    return Decision(True, WAIT_SECONDS[attempt], "capacity_cancel", attempt)


def _log(message: str) -> None:
    print(message, flush=True)
    summary = os.environ.get("GITHUB_STEP_SUMMARY")
    if summary:
        with open(summary, "a", encoding="utf-8") as handle:
            handle.write(message + "\n")


def _format_decision(run_id: int, decision: Decision) -> str:
    return (
        f"run {run_id} attempt {decision.run_attempt}: "
        f"retry={str(decision.retry).lower()} reason={decision.reason} "
        f"wait_seconds={decision.wait_seconds}"
    )


class RetryLoop:
    """Sleep, rerun, and repeat while the capacity-cancel signature holds.

    One workflow_run invocation performs every remaining retry. A later
    workflow_run for the same run id no-ops when ``run_attempt`` has moved
    on, which is what the concurrency group serializes.
    """

    def __init__(
        self,
        client: object,
        sleep: Callable[[int], None] = time.sleep,
        clock: Optional[Clock] = None,
        poll_seconds: int = POLL_SECONDS,
        max_poll_seconds: int = MAX_POLL_SECONDS,
        rerun_visible_seconds: int = RERUN_VISIBLE_SECONDS,
        max_polls: int = MAX_POLLS,
    ) -> None:
        self.client = client
        self.sleep = sleep
        self.clock = clock or Clock()
        self.poll_seconds = poll_seconds
        self.max_poll_seconds = max_poll_seconds
        self.rerun_visible_seconds = rerun_visible_seconds
        self.max_polls = max_polls

    def run(self, run_id: int, event_attempt: int) -> int:
        decision = decide(
            self.client.snapshot(run_id), expected_attempt=event_attempt
        )
        _log(_format_decision(run_id, decision))
        for _ in range(MAX_ATTEMPTS_TO_RETRY):
            if not decision.retry or decision.wait_seconds <= 0:
                return 0
            expected = decision.run_attempt
            if expected is None:
                return 0
            _log(
                f"run {run_id}: waiting {decision.wait_seconds}s "
                f"before rerunning attempt {expected}"
            )
            self._sleep(decision.wait_seconds)
            decision = decide(
                self.client.snapshot(run_id), expected_attempt=expected
            )
            _log(_format_decision(run_id, decision))
            if not decision.retry or decision.wait_seconds <= 0:
                _log(f"run {run_id}: conditions changed; not rerunning")
                return 0
            self._rerun(run_id)
            decision = self._wait_for_next_attempt(run_id, previous=expected)
            _log(_format_decision(run_id, decision))
            if decision.retry and (decision.run_attempt or 0) <= expected:
                _log(f"run {run_id}: attempt did not advance after rerun; stopping")
                return 1
        return 0

    def _sleep(self, seconds: int) -> None:
        # Heartbeat so a long backoff does not look like a hung step.
        # Injected sleeps (tests) are called once with the full duration.
        if self.sleep is not time.sleep:
            self.sleep(seconds)
            return
        remaining = seconds
        while remaining > 0:
            chunk = min(60, remaining)
            time.sleep(chunk)
            remaining -= chunk
            if remaining > 0:
                _log(f"still waiting, {remaining}s left before retry")

    def _rerun(self, run_id: int) -> None:
        try:
            self.client.rerun(run_id)
        except AlreadyRunning:
            _log(f"run {run_id}: rerun was rejected because the run is already in progress")
            return
        _log(f"run {run_id}: rerun requested")

    def _wait_for_next_attempt(self, run_id: int, previous: int) -> Decision:
        started = self.clock.monotonic()
        polls = 0
        while polls < self.max_polls and self.clock.monotonic() - started < self.max_poll_seconds:
            snapshot = self.client.snapshot(run_id)
            attempt = _attempt(snapshot.run)
            jobs_attempt = _jobs_attempt(snapshot)
            jobs_match = jobs_attempt is None or jobs_attempt == attempt
            if attempt is not None and attempt > previous and jobs_match:
                if build_has_started(snapshot):
                    return Decision(False, 0, "build_started", attempt)
                if snapshot.run.get("status") == "completed":
                    return decide(snapshot)
            elif (
                jobs_match
                and self.clock.monotonic() - started >= self.rerun_visible_seconds
            ):
                raise GitHubError(
                    f"rerun of {run_id} did not start a new attempt within "
                    f"{self.rerun_visible_seconds}s"
                )
            polls += 1
            self.sleep(self.poll_seconds)
        return Decision(False, 0, "poll_timeout", None)


def _validate_repo(repo: str) -> str:
    if not REPO_RE.fullmatch(repo or ""):
        raise GitHubError(f"unexpected repository name: {repo!r}")
    return repo


def _default_gh(args: Sequence[str]) -> str:
    if shutil.which("gh") is None:
        raise GitHubError("gh is not installed; it is required to call the GitHub API")
    try:
        proc = subprocess.run(
            list(args),
            check=False,
            capture_output=True,
            text=True,
            timeout=60,
        )
    except subprocess.TimeoutExpired as exc:
        raise GitHubError(f"gh timed out: {' '.join(args[:4])}") from exc
    if proc.returncode != 0:
        detail = ((proc.stderr or "") + (proc.stdout or "")).strip()
        lowered = detail.lower()
        if "409" in detail or "already running" in lowered or "currently running" in lowered:
            raise AlreadyRunning(detail or "workflow run is already running")
        if "403" in detail or "resource not accessible" in lowered:
            raise GitHubError(
                "GITHUB_TOKEN could not access this Actions API "
                "(actions: write and checks: read are required). "
                "Not using another repo secret. "
                + detail
            )
        raise GitHubError(detail or f"gh exited {proc.returncode}")
    return proc.stdout


class GhClient:
    """Read jobs and annotations, and rerun a run, through the GitHub CLI."""

    def __init__(self, repo: str, run_command: Optional[RunCommand] = None) -> None:
        self.repo = _validate_repo(repo)
        self.run_command = run_command or _default_gh

    def snapshot(self, run_id: int) -> Snapshot:
        run = self._get_json(f"repos/{self.repo}/actions/runs/{run_id}")
        jobs = self._jobs(run_id)
        annotations: Dict[str, List[Mapping[str, object]]] = {}
        builds = _build_jobs(jobs)
        if len(builds) == 1:
            check_run_url = builds[0].get("check_run_url")
            job_id = builds[0].get("id")
            if isinstance(check_run_url, str) and check_run_url:
                annotations[str(job_id)] = self._annotations(check_run_url)
        if not isinstance(run, dict):
            raise GitHubError("workflow run response was not an object")
        return Snapshot(run=run, jobs=jobs, annotations_by_job_id=annotations)

    def rerun(self, run_id: int) -> None:
        # `gh run rerun` keeps the run id and increments run_attempt.
        self.run_command(
            ["gh", "run", "rerun", str(run_id), "--repo", self.repo]
        )

    def _jobs(self, run_id: int) -> List[Mapping[str, object]]:
        jobs: List[Mapping[str, object]] = []
        page = 1
        while page <= 10:
            payload = self._get_json(
                f"repos/{self.repo}/actions/runs/{run_id}/jobs?per_page=100&page={page}"
            )
            if not isinstance(payload, dict):
                raise GitHubError("jobs response was not an object")
            batch = payload.get("jobs") or []
            if not isinstance(batch, list):
                raise GitHubError("jobs response did not contain a list")
            jobs.extend(batch)
            total = payload.get("total_count")
            if not batch or (isinstance(total, int) and len(jobs) >= total):
                break
            page += 1
        return jobs

    def _annotations(self, check_run_url: str) -> List[Mapping[str, object]]:
        # check_run_url is an absolute API URL. `gh api` accepts that form.
        annotations: List[Mapping[str, object]] = []
        base = check_run_url.rstrip("/") + "/annotations"
        for page in range(1, 6):
            separator = "&" if "?" in base else "?"
            batch = self._get_json(f"{base}{separator}per_page=100&page={page}")
            if not isinstance(batch, list):
                raise GitHubError("annotations response was not a list")
            annotations.extend(batch)
            if len(batch) < 100:
                break
        return annotations

    def _get_json(self, path: str) -> object:
        raw = self.run_command(
            [
                "gh",
                "api",
                "--method",
                "GET",
                "-H",
                "Accept: application/vnd.github+json",
                path,
            ]
        )
        if not raw or not raw.strip():
            raise GitHubError(f"empty response from {path}")
        return json.loads(raw)


def fetch_public_snapshot(repo: str, run_id: int) -> Snapshot:
    """Read a public run with no credentials. Used by --dry-run only."""

    repo = _validate_repo(repo)

    def get(url: str) -> object:
        request = urllib.request.Request(
            url,
            headers={
                "Accept": "application/vnd.github+json",
                "User-Agent": "trio-retry-build-dry-run",
            },
            method="GET",
        )
        try:
            with urllib.request.urlopen(request, timeout=30) as response:
                return json.loads(response.read().decode())
        except urllib.error.HTTPError as exc:
            raise GitHubError(f"GitHub API {exc.code} for {url}") from exc

    run = get(f"{API_ROOT}/repos/{repo}/actions/runs/{run_id}")
    jobs_payload = get(
        f"{API_ROOT}/repos/{repo}/actions/runs/{run_id}/jobs?per_page=100"
    )
    if not isinstance(run, dict) or not isinstance(jobs_payload, dict):
        raise GitHubError("unexpected public API payload")
    jobs = jobs_payload.get("jobs") or []
    annotations: Dict[str, List[Mapping[str, object]]] = {}
    builds = _build_jobs(jobs)
    if len(builds) == 1 and isinstance(builds[0].get("check_run_url"), str):
        anns = get(str(builds[0]["check_run_url"]) + "/annotations?per_page=100")
        if not isinstance(anns, list):
            raise GitHubError("annotations response was not a list")
        annotations[str(builds[0].get("id"))] = anns
    return Snapshot(run=run, jobs=jobs, annotations_by_job_id=annotations)


def _positive_int(value: str) -> int:
    try:
        number = int(value)
    except (TypeError, ValueError) as exc:
        raise argparse.ArgumentTypeError("expected an integer") from exc
    if number < 1:
        raise argparse.ArgumentTypeError("expected a positive integer")
    return number


def main(argv: Optional[Sequence[str]] = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--dry-run",
        action="store_true",
        help="evaluate a public run and exit without sleeping or rerunning",
    )
    parser.add_argument("--run-id", type=_positive_int, default=None)
    parser.add_argument("--repo", default=None)
    parser.add_argument("--event-attempt", type=_positive_int, default=None)
    args = parser.parse_args(argv)

    run_id = args.run_id
    if run_id is None:
        run_id = _positive_int(os.environ["RETRY_RUN_ID"])
    repo = args.repo or os.environ.get("RETRY_REPO") or ""
    event_attempt = args.event_attempt
    if event_attempt is None and not args.dry_run:
        event_attempt = _positive_int(os.environ["RETRY_EVENT_ATTEMPT"])

    try:
        if args.dry_run:
            snapshot = fetch_public_snapshot(repo, run_id)
            expected = event_attempt if event_attempt is not None else _attempt(snapshot.run)
            decision = decide(snapshot, expected_attempt=expected)
            _log(_format_decision(run_id, decision))
            return 0
        if event_attempt is None:
            raise GitHubError("event attempt is required")
        client = GhClient(repo)
        return RetryLoop(client).run(run_id, event_attempt)
    except (GitHubError, KeyError, json.JSONDecodeError) as exc:
        _log(f"retry-build error: {exc}")
        return 1


if __name__ == "__main__":
    sys.exit(main())
