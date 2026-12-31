#!/usr/bin/env bash
# llm-preflight.sh — decide whether a Claude-harness run has a usable LLM route
# before spending a skill invocation on a provider that cannot bill.
#
# Exit 0  — proceed (a funded or unchecked provider is available, the probe
#           could not be completed, or AEON_LLM_PREFLIGHT=0 disabled the check).
# Exit 10 — skip the run. Stdout is one line: skip <reason>
#           Reasons: no-llm-credentials | openrouter-unfunded | openrouter-unauthorized
#
# The check never prints secret values. A network error or an unexpected
# OpenRouter response is fail-open: the real run still happens, and the
# existing gateway cascade remains the backstop.
#
# Usage: llm-preflight.sh [candidate ...]
# Candidates are the gateway names aeon.yml already resolved (space-separated
# args, or the CANDIDATES env var). With no candidates, the script asks
# llm-gateway.sh for the auto cascade.
set -uo pipefail

if [ "${AEON_LLM_PREFLIGHT:-1}" = "0" ]; then
  echo "ok preflight-disabled"
  exit 0
fi

candidates="${*:-${CANDIDATES:-}}"
if [ -z "$candidates" ]; then
  gw="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/llm-gateway.sh"
  candidates="$(AEON_LIST_CANDIDATES=1 GATEWAY=auto bash "$gw" 2>/dev/null || true)"
fi
# llm-gateway prints one line; collapse whitespace.
candidates="$(printf '%s' "$candidates" | tr '\n' ' ' | sed 's/[[:space:]]*$//')"

has_direct_auth=0
if [ -n "${CLAUDE_CODE_OAUTH_TOKEN:-}" ] || [ -n "${ANTHROPIC_API_KEY:-}" ]; then
  has_direct_auth=1
fi

# No provider secret at all: llm-gateway falls back to "direct", which then
# fails inside Claude Code. Skip instead of recording a hard failure.
if [ -z "$candidates" ] || [ "$candidates" = "direct" ]; then
  if [ "$has_direct_auth" -eq 1 ]; then
    echo "ok direct"
    exit 0
  fi
  echo "skip no-llm-credentials"
  exit 10
fi

# Any non-OpenRouter candidate can still serve the run. The cascade fails over
# if OpenRouter is present but unfunded.
other=0
only_openrouter=1
for cand in $candidates; do
  if [ "$cand" != "openrouter" ]; then
    only_openrouter=0
    if [ "$cand" = "direct" ]; then
      [ "$has_direct_auth" -eq 1 ] && other=1
    else
      other=1
    fi
  fi
done

if [ "$other" -eq 1 ] || [ "$only_openrouter" -eq 0 ]; then
  echo "ok cascade"
  exit 0
fi

if [ -z "${OPENROUTER_API_KEY:-}" ]; then
  echo "skip no-llm-credentials"
  exit 10
fi

# Probe account credits. A 402 here is the same "never purchased credits"
# condition the skill runs hit on 2026-10-14. Do not send a completion.
probe_credits() {
  local body code
  body="$(mktemp)"
  code="$(curl -sS -o "$body" -w '%{http_code}' --max-time 15 \
    -H "Authorization: Bearer ${OPENROUTER_API_KEY}" \
    -H "Accept: application/json" \
    "https://openrouter.ai/api/v1/credits" 2>/dev/null || true)"
  case "$code" in
    401|403)
      rm -f "$body"
      echo "skip openrouter-unauthorized"
      return 10
      ;;
    402)
      rm -f "$body"
      echo "skip openrouter-unfunded"
      return 10
      ;;
    200)
      # Remaining balance. Missing fields mean "unknown" → fail open.
      local remaining
      remaining="$(jq -r '
        if (.data.total_credits|type) == "number" and (.data.total_usage|type) == "number"
        then (.data.total_credits - .data.total_usage)
        else empty end
      ' "$body" 2>/dev/null || true)"
      rm -f "$body"
      if [ -n "$remaining" ] && awk -v r="$remaining" 'BEGIN { exit !(r <= 0) }'; then
        echo "skip openrouter-unfunded"
        return 10
      fi
      echo "ok openrouter"
      return 0
      ;;
    *)
      rm -f "$body"
      echo "ok openrouter-probe-inconclusive"
      return 0
      ;;
  esac
}

probe_credits
exit $?
