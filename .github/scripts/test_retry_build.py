#!/usr/bin/env python3
"""Fixture and orchestration tests for the Build Trio runner-capacity retry."""

from __future__ import annotations

import json
import unittest
from pathlib import Path
from typing import Dict, List, Optional

import retry_build
from retry_build import (
    AlreadyRunning,
    Decision,
    GhClient,
    GitHubError,
    RetryLoop,
    Snapshot,
    decide,
)


FIXTURES = Path(__file__).with_name("testdata") / "retry_build_cases.json"
WORKFLOW = Path(__file__).resolve().parents[1] / "workflows" / "retry_build.yml"
CAPACITY_MESSAGE = (
    "The job was not acquired by Runner of type hosted even after multiple attempts"
)


def snapshot_for(attempt: int, mode: str) -> Snapshot:
    run: Dict[str, object] = {
        "status": "completed",
        "conclusion": "failure",
        "run_attempt": attempt,
    }
    if mode == "capacity":
        job: Dict[str, object] = {
            "id": 11,
            "name": "Build",
            "conclusion": "cancelled",
            "runner_id": 0,
            "runner_name": "",
            "steps": [],
            "check_run_url": "https://api.github.com/repos/example/Trio/check-runs/11",
        }
        annotations = {"11": [{"message": CAPACITY_MESSAGE}]}
    elif mode == "acquired":
        run["status"] = "in_progress"
        run["conclusion"] = None
        job = {
            "id": 11,
            "name": "Build",
            "conclusion": None,
            "runner_id": 5,
            "runner_name": "GitHub Actions 5",
            "steps": [{"name": "Set up job", "status": "completed", "conclusion": "success"}],
        }
        annotations = {}
    elif mode == "queued":
        run["status"] = "in_progress"
        run["conclusion"] = None
        job = {
            "id": 11,
            "name": "Build",
            "conclusion": None,
            "runner_id": 0,
            "runner_name": "",
            "steps": [],
        }
        annotations = {}
    else:
        raise AssertionError(mode)
    job["run_attempt"] = attempt
    return Snapshot(run=run, jobs=[job], annotations_by_job_id=annotations)


class ManualClock:
    def __init__(self) -> None:
        self.now = 0.0
        self.slept: List[int] = []
        self.on_sleep = None

    def monotonic(self) -> float:
        return self.now

    def sleep(self, seconds: int) -> None:
        self.slept.append(seconds)
        self.now += seconds
        if self.on_sleep is not None:
            self.on_sleep(seconds)


class FakeGitHub:
    def __init__(self) -> None:
        self.attempt = 1
        self.mode = "capacity"
        self.reruns: List[int] = []
        self.fail_rerun = False

    def snapshot(self, run_id: int) -> Snapshot:
        return snapshot_for(self.attempt, self.mode)

    def rerun(self, run_id: int) -> None:
        if self.fail_rerun:
            raise AlreadyRunning("already running")
        self.reruns.append(self.attempt)
        self.attempt += 1


class DecisionFixtureTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        payload = json.loads(FIXTURES.read_text(encoding="utf-8"))
        cls.cases = payload["cases"]

    def test_fixture_names_are_unique(self) -> None:
        names = [case["name"] for case in self.cases]
        self.assertEqual(len(names), len(set(names)))

    def test_fixtures(self) -> None:
        for case in self.cases:
            with self.subTest(case=case["name"]):
                snapshot = Snapshot(
                    run=case["run"],
                    jobs=case["jobs"],
                    annotations_by_job_id=case.get("annotations") or {},
                )
                if "expected_attempt" in case:
                    expected: Optional[int] = case["expected_attempt"]
                else:
                    expected = case["run"]["run_attempt"]
                decision = decide(snapshot, expected_attempt=expected)
                self.assertEqual(decision.retry, case["retry"])
                self.assertEqual(decision.wait_seconds, case["wait_seconds"])
                self.assertEqual(decision.reason, case["reason"])


