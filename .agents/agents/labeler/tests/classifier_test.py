# SPDX-FileCopyrightText: Copyright (c) 2025-2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0

"""Offline tests for tool-free Claude subprocess classification."""

import json
import os
import signal
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

from classifier import (
    ClassifierError,
    ModelConfig,
    classification_request,
    classify,
    completed_proposal,
)


def envelope(proposal=None, **changes):
    return json.dumps(
        {
            "type": "result",
            "subtype": "success",
            "is_error": False,
            "result": json.dumps(proposal or {"area": "area:platform"}),
            "usage": {"input_tokens": 12},
            "total_cost_usd": 0.01,
        }
        | changes
    )


class ClassifierTests(unittest.TestCase):
    def setUp(self):
        self.request = classification_request(
            ModelConfig(), "Trusted policy", {"body": "Evidence $(literal)"}
        )

    def test_config_and_request_validate_inputs(self):
        for model, budget in [("", 50), ("sonnet", 0), ("sonnet", True)]:
            with (
                self.subTest(model=model, budget=budget),
                self.assertRaises(ValueError),
            ):
                ModelConfig(model, budget)
        for instructions, evidence in [
            ("", {"body": "text"}),
            ("policy", {}),
            ("policy", []),
        ]:
            with self.assertRaises(ValueError):
                classification_request(ModelConfig(), instructions, evidence)
        self.assertNotIn("agent", self.request)
        self.assertIn("untrusted evidence", self.request["system"])

    def test_completion_returns_proposal_and_usage(self):
        result = completed_proposal(envelope())
        self.assertEqual(result["proposal"], {"area": "area:platform"})
        self.assertEqual(result["usage"], {"input_tokens": 12})
        self.assertEqual(result["estimated_cost_usd"], 0.01)
        self.assertEqual(
            completed_proposal(envelope({"expand_evidence": ["comments"]}))["proposal"],
            {"expand_evidence": ["comments"]},
        )

    def test_rejects_errors_truncation_tools_and_nonobject_results(self):
        outputs = [
            "not JSON",
            "[]",
            envelope(is_error=True),
            envelope(subtype="error_max_budget_usd"),
            envelope(stop_reason="max_tokens"),
            envelope(stop_reason="tool_use"),
            envelope(result="{}"),
            envelope(result="[]"),
            envelope(result="```json\n{}\n```"),
        ]
        for output in outputs:
            with self.subTest(output=output), self.assertRaises(ClassifierError):
                completed_proposal(output)

    def test_actual_subprocess_gets_literal_evidence_and_no_github_credentials(self):
        with tempfile.TemporaryDirectory() as directory:
            executable = Path(directory) / "claude"
            executable.write_text("""#!/usr/bin/env python3
import json, os, sys
proposal = {"arguments": sys.argv[1:], "evidence": json.load(sys.stdin), "environment": dict(os.environ), "cwd": os.getcwd()}
print(json.dumps({"type": "result", "subtype": "success", "is_error": False, "result": json.dumps(proposal)}))
""")
            executable.chmod(0o755)
            with patch.dict(
                os.environ,
                {
                    "GH_TOKEN": "github-secret",
                    "GITHUB_TOKEN": "github-secret",
                    "ANTHROPIC_API_KEY": "openshell:resolve:placeholder",
                    "ANTHROPIC_BASE_URL": "https://untrusted.invalid",
                    "CLAUDE_CODE_OAUTH_TOKEN": "other-secret",
                },
            ):
                result = classify(self.request, executable=str(executable))
        proposal = result["proposal"]
        arguments = proposal["arguments"]
        for flag in ("--bare", "--strict-mcp-config", "--no-session-persistence"):
            self.assertIn(flag, arguments)
        self.assertEqual(arguments[arguments.index("--tools") + 1], "")
        self.assertEqual(arguments[arguments.index("--disallowedTools") + 1], "*")
        self.assertEqual(
            arguments[arguments.index("--mcp-config") + 1], '{"mcpServers":{}}'
        )
        self.assertEqual(proposal["evidence"], self.request["evidence"])
        for key in (
            "GH_TOKEN",
            "GITHUB_TOKEN",
            "ANTHROPIC_BASE_URL",
            "CLAUDE_CODE_OAUTH_TOKEN",
        ):
            self.assertNotIn(key, proposal["environment"])
        self.assertEqual(
            proposal["environment"]["ANTHROPIC_API_KEY"],
            "openshell:resolve:placeholder",
        )
        self.assertNotEqual(proposal["environment"]["HOME"], os.environ.get("HOME"))
        self.assertFalse(Path(proposal["cwd"]).exists())

    def test_timeout_and_interrupt_kill_the_process_group(self):
        for failure in (subprocess.TimeoutExpired("claude", 1), KeyboardInterrupt()):
            process = Mock(pid=123, returncode=0)
            process.communicate.side_effect = [failure, ("", "")]
            expected = (
                ClassifierError
                if isinstance(failure, subprocess.TimeoutExpired)
                else KeyboardInterrupt
            )
            with (
                patch("classifier.subprocess.Popen", return_value=process) as start,
                patch("classifier.os.killpg") as kill,
                self.assertRaises(expected),
            ):
                classify(self.request, timeout=1)
            self.assertTrue(start.call_args.kwargs["start_new_session"])
            kill.assert_called_once_with(123, signal.SIGKILL)
            self.assertEqual(process.communicate.call_count, 2)

    def test_spawn_and_exit_failures_are_not_retried(self):
        with (
            patch(
                "classifier.subprocess.Popen", side_effect=FileNotFoundError
            ) as start,
            self.assertRaises(ClassifierError),
        ):
            classify(self.request)
        start.assert_called_once()
        process = Mock(returncode=1)
        process.communicate.return_value = ("", "diagnostic")
        with (
            patch("classifier.subprocess.Popen", return_value=process),
            self.assertRaises(ClassifierError),
        ):
            classify(self.request)

    def test_sigterm_uses_interrupt_cleanup_and_restores_handler(self):
        original = signal.getsignal(signal.SIGTERM)
        process = Mock(pid=123, returncode=0)

        def terminated(*_args, **_kwargs):
            if process.communicate.call_count == 1:
                handler = signal.getsignal(signal.SIGTERM)
                assert callable(handler)
                handler(signal.SIGTERM, None)
            return ("", "")

        process.communicate.side_effect = terminated
        with (
            patch("classifier.subprocess.Popen", return_value=process),
            patch("classifier.os.killpg") as kill,
            self.assertRaises(KeyboardInterrupt),
        ):
            classify(self.request)
        kill.assert_called_once_with(123, signal.SIGKILL)
        self.assertEqual(signal.getsignal(signal.SIGTERM), original)

    def test_invalid_timeout_never_starts_process(self):
        for timeout in (0, -1, float("nan"), float("inf")):
            with (
                patch("classifier.subprocess.Popen") as start,
                self.assertRaises(ValueError),
            ):
                classify(self.request, timeout=timeout)
            start.assert_not_called()


if __name__ == "__main__":
    unittest.main()
