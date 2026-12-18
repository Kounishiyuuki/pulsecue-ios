#!/usr/bin/env bash
#
# verify-release-readiness.sh
#
# Fast, local pre-submission checks for PulseCue. Concise pass/fail output —
# no full build logs. Run from the repository root.
#
#   ./Scripts/verify-release-readiness.sh          # fast checks only
#   ./Scripts/verify-release-readiness.sh --full    # + Debug/Release builds
#   PULSECUE_RELEASE_STRICT=1 ./Scripts/verify-release-readiness.sh [--full]
#       # RC / Archive / TestFlight upload: placeholder Info.plist values FAIL
#
# It is intentionally small: it verifies release-safety invariants, not a CI
# system. Manual TestFlight/App Store steps live in Docs/testflight-checklist.md
# and Docs/release-process.md.
#
set -uo pipefail

PROJECT="Pulse Cue.xcodeproj"
APP_SRC="Pulse Cue"
SCHEME="Pulse Cue"
fail=0

pass() { printf '  \033[32mOK\033[0m   %s\n' "$1"; }
warn() { printf '  \033[33mWARN\033[0m %s\n' "$1"; }
bad()  { printf '  \033[31mFAIL\033[0m %s\n' "$1"; fail=1; }
hdr()  { printf '\n\033[1m%s\033[0m\n' "$1"; }

FULL=0
[ "${1:-}" = "--full" ] && FULL=1

hdr "0. Prerequisites"
# fail-closed: the secret and QA-gating scans rely on ripgrep. If it is missing
# those scans cannot run, so we FAIL loudly rather than treat an empty (unrun)
# result as a pass.
HAVE_RG=1
if command -v rg >/dev/null 2>&1; then
  pass "ripgrep (rg) available"
else
  HAVE_RG=0
  bad "ripgrep (rg) not installed — secret & QA-gating scans cannot run (fail-closed)"
fi

hdr "1. Project parses"
if xcodebuild -list -project "$PROJECT" >/dev/null 2>&1; then
  pass "xcodebuild -list"
else
  bad "xcodebuild -list failed (project does not parse)"
fi
if plutil -lint "$PROJECT/project.pbxproj" >/dev/null 2>&1; then
  pass "pbxproj is valid"
else
  bad "pbxproj plutil -lint failed"
fi

hdr "2. Info.plist and privacy manifest"
for f in "$APP_SRC/Info.plist" "$APP_SRC/PrivacyInfo.xcprivacy" "$APP_SRC/Pulse_Cue.entitlements"; do
  if [ -f "$f" ] && plutil -lint "$f" >/dev/null 2>&1; then
    pass "$(basename "$f") present and valid"
  else
    bad "$(basename "$f") missing or invalid"
  fi
done

# main intentionally carries placeholders, so this only warns by default. A
# build that is uploaded to TestFlight/App Store must have real values here, or
# sign-in is visible but always refused (see Docs/testflight-checklist.md), so
# PULSECUE_RELEASE_STRICT=1 turns the warning into a failure.
# The one production API origin v1.0 ships with. It is the only workers.dev
# endpoint the secret/endpoint scan below lets through, and only as the exact
# PulseCueAPIBaseURL value in Info.plist; any other host (localhost, a dev or
# preview Worker) is still reported.
PROD_API_BASE_URL="https://pulsecue-api.happywestyuki.workers.dev"

for key in PulseCueAPIBaseURL GIDServerClientID; do
  val=$(/usr/libexec/PlistBuddy -c "Print :$key" "$APP_SRC/Info.plist" 2>/dev/null || true)
  case "$val" in
    ""|*YOUR_*)
      if [ "${PULSECUE_RELEASE_STRICT:-0}" = "1" ]; then
        bad "$key is a placeholder (PULSECUE_RELEASE_STRICT=1: not uploadable)"
      else
        warn "$key is a placeholder — set the production value before uploading"
      fi ;;
    *) pass "$key is set" ;;
  esac
done

API_BASE=$(/usr/libexec/PlistBuddy -c "Print :PulseCueAPIBaseURL" "$APP_SRC/Info.plist" 2>/dev/null || true)
case "$API_BASE" in
  ""|*YOUR_*) ;; # reported above
  "$PROD_API_BASE_URL") pass "PulseCueAPIBaseURL is the production origin" ;;
  *)
    if [ "${PULSECUE_RELEASE_STRICT:-0}" = "1" ]; then
      bad "PulseCueAPIBaseURL is not the production origin (PULSECUE_RELEASE_STRICT=1: not uploadable)"
    else
      warn "PulseCueAPIBaseURL is not the production origin"
    fi ;;