class OrchestratorTests(unittest.TestCase):
    def _loop(self, github: FakeGitHub, clock: ManualClock) -> RetryLoop:
        return RetryLoop(
            github,
            sleep=clock.sleep,
            clock=clock,
            poll_seconds=30,
            max_poll_seconds=40 * 60,
            rerun_visible_seconds=5 * 60,
            max_polls=20,
        )

    def test_four_capacity_failures_then_stop(self) -> None:
        github = FakeGitHub()
        clock = ManualClock()
        code = self._loop(github, clock).run(run_id=99, event_attempt=1)
        self.assertEqual(code, 0)
        self.assertEqual(github.reruns, [1, 2, 3, 4])
        self.assertEqual(github.attempt, 5)
        backoffs = [seconds for seconds in clock.slept if seconds >= 600]
        self.assertEqual(backoffs, [600, 1200, 2400, 3600])

    def test_stops_when_a_later_attempt_acquires_a_runner(self) -> None:
        github = FakeGitHub()
        clock = ManualClock()

        original = github.rerun

        def rerun(run_id: int) -> None:
            original(run_id)
            if github.attempt >= 2:
                github.mode = "acquired"

        github.rerun = rerun  # type: ignore[method-assign]
        code = self._loop(github, clock).run(run_id=99, event_attempt=1)
        self.assertEqual(code, 0)
        self.assertEqual(github.reruns, [1])
        self.assertEqual([seconds for seconds in clock.slept if seconds >= 600], [600])

    def test_stale_event_does_not_rerun(self) -> None:
        github = FakeGitHub()
        github.attempt = 3
        clock = ManualClock()
        code = self._loop(github, clock).run(run_id=99, event_attempt=1)
        self.assertEqual(code, 0)
        self.assertEqual(github.reruns, [])
        self.assertEqual(clock.slept, [])

    def test_change_during_backoff_does_not_rerun(self) -> None:
        github = FakeGitHub()
        clock = ManualClock()

        def on_sleep(seconds: int) -> None:
            if seconds >= 600:
                github.mode = "queued"
                github.attempt = 2

        clock.on_sleep = on_sleep
        code = self._loop(github, clock).run(run_id=99, event_attempt=1)
        self.assertEqual(code, 0)
        self.assertEqual(github.reruns, [])

    def test_rerun_that_never_starts_is_an_error(self) -> None:
        github = FakeGitHub()

        def rerun(run_id: int) -> None:
            github.reruns.append(github.attempt)

        github.rerun = rerun  # type: ignore[method-assign]
        clock = ManualClock()
        with self.assertRaises(GitHubError):
            self._loop(github, clock).run(run_id=99, event_attempt=1)
        self.assertEqual(github.reruns, [1])

    def test_stale_jobs_are_not_the_rerun_result(self) -> None:
        clock = ManualClock()
        github = FakeGitHub()
        polls = {"n": 0}

        def snapshot(run_id: int) -> Snapshot:
            if not github.reruns:
                return snapshot_for(1, "capacity")
            polls["n"] += 1
            if polls["n"] == 1:
                # Run id moved to attempt 2, but the jobs list is still attempt 1
                # and still looks like a finished capacity cancel.
                stale = snapshot_for(1, "capacity")
                run = dict(stale.run)
                run["run_attempt"] = 2
                return Snapshot(run, stale.jobs, stale.annotations_by_job_id)
            fresh = snapshot_for(2, "acquired")
            return fresh

        github.snapshot = snapshot  # type: ignore[method-assign]
        code = self._loop(github, clock).run(run_id=99, event_attempt=1)
        self.assertEqual(code, 0)
        self.assertEqual(github.reruns, [1])
        self.assertEqual([seconds for seconds in clock.slept if seconds >= 600], [600])
        self.assertGreaterEqual(polls["n"], 2)

    def test_already_running_is_polled_instead_of_failing(self) -> None:
        github = FakeGitHub()
        clock = ManualClock()

        def rerun(run_id: int) -> None:
            github.reruns.append(github.attempt)
            github.attempt += 1
            github.mode = "acquired"
            raise AlreadyRunning("already running")

        github.rerun = rerun  # type: ignore[method-assign]
        code = self._loop(github, clock).run(run_id=99, event_attempt=1)
        self.assertEqual(code, 0)
        self.assertEqual(github.reruns, [1])


