#!/bin/bash
###
 # @Author: LetMeFly
 # @Date: 2026-08-01 22:40:44
 # @LastEditors: LetMeFly.xyz
 # @LastEditTime: 2026-12-09 21:42:38
###

set -euo pipefail

PORT=${PORT:-8759}
REPO="LetMeFly666/my_docker_pull"
IMAGE="${1:?Usage: $0 IMAGE}"
GITHUB_TOKEN="${GITHUB_TOKEN:?GITHUB_TOKEN is not set}"
CALLBACK_TOKEN="${CALLBACK_TOKEN:?CALLBACK_TOKEN is not set}"

REQ_ID=$(uuidgen | tr '[:upper:]' '[:lower:]')
echo "Request ID: $REQ_ID"

ALIYUN_VPC=false
shift || true
while [[ $# -gt 0 ]]; do
    case "$1" in
        --aliyun-vpc)
            ALIYUN_VPC=true
            ;;
        *)
            echo "Unknown option: $1" >&2
            exit 1
            ;;
    esac
    shift
done

echo "Starting callback server"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PULL_LOG=""

coproc CALLBACK_SERVER {
    python3 "$SCRIPT_DIR/callback_server.py" \
        --port "$PORT" \
        --req-id "$REQ_ID" \
        --token "$CALLBACK_TOKEN"
}

cleanup() {
    if [ -n "${CALLBACK_SERVER_PID:-}" ] && kill -0 "$CALLBACK_SERVER_PID" 2>/dev/null; then
        echo "Stopping callback server..."
        kill "$CALLBACK_SERVER_PID" 2>/dev/null || true
        wait "$CALLBACK_SERVER_PID" 2>/dev/null || true
    fi

    if [[ -n "$PULL_LOG" ]]; then
        rm -f "$PULL_LOG"
    fi
}
trap cleanup EXIT INT TERM

echo "Dispatch workflow..."

DISPATCH_PAYLOAD=$(jq -cn \
    --arg image "$IMAGE" \
    --arg req_id "$REQ_ID" \
    '{
        event_type: "docker-pull",
        client_payload: {
            image: $image,
            req_id: $req_id
        }
    }'
)

curl \
    --fail \
    --silent \
    --show-error \
    -X POST \
    -H "Accept: application/vnd.github+json" \
    -H "Authorization: Bearer $GITHUB_TOKEN" \
    "https://api.github.com/repos/$REPO/dispatches" \
    -d "$DISPATCH_PAYLOAD"

echo "waiting callback..."

WAIT_START=$(date +%s)

(
    while true; do
        NOW=$(date +%s)
        ELAPSED=$((NOW - WAIT_START))
        printf "\rwaiting callback... ${ELAPSED}s"
        sleep 1
    done
) &
TIMER_PID=$!

read -r CALLBACK_RESULT <&"${CALLBACK_SERVER[0]}"

kill "$TIMER_PID" 2>/dev/null || true
wait "$TIMER_PID" 2>/dev/null || true

echo
echo "$CALLBACK_RESULT"

DOCKER_IMAGE=$(jq -er '.DOCKER_ALIYUN_NAME' <<< "$CALLBACK_RESULT")
EXPECTED_DIGEST=$(jq -er '.sha' <<< "$CALLBACK_RESULT")

if [[ "$ALIYUN_VPC" == true ]]; then
    if [[ "$DOCKER_IMAGE" != *.personal.cr.aliyuncs.com/* ]]; then
        echo "Not an Aliyun personal registry image: $DOCKER_IMAGE" >&2
    else
        DOCKER_IMAGE="${DOCKER_IMAGE/./-vpc.}"
    fi
fi

if [[ ! "$EXPECTED_DIGEST" =~ ^sha256:[0-9a-f]{64}$ ]]; then
    echo "Invalid expected manifest digest: $EXPECTED_DIGEST" >&2
    exit 1
fi

echo "Pulling $DOCKER_IMAGE..."

# Capture the Registry manifest digest printed by docker pull.
# Do not use docker inspect .Id: its meaning can differ between
# the legacy graphdriver and the containerd image store.
PULL_LOG=$(mktemp)

if ! docker pull "$DOCKER_IMAGE" 2>&1 | tee "$PULL_LOG"; then
    echo "Docker pull failed!" >&2
    exit 1
fi

ACTUAL_DIGEST=$(sed -nE \
    's/^Digest: (sha256:[0-9a-f]{64})$/\1/p' \
    "$PULL_LOG" | tail -n 1)

rm -f "$PULL_LOG"
PULL_LOG=""

if [[ ! "$ACTUAL_DIGEST" =~ ^sha256:[0-9a-f]{64}$ ]]; then
    echo "Failed to extract Registry manifest digest!" >&2
    exit 1
fi

echo "Expected Digest: $EXPECTED_DIGEST"
echo "Actual Digest:   $ACTUAL_DIGEST"

if [[ "$ACTUAL_DIGEST" != "$EXPECTED_DIGEST" ]]; then
    echo "Manifest digest mismatch!" >&2
    docker rmi "$DOCKER_IMAGE" >/dev/null 2>&1 || true
    exit 1
fi

echo "Manifest digest verified."
echo "Tagging as $IMAGE..."
docker tag "$DOCKER_IMAGE" "$IMAGE"
docker rmi "$DOCKER_IMAGE" >/dev/null 2>&1 || true
echo "Done: $IMAGE"
