#!/bin/zsh

set -euo pipefail

fv_app="/Applications/DictateOn Debug.app"
fv_log_dir="${HOME}/Desktop/DictateOn Debug Logs"

if [[ ! -d "${fv_app}" ]]; then
    echo "DictateOn Debug is not installed."
    echo "Drag DictateOn Debug.app from the DMG into Applications, then run this helper again."
    read -r "?Press Return to close."
    exit 1
fi

if pgrep -f '/Applications/DictateOn Debug.app/Contents/MacOS/DictateOn Debug' >/dev/null 2>&1; then
    echo "DictateOn Debug is already running."
    echo "Quit it normally, then run this helper again so diagnostics are enabled at launch."
    read -r "?Press Return to close."
    exit 1
fi

mkdir -p "${fv_log_dir}"

open \
    --env DICTATEON_AUDIO_TOPOLOGY_DIAGNOSTICS=1 \
    --env "DICTATEON_AUDIO_TOPOLOGY_TRACE_DIRECTORY=${fv_log_dir}" \
    --env DICTATEON_AUDIO_TOPOLOGY_STALL_SECONDS=2 \
    -a "${fv_app}"

echo "DictateOn Debug started with diagnostics enabled."
echo "Logs will be written to: ${fv_log_dir}"
echo
echo "Reproduce the issue. If the app freezes, leave it running and use Collect DictateOn Logs.command."
read -r "?Press Return to close."
