#!/bin/zsh

set -u

fv_log_dir="${HOME}/Desktop/DictateOn Debug Logs"
fv_timestamp="$(date '+%Y%m%d-%H%M%S')"
fv_collection="${fv_log_dir}/collection-${fv_timestamp}"
fv_zip="${fv_log_dir}/DictateOn-Diagnostics-${fv_timestamp}.zip"

mkdir -p "${fv_collection}"

find "${fv_log_dir}" -maxdepth 1 -type f \
    \( -name 'dictateon-audio-topology-*.jsonl' -o \
       -name 'dictateon-audio-topology-*.stall' -o \
       -name 'dictateon-audio-topology-stall-*.jsonl' \) \
    -exec cp -p {} "${fv_collection}/" \;

fv_pid="$(pgrep -f '/Applications/DictateOn Debug.app/Contents/MacOS/DictateOn Debug' | head -1)"
if [[ -n "${fv_pid}" ]]; then
    sample "${fv_pid}" 8 -file "${fv_collection}/DictateOn-process-sample.txt" >/dev/null 2>&1 || true
    ps -p "${fv_pid}" -o pid,ppid,%cpu,%mem,state,lstart,command > "${fv_collection}/DictateOn-process-state.txt" 2>&1 || true
else
    echo "DictateOn Debug was not running when logs were collected." > "${fv_collection}/DictateOn-process-state.txt"
fi

log show --last 20m --style compact \
    --predicate 'process == "DictateOn Debug"' \
    > "${fv_collection}/DictateOn-system-log.txt" 2>&1 || true

system_profiler SPAudioDataType \
    > "${fv_collection}/macOS-audio-devices.txt" 2>&1 || true

sw_vers > "${fv_collection}/macOS-version.txt" 2>&1 || true

ditto -c -k --sequesterRsrc --keepParent "${fv_collection}" "${fv_zip}"

echo "Diagnostic bundle created:"
echo "${fv_zip}"
echo
echo "No audio or transcript files are intentionally included."
echo "Review the ZIP before sharing because application and system logs can still contain private metadata."
open -R "${fv_zip}"
read -r "?Press Return to close."
