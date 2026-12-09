#!/bin/bash
###
 # @Author: LetMeFly
 # @Date: 2026-08-01 22:40:44
 # @LastEditors: LetMeFly.xyz
 # @LastEditTime: 2026-12-09 21:47:43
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
}
trap cleanup EXIT INT TERM


# sleep 1


echo "Dispatch workflow..."


curl \
    -X POST \
    -H "Accept: application/vnd.github+json" \
    -H "Authorization: Bearer $GITHUB_TOKEN" \
    "https://api.github.com/repos/$REPO/dispatches" \
    -d "
        {
            \"event_type\": \"docker-pull\",
            \"client_payload\": {
                \"image\": \"$IMAGE\",
                \"req_id\": \"$REQ_ID\"
            }
        }
    "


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

DOCKER_IMAGE=$(echo "$CALLBACK_RESULT" | jq -r '.DOCKER_ALIYUN_NAME')
if [ "$ALIYUN_VPC" = true ]; then
    if [[ "$DOCKER_IMAGE" != *.personal.cr.aliyuncs.com/* ]]; then
        echo "Not an Aliyun personal registry image: $DOCKER_IMAGE" >&2
    else
        DOCKER_IMAGE="${DOCKER_IMAGE/./-vpc.}"
    fi
fi
EXPECTED_SHA=$(echo "$CALLBACK_RESULT" | jq -r '.sha')

echo "Pulling $DOCKER_IMAGE..."

# Read the registry manifest digest from docker pull output.
# Do not use docker inspect .Id: it differs between image stores.
PULL_LOG=$(mktemp)
if ! docker pull "$DOCKER_IMAGE" 2>&1 | tee "$PULL_LOG"; then
    rm -f "$PULL_LOG"
    exit 1
fi

ACTUAL_SHA=$(sed -nE 's/^Digest: (sha256:[0-9a-f]{64})$/\1/p' "$PULL_LOG" | tail -n 1)
rm -f "$PULL_LOG"

if [[ ! "$ACTUAL_SHA" =~ ^sha256:[0-9a-f]{64}$ ]]; then
    echo "Failed to get image manifest digest from docker pull output!" >&2
    exit 1
fi

echo "Expected SHA: $EXPECTED_SHA"
echo "Actual SHA:   $ACTUAL_SHA"

if [ "$ACTUAL_SHA" != "$EXPECTED_SHA" ]; then
    echo "SHA mismatch!" >&2
    docker rmi "$DOCKER_IMAGE" >/dev/null 2>&1 || true
    exit 1
fi

echo "SHA verified."
echo "Tagging as $IMAGE..."
docker tag "$DOCKER_IMAGE" "$IMAGE"
docker rmi "$DOCKER_IMAGE" >/dev/null 2>&1 || true
echo "Done: $IMAGE"