esac

hdr "3. App icon present"
ICON_DIR=$(find "$APP_SRC" -type d -name "AppIcon.appiconset" | head -1)
if [ -n "$ICON_DIR" ] && ls "$ICON_DIR"/*.png >/dev/null 2>&1; then
  pass "AppIcon.appiconset has image(s)"
else
  bad "AppIcon.appiconset missing image(s) (App Store blocker)"
fi

hdr "4. DEBUG QA fixtures are #if DEBUG gated in app source"
# Each app-source line that references a QA/fixture launch argument must sit in
# a file that also compiles it under DEBUG. Heuristic: flag any *.swift under
# the app source that uses a fixture argument constant without a nearby #if
# DEBUG in the same file.
if [ "$HAVE_RG" -eq 0 ]; then
  bad "QA-gating scan not run (ripgrep missing)"
else
  qa_leak=0
  while IFS= read -r sfile; do
    if rg -q "customMachineFlowArgument|glassUIRouteArgument|formGuide3DArgument|requestedGlassUIRoute|isFormGuideDebugRoute" "$sfile"; then
      if ! rg -q "#if DEBUG" "$sfile"; then
        bad "QA fixture referenced without #if DEBUG in: $sfile"
        qa_leak=1
      fi
    fi
  done < <(git ls-files "$APP_SRC" | rg '\.swift$')
  [ "$qa_leak" -eq 0 ] && pass "no ungated QA fixture usage in app source"
fi

hdr "5. Secret / endpoint scan (application-owned, excluding DEBUG + tests + docs)"
# Application source only. Loopback + fake tokens live in #if DEBUG blocks and
# are excluded by design; a hit here is a real finding.
if [ "$HAVE_RG" -eq 0 ]; then
  bad "secret/endpoint scan not run (ripgrep missing)"
else
  SECRET_HITS=$(git ls-files "$APP_SRC" | rg '\.(swift|plist|entitlements|xcprivacy)$' \
    | tr '\n' '\0' \
    | xargs -0 rg -n --no-heading \
        -e 'sk-[A-Za-z0-9]{20,}' \
        -e 'AIza[0-9A-Za-z_-]{30,}' \
        -e '-----BEGIN [A-Z ]*PRIVATE KEY-----' \
        -e '[a-z0-9]+\.workers\.dev' \
        2>/dev/null | rg -v 'YOUR_IOS_CLIENT_ID' \
        | rg -v -F -x "$APP_SRC/Info.plist:$(grep -n -F "<string>$PROD_API_BASE_URL</string>" "$APP_SRC/Info.plist" | head -1 | cut -d: -f1):	<string>$PROD_API_BASE_URL</string>" || true)
  if [ -z "$SECRET_HITS" ]; then
    pass "no hardcoded keys / private keys / workers.dev endpoints"
  else
    bad "possible secret/endpoint (inspect manually, do not paste):"
    echo "$SECRET_HITS" | sed 's/=.*/= <redacted>/' | head -5
  fi
fi

hdr "6. Working tree hygiene"
if git diff --check >/dev/null 2>&1; then
  pass "git diff --check clean (no conflict markers / whitespace errors)"
else
  bad "git diff --check reported issues"
fi

if [ "$FULL" -eq 1 ]; then
  DEST="${PULSECUE_SIM_DEST:-platform=iOS Simulator,name=iPhone 16 Pro}"
  hdr "7. Debug build"
  if xcodebuild build -project "$PROJECT" -scheme "$SCHEME" \
      -destination "$DEST" CODE_SIGNING_ALLOWED=NO >/dev/null 2>&1; then
    pass "Debug build succeeded"
  else
    bad "Debug build failed"
  fi
  hdr "8. Release build (signing disabled)"
  if xcodebuild build -project "$PROJECT" -scheme "$SCHEME" -configuration Release \
      -destination "$DEST" CODE_SIGNING_ALLOWED=NO >/dev/null 2>&1; then
    pass "Release build succeeded"
  else
    bad "Release build failed"
  fi
else
  warn "builds skipped (pass --full to run Debug + Release builds)"
fi

hdr "Result"
if [ "$fail" -eq 0 ]; then
  if [ "$FULL" -eq 1 ]; then
    printf '\033[32mAll release-readiness checks passed.\033[0m\n'
  else
    printf '\033[32mStatic release-readiness checks passed. Build checks were skipped; run with --full for complete verification.\033[0m\n'
  fi
  exit 0
else
  printf '\033[31mOne or more checks failed — see FAIL lines above.\033[0m\n'
  exit 1
fi
