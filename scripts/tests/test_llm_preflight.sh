#!/usr/bin/env bash
# Tests for scripts/llm-preflight.sh. The probe must skip an unfunded
# OpenRouter-only setup, proceed when another provider exists, and never
# print the API key.
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 1

fail=0
pass() { echo "ok   - $1"; }
bad()  { echo "FAIL - $1"; fail=1; }

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

mkdir -p "$TMP/bin"
cat > "$TMP/bin/curl" <<'EOF'
#!/usr/bin/env bash
out=""
url=""
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out="$2"; shift 2 ;;
    -w) shift 2 ;;
    -H|--max-time) shift 2 ;;
    -sS|-s|-S) shift ;;
    http*) url="$1"; shift ;;
    *) shift ;;
  esac
done
printf '%s\n' "$url" >> "${CURL_LOG:-/dev/null}"
if [ -n "$out" ]; then printf '%s' "${CURL_BODY:-}" > "$out"; fi
printf '%s' "${CURL_CODE:-200}"
EOF
chmod +x "$TMP/bin/curl"

# Run preflight with a clean provider env plus the given assignments.
# Usage: pf VAR=val ...
pf() {
  : > "$TMP/curl.log"
  env -u CLAUDE_CODE_OAUTH_TOKEN -u ANTHROPIC_API_KEY -u OPENROUTER_API_KEY \
    -u BANKR_LLM_KEY -u XAI_API_KEY -u AEON_LLM_PREFLIGHT -u CANDIDATES \
    PATH="$TMP/bin:$PATH" CURL_LOG="$TMP/curl.log" \
    "$@" bash scripts/llm-preflight.sh >"$TMP/out" 2>"$TMP/err"
}

# 1. No credentials at all.
if pf CANDIDATES=direct; then
  bad "no credentials should skip"
else
  rc=$?
  [ "$rc" -eq 10 ] && grep -q 'skip no-llm-credentials' "$TMP/out" \
    && pass "no credentials skip" || bad "no credentials: rc=$rc out=$(cat "$TMP/out")"
fi

# 2. Direct Anthropic key proceeds without probing OpenRouter.
if pf CANDIDATES=direct ANTHROPIC_API_KEY=sk-ant-test; then
  grep -q '^ok' "$TMP/out" && [ ! -s "$TMP/curl.log" ] \
    && pass "anthropic key proceeds without an OpenRouter probe" \
    || bad "anthropic path: $(cat "$TMP/out") curl=$(cat "$TMP/curl.log")"
else
  bad "anthropic key should proceed"
fi

# 3. Another gateway beside OpenRouter proceeds even if OpenRouter would 402.
if pf CANDIDATES="openrouter grok" OPENROUTER_API_KEY=sk-or-test XAI_API_KEY=xai-test CURL_CODE=402; then
  grep -q '^ok cascade' "$TMP/out" && [ ! -s "$TMP/curl.log" ] \
    && pass "cascade with a second provider skips the credit probe" \
    || bad "cascade: $(cat "$TMP/out")"
else
  bad "second provider should proceed"
fi

# 4. OpenRouter-only, zero remaining credits → skip. Key must not be printed.
if pf CANDIDATES=openrouter OPENROUTER_API_KEY=sk-or-secret-value \
    CURL_CODE=200 CURL_BODY='{"data":{"total_credits":0,"total_usage":0}}'; then
  bad "zero credits should skip"
else
  rc=$?
  if [ "$rc" -eq 10 ] && grep -q 'skip openrouter-unfunded' "$TMP/out"; then
    pass "zero OpenRouter credits skip"
  else
    bad "zero credits: rc=$rc out=$(cat "$TMP/out") err=$(cat "$TMP/err")"
  fi
fi
if grep -q 'sk-or-secret-value' "$TMP/out" "$TMP/err"; then
  bad "preflight printed the API key"
else
  pass "preflight does not print the API key"
fi

# 5. OpenRouter-only, HTTP 402 → skip.
if pf CANDIDATES=openrouter OPENROUTER_API_KEY=sk-or-test CURL_CODE=402 CURL_BODY='{}'; then
  bad "HTTP 402 should skip"
else
  rc=$?
  [ "$rc" -eq 10 ] && grep -q 'skip openrouter-unfunded' "$TMP/out" \
    && pass "OpenRouter HTTP 402 skip" || bad "402: rc=$rc out=$(cat "$TMP/out")"
fi

# 6. OpenRouter-only with remaining credits proceeds.
if pf CANDIDATES=openrouter OPENROUTER_API_KEY=sk-or-test \
    CURL_CODE=200 CURL_BODY='{"data":{"total_credits":5,"total_usage":1.25}}'; then
  grep -q '^ok openrouter' "$TMP/out" && pass "funded OpenRouter proceeds" || bad "funded: $(cat "$TMP/out")"
else
  bad "funded OpenRouter should proceed"
fi

# 7. Probe transport failure is fail-open.
if pf CANDIDATES=openrouter OPENROUTER_API_KEY=sk-or-test CURL_CODE=000 CURL_BODY=''; then
  grep -q '^ok' "$TMP/out" && pass "inconclusive probe fails open" || bad "fail-open: $(cat "$TMP/out")"
else
  bad "inconclusive probe should proceed"
fi

# 8. Disabled preflight proceeds even with no credentials.
if pf CANDIDATES=direct AEON_LLM_PREFLIGHT=0; then
  grep -q 'preflight-disabled' "$TMP/out" && pass "AEON_LLM_PREFLIGHT=0 disables the check" || bad "disable: $(cat "$TMP/out")"
else
  bad "disabled preflight should proceed"
fi

[ "$fail" -eq 0 ] && echo "PASS test_llm_preflight" || { echo "FAILURES in test_llm_preflight"; exit 1; }