class GhClientTests(unittest.TestCase):
    def test_reads_jobs_and_annotations_then_reruns_with_gh(self) -> None:
        calls: List[List[str]] = []

        def run_command(args) -> str:
            calls.append(list(args))
            path = args[-1]
            if args[:3] == ["gh", "run", "rerun"]:
                return ""
            if path.endswith("/actions/runs/55"):
                return json.dumps(
                    {"status": "completed", "conclusion": "failure", "run_attempt": 1}
                )
            if "/jobs?" in path:
                return json.dumps(
                    {
                        "total_count": 1,
                        "jobs": [
                            {
                                "id": 11,
                                "name": "Build",
                                "conclusion": "cancelled",
                                "runner_id": 0,
                                "runner_name": "",
                                "steps": [],
                                "check_run_url": "https://api.github.com/repos/example/Trio/check-runs/11",
                            }
                        ],
                    }
                )
            if "/annotations?" in path:
                return json.dumps([{"message": CAPACITY_MESSAGE}])
            raise AssertionError(args)

        client = GhClient("example/Trio", run_command=run_command)
        decision = decide(client.snapshot(55), expected_attempt=1)
        self.assertEqual(decision, Decision(True, 600, "capacity_cancel", 1))
        client.rerun(55)
        self.assertEqual(
            calls[-1],
            ["gh", "run", "rerun", "55", "--repo", "example/Trio"],
        )
        self.assertTrue(any(args[1] == "api" for args in calls))
        joined = " ".join(" ".join(args) for args in calls)
        self.assertNotIn("GH_PAT", joined)
        self.assertNotIn("token", joined.lower())

    def test_forbidden_rerun_does_not_look_like_already_running(self) -> None:
        def run_command(args) -> str:
            raise GitHubError(
                "GITHUB_TOKEN could not access this Actions API. HTTP 403 Resource not accessible"
            )

        client = GhClient("example/Trio", run_command=run_command)
        with self.assertRaises(GitHubError) as caught:
            client.rerun(55)
        self.assertNotIsInstance(caught.exception, AlreadyRunning)

    def test_default_gh_classifies_409(self) -> None:
        def fake_run(*args, **kwargs):
            class Proc:
                returncode = 1
                stdout = ""
                stderr = "gh: This workflow is already running (HTTP 409)"

            return Proc()

        original = retry_build.subprocess.run
        original_which = retry_build.shutil.which
        retry_build.subprocess.run = fake_run
        retry_build.shutil.which = lambda name: "/usr/bin/gh"
        try:
            with self.assertRaises(AlreadyRunning):
                retry_build._default_gh(["gh", "run", "rerun", "1", "--repo", "example/Trio"])
        finally:
            retry_build.subprocess.run = original
            retry_build.shutil.which = original_which


class WorkflowFileTests(unittest.TestCase):
    def test_workflow_is_least_privilege_and_scoped(self) -> None:
        text = WORKFLOW.read_text(encoding="utf-8")
        self.assertIn('workflows: ["4. Build Trio"]', text)
        self.assertIn("completed", text)
        self.assertIn("actions: write", text)
        self.assertIn("checks: read", text)
        self.assertIn("contents: read", text)
        self.assertIn("retry-build-${{ github.event.workflow_run.id }}", text)
        self.assertIn("cancel-in-progress: false", text)
        self.assertIn("github.token", text)
        self.assertIn("timeout-minutes: 360", text)
        self.assertNotIn("GH_PAT", text)
        self.assertNotIn("secrets.", text)
        self.assertNotIn("workflow_run.head_sha", text)
        self.assertNotIn("build_trio.yml", text)


if __name__ == "__main__":
    unittest.main()
