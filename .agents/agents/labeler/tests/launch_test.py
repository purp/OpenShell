"""Host launcher tests; all image and OpenShell operations are faked."""

import io
import json
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import launch


class LaunchTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.output = Path(self.temp.name) / "output"
        self.arguments = [
            "3",
            "--gateway",
            "os-local-ci",
            "--workspace",
            "factory",
            "--output",
            str(self.output),
            "--trusted-actor",
            "purp",
            "--name",
            "lbl-test",
        ]
        self.calls = []
        self.exec_status = 0
        self.download_status = 0

    def transport(self, command, **options):
        self.calls.append((command, options))
        status = (
            self.exec_status
            if "exec" in command
            else self.download_status
            if "download" in command
            else 0
        )
        return subprocess.CompletedProcess(
            command, status, stdout="openshell/labeler:test\n"
        )

    def invoke(self, arguments=None):
        with (
            patch("launch.subprocess.run", side_effect=self.transport),
            patch("sys.stdout", new_callable=io.StringIO),
            patch("sys.stderr", new_callable=io.StringIO),
        ):
            return launch.main(self.arguments if arguments is None else arguments)

    def test_preview_scopes_all_operations_and_keeps_credentials_out_of_arguments(self):
        self.assertEqual(self.invoke(), 0)
        commands = [command for command, _options in self.calls]
        self.assertEqual(len(commands), 4)
        for command in commands[1:]:
            self.assertEqual(
                command[:5],
                ["openshell", "--gateway", "os-local-ci", "--workspace", "factory"],
            )
        create, execute, download = commands[1:]
        self.assertIn("--no-auto-providers", create)
        self.assertEqual(create[-2:], ["sleep", "infinity"])
        self.assertIn("claude-code", create)
        self.assertIn("github-labeler", create)
        self.assertIn(launch.REMOTE_RUNNER, execute)
        self.assertNotIn("--apply", execute)
        self.assertEqual(download[-1], str(self.output / "artifacts"))
        record = json.loads((self.output / "launch.json").read_text())
        self.assertEqual(record["sandbox"], "lbl-test")
        self.assertEqual(self.output.stat().st_mode & 0o777, 0o700)

    def test_apply_reuses_saved_sandbox_without_build_or_creation(self):
        self.invoke()
        self.calls.clear()
        arguments = [*self.arguments[:-2], "--apply"]
        self.assertEqual(self.invoke(arguments), 0)
        commands = [command for command, _options in self.calls]
        self.assertEqual(len(commands), 2)
        self.assertIn("exec", commands[0])
        self.assertIn("--apply", commands[0])
        self.assertIn("lbl-test", commands[0])

    def test_apply_cannot_switch_workspace_or_item(self):
        self.invoke()
        for option, replacement in [("--workspace", "other"), ("--gateway", "tools")]:
            self.calls.clear()
            arguments = [*self.arguments[:-2], "--apply"]
            arguments[arguments.index(option) + 1] = replacement
            self.assertEqual(self.invoke(arguments), 1)
            self.assertEqual(self.calls, [])
        arguments = [*self.arguments[:-2], "--apply"]
        arguments[0] = "4"
        self.assertEqual(self.invoke(arguments), 1)

    def test_failed_or_uncertain_exec_still_downloads_and_never_retries(self):
        self.exec_status = 74
        self.assertEqual(self.invoke(), 74)
        self.assertEqual(sum("exec" in command for command, _options in self.calls), 1)
        self.assertIn("download", self.calls[-1][0])

    def test_download_failure_is_reported_without_deleting_sandbox(self):
        self.download_status = 1
        self.assertEqual(self.invoke(), 1)
        self.assertFalse(any("delete" in command for command, _options in self.calls))

    def test_request_preview_is_forwarded(self):
        self.assertEqual(self.invoke([*self.arguments, "--request-preview"]), 0)
        self.assertIn("--request-preview", self.calls[2][0])

    def test_existing_output_and_invalid_names_stop_before_building(self):
        self.output.mkdir()
        (self.output / "keep").write_text("existing evidence")
        self.assertEqual(self.invoke(), 1)
        self.assertEqual(self.calls, [])
        self.arguments[-1] = "Invalid_Name"
        self.assertEqual(self.invoke(), 1)
        self.assertEqual(self.calls, [])

    def test_build_only_does_not_create_or_execute_sandbox(self):
        self.assertEqual(
            self.invoke(
                [
                    "--build-only",
                    "--gateway",
                    "tools",
                    "--workspace",
                    "factory",
                    "--publish-image",
                    "registry.example.com/labeler:test",
                ]
            ),
            0,
        )
        self.assertEqual(len(self.calls), 1)
        self.assertEqual(
            self.calls[0][0][-3:], ["tools", "", "registry.example.com/labeler:test"]
        )
        self.assertEqual(self.calls[0][1]["env"]["OPENSHELL_WORKSPACE"], "factory")

    def test_invalid_limits_stop_before_remote_operations(self):
        for options in (
            ["--timeout", "nan"],
            ["--max-rounds", "0"],
            ["--budget-cents", "1"],
        ):
            self.assertEqual(self.invoke(self.arguments + options), 1)
            self.assertEqual(self.calls, [])


if __name__ == "__main__":
    unittest.main()
