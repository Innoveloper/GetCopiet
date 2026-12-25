#!/bin/bash
set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MODULE_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/../../.." && pwd)"

echo "--- Ensuring Docker is running ---"
open -a Docker

while ! docker info >/dev/null 2>&1; do
    echo "Waiting for Docker daemon to start..."
    sleep 2
done

REGISTRY_URL="docker.jdbarad.duckdns.org"
REGISTRY_USER="jd"
REGISTRY_PW="@JDbarad1010"
IMAGE_NAME="copiet-server"

echo "--- Fetching Properties ---"
PROPS=$("${ROOT_DIR}/gradlew" -p "${ROOT_DIR}" -q :server:cloud:properties --no-configuration-cache)

VERSION=$(echo "$PROPS" | grep "^version: " | cut -d' ' -f2)
ENV=$(echo "$PROPS" | grep "^appEnv: " | cut -d' ' -f2)

echo "Detected Version: $VERSION"
echo "Detected Env: $ENV"

RELEASE_PATH="$REGISTRY_URL/$IMAGE_NAME:$VERSION"
FULL_IMAGE_PATH="$REGISTRY_URL/$IMAGE_NAME:$ENV"

echo "--- Building Protected Backend FatJar (ProGuard + Signed) ---"
"${ROOT_DIR}/gradlew" -p "${ROOT_DIR}" :server:cloud:buildSignFatJar

echo "--- Logging into Registry ---"
echo "$REGISTRY_PW" | docker login "$REGISTRY_URL" -u "$REGISTRY_USER" --password-stdin

echo "--- Setting up Buildx Builder ---"
if ! docker buildx inspect multi-builder >/dev/null 2>&1; then
    docker buildx create --name multi-builder --driver docker-container
fi
docker buildx use multi-builder

echo "--- Building and Pushing Multi-Arch Cloud Server Image ---"
docker buildx build --platform linux/amd64,linux/arm64 -f "${MODULE_DIR}/Dockerfile" -t "$FULL_IMAGE_PATH" -t "$RELEASE_PATH" --push "${MODULE_DIR}"

if command -v cosign >/dev/null 2>&1 && [ -n "${COSIGN_KEY:-}" ]; then
    echo "--- Signing Multi-Arch Images with Cosign ---"
    cosign sign --yes --key "$COSIGN_KEY" "$FULL_IMAGE_PATH" "$RELEASE_PATH"
else
    echo "Skipping cosign image signing (cosign or COSIGN_KEY not configured)."
fi

if [ "$ENV" = "dev" ]; then
    echo "--- Triggering Dev Webhook ---"
    curl -X POST https://portainer.jdbarad.duckdns.org/api/webhooks/da3a16cd-d442-4d71-b8da-4a83473434af
    echo ""
fi

echo "--- All Done! ---"
