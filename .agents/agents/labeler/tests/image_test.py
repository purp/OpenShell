"""Exercise image delivery with fake external tools, without building an image."""

import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path


class ImageTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.directory = Path(self.temp.name)
        self.agent = Path(__file__).resolve().parents[1]
        self.capture = self.directory / "docker.json"
        self.environment = dict(
            os.environ,
            PATH=f"{self.directory}:{os.environ['PATH']}",
            CONTAINER_ENGINE="docker",
            CAPTURE=str(self.capture),
            DRIVER="docker",
        )
        self.executable(
            "openshell",
            '#!/bin/sh\nprintf \'{"compute_drivers":[{"name":"docker"}]}\\n\'\n',
        )
        self.executable("ruby", '#!/bin/sh\ncat >/dev/null\nprintf "%s\\n" "$DRIVER"\n')
        self.executable(
            "docker",
            """#!/usr/bin/env python3
import json, os, sys
if sys.argv[1:] == ["--version"]:
    print("Docker version test")
elif sys.argv[1:3] == ["buildx", "build"]:
    with open(os.environ["CAPTURE"], "w") as stream:
        json.dump(sys.argv[1:], stream)
else:
    sys.exit(1)
""",
        )

    def executable(self, name, content):
        path = self.directory / name
        path.write_text(content)
        path.chmod(0o755)

    def build(self, image=""):
        return subprocess.run(
            ["bash", str(self.agent / "bin/build.sh"), "os-local-ci", image, ""],
            text=True,
            capture_output=True,
            env=self.environment,
        )

    def test_local_build_uses_docker_buildx_and_repository_context(self):
        result = self.build()
        self.assertEqual(result.returncode, 0, result.stderr)
        command = json.loads(self.capture.read_text())
        self.assertEqual(command[:2], ["buildx", "build"])
        self.assertEqual(command[-1], str(self.agent.parents[2]))
        self.assertIn(str(self.agent / "deploy/Dockerfile"), command)
        self.assertTrue(result.stdout.startswith("openshell/labeler:"))

    def test_digest_pinned_image_needs_no_container_engine(self):
        image = "registry.example.com/labeler@sha256:" + "a" * 64
        result = self.build(image)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), image)
        self.assertFalse(self.capture.exists())
        result = self.build("registry.example.com/labeler:mutable")
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(self.capture.exists())

    def test_kubernetes_without_explicit_delivery_fails_before_build(self):
        self.environment["DRIVER"] = "kubernetes"
        result = self.build()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Kubernetes needs", result.stderr)
        self.assertFalse(self.capture.exists())


if __name__ == "__main__":
    unittest.main()
