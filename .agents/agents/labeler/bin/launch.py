"""Host-side image delivery and retained-sandbox preview/application."""

from __future__ import annotations

import math
import os
import re
import subprocess
import sys
import uuid
from pathlib import Path

from classifier import ModelConfig
from events import item_number
from runner import argument_parser, read, write

AGENT_DIR = Path(__file__).resolve().parent.parent
REMOTE_RUNNER = "/app/.agents/agents/labeler/bin/runner.py"
REMOTE_OUTPUT = "/sandbox/run"


def main(argv=None):
    parser = argument_parser(require_item=False)
    parser.description = __doc__
    parser.add_argument("--gateway", default="tools")
    parser.add_argument("--workspace", default="factory")
    parser.add_argument("--name")
    parser.add_argument("--image", default="")
    parser.add_argument("--publish-image", default="")
    parser.add_argument("--build-only", action="store_true")
    parser.add_argument("--claude-provider", default="claude-code")
    parser.add_argument("--github-provider", default="github-labeler")
    args = parser.parse_args(argv)
    os.umask(0o077)
    if not args.build_only and (
        not args.item or not args.output or not args.trusted_actor
    ):
        parser.error("item, --output and --trusted-actor are required for labeling")
    if args.apply and (args.build_only or args.force or args.request_preview):
        parser.error("--apply cannot rebuild, force, or preview a request")
    cli = ["openshell", "--gateway", args.gateway, "--workspace", args.workspace]
    try:
        ModelConfig(args.model, args.budget_cents)
        if (
            not math.isfinite(args.timeout)
            or args.timeout <= 0
            or not 1 <= args.max_rounds <= 8
        ):
            raise ValueError("Positive finite timeout and 1..8 rounds are required")
        if args.budget_cents < args.max_rounds:
            raise ValueError("Budget cents must allow at least one cent per round")
        if args.build_only:
            result = subprocess.run(
                [
                    "bash",
                    str(AGENT_DIR / "bin/build.sh"),
                    args.gateway,
                    args.image,
                    args.publish_image,
                ],
                check=True,
                text=True,
                env=dict(os.environ, OPENSHELL_WORKSPACE=args.workspace),
            )
            return result.returncode
        number = item_number(args.item, args.repo)
        output = args.output.absolute()
        if args.apply:
            record = read(output / "launch.json")
            if any(
                record[key] != value
                for key, value in {
                    "gateway": args.gateway,
                    "workspace": args.workspace,
                    "repository": args.repo,
                    "number": number,
                }.items()
            ):
                raise ValueError(
                    "Saved launch does not match gateway, workspace or item"
                )
            if args.image or args.publish_image or args.name:
                raise ValueError(
                    "Saved application reuses its sandbox; do not specify an image or name"
                )
            name = record["sandbox"]
        else:
            name = args.name or f"lbl-{uuid.uuid4().hex[:12]}"
            if not re.fullmatch(r"[a-z0-9](?:[a-z0-9-]{0,17}[a-z0-9])?", name):
                raise ValueError(
                    "Sandbox name must be a DNS label of at most 19 characters"
                )
            output.mkdir(parents=True, mode=0o700, exist_ok=True)
            output.chmod(0o700)
            if any(output.iterdir()):
                raise ValueError("Use a new empty output directory for a preview")
            image = subprocess.run(
                [
                    "bash",
                    str(AGENT_DIR / "bin/build.sh"),
                    args.gateway,
                    args.image,
                    args.publish_image,
                ],
                check=True,
                text=True,
                stdout=subprocess.PIPE,
                env=dict(os.environ, OPENSHELL_WORKSPACE=args.workspace),
            ).stdout.strip()
            if not image or "\n" in image:
                raise ValueError("Image delivery returned no single image reference")
            write(
                output / "launch.json",
                {
                    "gateway": args.gateway,
                    "workspace": args.workspace,
                    "repository": args.repo,
                    "number": number,
                    "sandbox": name,
                    "image": image,
                },
            )
            subprocess.run(
                [
                    *cli,
                    "sandbox",
                    "create",
                    "--name",
                    name,
                    "--from",
                    image,
                    "--provider",
                    args.claude_provider,
                    "--provider",
                    args.github_provider,
                    "--no-auto-providers",
                    "--no-tty",
                    "--detach",
                    "--",
                    "sleep",
                    "infinity",
                ],
                check=True,
                stdout=sys.stderr,
            )
        print(
            f"Labeler sandbox: {args.gateway}/{args.workspace}/{name}; retained for review and recovery",
            file=sys.stderr,
        )
        command = [
            *cli,
            "sandbox",
            "exec",
            name,
            "--",
            "python3",
            REMOTE_RUNNER,
            str(number),
            "--repo",
            args.repo,
            "--output",
            REMOTE_OUTPUT,
            "--model",
            args.model,
            "--budget-cents",
            str(args.budget_cents),
            "--timeout",
            str(args.timeout),
            "--max-rounds",
            str(args.max_rounds),
        ]
        for actor in args.trusted_actor:
            command.extend(["--trusted-actor", actor])
        if args.executor:
            command.extend(["--executor", args.executor])
        for flag in ("apply", "force", "request_preview", "human"):
            if getattr(args, flag):
                command.append("--" + flag.replace("_", "-"))
        result = subprocess.run(command)
        download = subprocess.run(
            [
                *cli,
                "sandbox",
                "download",
                name,
                REMOTE_OUTPUT + "/.",
                str(output / "artifacts"),
            ],
            stdout=sys.stderr,
        )
        if download.returncode:
            print(
                "Artifact download failed; keep the sandbox and do not replay label writes",
                file=sys.stderr,
            )
            return result.returncode or download.returncode
        return result.returncode
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as error:
        print(
            f"Labeler launch failed: {error}; inspect any saved launch.json before retrying",
            file=sys.stderr,
        )
        return 1
