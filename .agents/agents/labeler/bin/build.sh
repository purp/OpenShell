#!/usr/bin/env bash
set -euo pipefail

AGENT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ROOT_DIR="$(cd "$AGENT_DIR/../../.." && pwd)"
OPENSHELL_BIN=openshell
GATEWAY="${1:?gateway is required}"
AGENT_IMAGE="${2:-}"
PUBLISH_IMAGE="${3:-}"
K3D_CLUSTER=""

fail() { echo "error: $*" >&2; exit 1; }
log() { echo "$*" >&2; }
require_cmd() { command -v "$1" >/dev/null || fail "missing required command: $1"; }

source "$ROOT_DIR/scripts/agents/image.sh"
prepare_agent_image_transport
if [[ "$IMAGE_MODE" == prebuilt ]]; then
    printf '%s\n' "$AGENT_IMAGE"
    exit 0
fi
image_tag="${PUBLISH_IMAGE:-openshell/labeler:$(git -C "$ROOT_DIR" rev-parse --short HEAD)-$$}"
ce_build --load --file "$AGENT_DIR/deploy/Dockerfile" --tag "$image_tag" "$ROOT_DIR" >&2
deliver_agent_image "$image_tag" >&2
printf '%s\n' "$SANDBOX_FROM"
