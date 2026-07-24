#!/usr/bin/env bash
# ensure-ffmpeg.sh — make ffmpeg present on this machine so understand-ticket can extract and Read
# frames from video attachments (screen-recording repro videos are common on Defect tickets).
# Called by /setup Step 0c. This is a NICE-TO-HAVE, not a hard requirement: understand-ticket's
# Step 3d degrades gracefully (gap + criticality evaluation) when ffmpeg is absent, so this script
# never blocks provisioning — only reports status.
#
# WHY A SCRIPT: /setup only ever runs `bash <script>` (pre-approved via Bash(bash *)); a package
# install is not something the Bash tool should improvise per-OS inline every time.
#
# Windows note: winget's PATH update only takes effect in a NEW shell. The /setup session itself
# won't see `ffmpeg` on PATH right after this runs — that's expected and fine, because ticket work
# always happens in a separately-launched workspace session (a fresh process) per /setup's own
# hand-off instruction.
#
# Progress (human) -> stderr, ":: " prefixed (so /setup can stream it live).
# Result (machine) -> stdout; the final line is exactly one of:
#   FFMPEG|present            - already on PATH, nothing to do
#   FFMPEG|installed|<mgr>    - freshly installed via <mgr> (winget/brew/apt-get)
#   FFMPEG|failed|<reason>    - install attempted but failed; caller falls back to manual
#   FFMPEG|nomanager          - no supported package manager found; caller falls back to manual

if command -v ffmpeg >/dev/null 2>&1; then
  echo "FFMPEG|present"
  exit 0
fi

if command -v winget >/dev/null 2>&1; then
  printf ':: installing ffmpeg via winget …\n' >&2
  if winget install --id Gyan.FFmpeg -e --source winget \
      --accept-package-agreements --accept-source-agreements >&2; then
    printf ':: ffmpeg installed (a NEW shell/session is needed to see it on PATH)\n' >&2
    echo "FFMPEG|installed|winget"
  else
    echo "FFMPEG|failed|winget install returned nonzero"
  fi
  exit 0
fi

if command -v brew >/dev/null 2>&1; then
  printf ':: installing ffmpeg via brew …\n' >&2
  if brew install ffmpeg >&2; then
    echo "FFMPEG|installed|brew"
  else
    echo "FFMPEG|failed|brew install returned nonzero"
  fi
  exit 0
fi

if command -v apt-get >/dev/null 2>&1; then
  printf ':: installing ffmpeg via apt-get …\n' >&2
  if sudo -n apt-get install -y ffmpeg >&2 2>/dev/null; then
    echo "FFMPEG|installed|apt-get"
  else
    echo "FFMPEG|failed|apt-get needs interactive sudo — install manually"
  fi
  exit 0
fi

echo "FFMPEG|nomanager"
