# Labeler

Run one issue or PR through deterministic preparation, tool-free Claude classification, validation, and a label preview inside an OpenShell sandbox. Application requires an explicit second invocation against the saved preview. No automatic dispatch is installed.

## Setup

The host needs OpenShell, uv, and Ruby for the shared image transport. Building also needs Docker Buildx or Podman. The image supplies Python, gh, and the pinned native Claude CLI; no Anthropic SDK or managed-agent configuration is required.

The default target is gateway `tools`, workspace `factory`. Pass both selectors explicitly for local tests. The workspace must exist. Platform administrators bypass membership checks; a future service identity needs its own access. No members or workspace permissions are created by the launcher.

Use the existing `claude-code` provider/profile. Its binary rules must admit the image's `/usr/local/bin/claude`. Credentials stay gateway-managed; do not put them in arguments, the image, or evidence.

Import the [GitHub labeling profile](providers/github-labeler.yaml) into the target workspace and create a `github-labeler` provider using a repository-scoped token. The profile permits evidence reads and label additions/removals, not comments, reviews, pushes, or repository-label creation. Confirm the providers before launching:

```shell
openshell --gateway os-local-ci --workspace factory profile describe claude-code
openshell --gateway os-local-ci --workspace factory profile import \
  -f .agents/agents/labeler/providers/github-labeler.yaml
openshell --gateway os-local-ci --workspace factory provider create \
  --name github-labeler --type github-labeler --credential GITHUB_TOKEN
```

Load `GITHUB_TOKEN` securely in the host environment before provider creation. Use `--claude-provider` and `--github-provider` for existing provider instance names. Provision canonical taxonomy/routing definitions and `meta:labeler-checkpoint` before corresponding applications; the runner never creates repository labels.

## Build and preview locally

```shell
mise run labeler:build -- --gateway os-local-ci --workspace factory

packet_dir=$(mktemp -d /tmp/openshell-labeler.XXXXXX)
uv run --no-project .agents/agents/labeler/run.py 5276 \
  --gateway os-local-ci --workspace factory \
  --output "$packet_dir" --trusted-actor purp --executor purp --human
```

The launcher builds the current checkout, creates a retained sandbox, runs `bin/runner.py`, and downloads artifacts to `$packet_dir/artifacts/`. `launch.json` records the sandbox and target. The GitHub executor must match the attached token's actual identity.

Preview starts billable model calls only for eligible, changed items, and performs no GitHub writes. `--request-preview` prepares and saves a request without invoking Claude; use a fresh output directory for a subsequent classification. `--force` bypasses only unchanged detection.

Claude runs in bare print mode with no tools, MCP servers, project customizations, or session persistence. Its isolated environment excludes GitHub credentials. Model instructions come from the image's trusted skill, contract, policy, and prompt; item content remains evidence. Use `--model` to select a specific model ID instead of the default `sonnet` alias.

The default estimated budget is 50 cents divided across four possible classification/expansion rounds. `--budget-cents`, `--max-rounds` (1–8), and `--timeout` control those bounds. Claude's spending limit is a client estimate, not a guaranteed billing ceiling. The runner shares a classification deadline across rounds and kills the Claude process group on timeout or interruption. In-flight inference may still incur charges.

## Review and apply

Review `artifacts/preview.json`, including exact mutations, ambiguity, and prerequisites. Then authorize that saved one-item application:

```shell
uv run --no-project .agents/agents/labeler/run.py 5276 \
  --gateway os-local-ci --workspace factory \
  --output "$packet_dir" --trusted-actor purp --executor purp --apply --human
```

Application reuses the retained sandbox, makes no model call, and rechecks fresh eligibility, evidence, labels, and events. The helper binds exact mutations, verifies additions before removals, and independently verifies completion. A classification no-op can require checkpoint bookkeeping. See the [result contract](skills/label-issue/references/result-contract.md).

`executions.json` records local execution IDs, round outcomes, usage, and estimated cost. Proposals, previews, and application reports remain in the private output directory. Lookup, validation, partial-write, and uncertain-delivery failures never trigger automatic replay.

The sandbox remains running for application and recovery, including after failures. Read its name from `launch.json` and delete it when finished:

```shell
openshell --gateway os-local-ci --workspace factory sandbox delete SANDBOX_NAME
```

If artifact transfer or command delivery fails, inspect that sandbox before retrying anything that could write labels. Keep one executor per item; local locking does not coordinate different hosts.

## Kubernetes image delivery

Build on the host and publish to a registry accessible to the cluster:

```shell
mise run labeler:build -- --gateway tools --workspace factory \
  --publish-image REGISTRY/REPOSITORY:TAG
```

The build prints a digest-pinned reference. Pass it as `--image REGISTRY/REPOSITORY@sha256:DIGEST` to the same preview command with `--gateway tools --workspace factory`; this skips local builds. Use only trusted images matching this runner. Configure builder push access, node pull access, and a node-compatible image architecture separately.

Builds reuse Gator's host-side image transport. They do not run as Kubernetes build jobs. In-cluster builds remain a shared-tooling follow-up.

## Verification

```shell
mise run test:labeling-agent
```

Offline tests fake GitHub, Claude, image builds, and OpenShell. Live image builds, provider injection, sandbox execution, and authorized applications require separate validation.
