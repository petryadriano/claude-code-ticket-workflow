#!/usr/bin/env bash
# check-token.sh — verify the Git host token used for cloning + the MR skills.
#
# Reads ~/.claude/git-token locally and makes one cheap API call.
# Prints EXACTLY one status word to stdout (and nothing else), with a matching exit code so a
# caller can branch on either — every other pipe-delimited script in this set pairs a status word
# with a non-zero exit on failure; this one previously always exited 0, so a caller checking $?
# instead of parsing stdout would wrongly treat INVALID/MISSING as success:
#   OK       — token present and accepted by the Git host   (exit 0)
#   MISSING  — file absent or empty                         (exit 1)
#   INVALID  — token present but rejected (expired / wrong scope / revoked)  (exit 1)
#
# The token value is never printed, so it is safe to run as a tool call.

TOKEN_FILE="${HOME}/.claude/git-token"

if [ ! -s "$TOKEN_FILE" ]; then
  echo "MISSING"
  exit 1
fi

TOKEN=$(tr -d '\r\n' < "$TOKEN_FILE")
if [ -z "$TOKEN" ]; then
  echo "MISSING"
  exit 1
fi

if curl -sf -H "PRIVATE-TOKEN: $TOKEN" "https://git.example.com/api/v4/user" >/dev/null 2>&1; then
  echo "OK"
else
  echo "INVALID"
  exit 1
fi
