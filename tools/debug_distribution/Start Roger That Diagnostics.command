#!/bin/zsh

set -euo pipefail

fv_app="/Applications/Roger That Debug.app"
fv_log_dir="${HOME}/Desktop/Roger That Debug Logs"

if [[ ! -d "${fv_app}" ]]; then
    echo "Roger That Debug is not installed."
    echo "Drag Roger That Debug.app from the DMG into Applications, then run this helper again."
    read -r "?Press Return to close."
    exit 1
fi

if pgrep -f '/Applications/Roger That Debug.app/Contents/MacOS/Roger That Debug' >/dev/null 2>&1; then
    echo "Roger That Debug is already running."
    echo "Quit it normally, then run this helper again so diagnostics are enabled at launch."
    read -r "?Press Return to close."
    exit 1
fi

mkdir -p "${fv_log_dir}"

open \
    --env ROGERTHAT_AUDIO_TOPOLOGY_DIAGNOSTICS=1 \
    --env "ROGERTHAT_AUDIO_TOPOLOGY_TRACE_DIRECTORY=${fv_log_dir}" \
    --env ROGERTHAT_AUDIO_TOPOLOGY_STALL_SECONDS=2 \
    -a "${fv_app}"

echo "Roger That Debug started with diagnostics enabled."
echo "Logs will be written to: ${fv_log_dir}"
echo
echo "Reproduce the issue. If the app freezes, leave it running and use Collect Roger That Logs.command."
read -r "?Press Return to close."
