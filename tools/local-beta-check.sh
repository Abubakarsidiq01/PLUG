#!/bin/sh
# Isolated rehearsal only. No configured deployment, cloud provider or carrier.
set -eu
cd "$(dirname "$0")/.."
unset PLUG_WEB_URL PLUG_API_URL PLUG_ADMIN_PREVIEW PLUG_REQUEST_RECOVERY_ENABLED
export CI=1 NEXT_TELEMETRY_DISABLED=1 NEXT_PUBLIC_SITE_URL=http://localhost:3000
node --test tests/contracts/daily-review.test.mjs
node tools/local-daily-drill.mjs
pnpm --filter @plug/web build
pnpm --filter @plug/web test:e2e --workers=3 --retries=0 --reporter=line
node tools/local-recovery-drill.mjs
