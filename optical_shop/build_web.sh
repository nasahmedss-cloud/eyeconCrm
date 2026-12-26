#!/usr/bin/env bash
set -euo pipefail

# Default production config (can be overridden by Cloudflare environment variables)
API_URL="${API_BASE_URL:-https://eyecon-crm.onrender.com/api/v1}"
GOOGLE_ID="${GOOGLE_CLIENT_ID:-780003409098-k7mlh5dvmnsqktf5o542fdtqqlaclpru.apps.googleusercontent.com}"

# Normalize trailing slash and ensure /api/v1 suffix
API_URL="${API_URL%/}"
if [[ "$API_URL" != */api/v1 ]]; then
  API_URL="${API_URL}/api/v1"
fi

# Install Flutter if not already available in PATH
if ! command -v flutter >/dev/null 2>&1; then
  FLUTTER_DIR="${HOME}/flutter"
  if [ ! -d "$FLUTTER_DIR" ]; then
    echo "Installing Flutter SDK (stable) into ${FLUTTER_DIR}..."
    git clone https://github.com/flutter/flutter.git --depth 1 -b stable "$FLUTTER_DIR"
  fi
  export PATH="${FLUTTER_DIR}/bin:${PATH}"
fi

flutter --version
flutter pub get

echo "Building Flutter Web with API_BASE_URL=${API_URL}"
DART_DEFINES=(
  "--dart-define=API_BASE_URL=${API_URL}"
  "--dart-define=GOOGLE_CLIENT_ID=${GOOGLE_ID}"
)

if [ -n "${CLOUDFLARE_TURNSTILE_SITE_KEY:-}" ]; then
  DART_DEFINES+=("--dart-define=CLOUDFLARE_TURNSTILE_SITE_KEY=${CLOUDFLARE_TURNSTILE_SITE_KEY}")
fi

flutter build web --release --no-wasm-dry-run "${DART_DEFINES[@]}"
echo "Flutter Web build complete -> build/web"
