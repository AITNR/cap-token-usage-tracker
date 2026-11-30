#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
INSTALL_ARTIFACT=${1:-"$ROOT_DIR/cap-token-usage-tracker.so"}

for command in file readelf objdump nm grep awk sort; do
  command -v "$command" >/dev/null || {
    printf 'Required command not found: %s\n' "$command" >&2
    exit 1
  }
done

[[ -f "$INSTALL_ARTIFACT" ]] || {
  printf 'Artifact not found: %s\n' "$INSTALL_ARTIFACT" >&2
  exit 1
}

file "$INSTALL_ARTIFACT" | grep -Eq 'ELF 64-bit.*x86-64' || {
  printf 'Unexpected artifact format; expected an x86-64 ELF64 shared object.\n' >&2
  file "$INSTALL_ARTIFACT" >&2
  exit 1
}
readelf -h "$INSTALL_ARTIFACT" | grep -Eq 'Class:[[:space:]]+ELF64' || {
  printf 'Expected an ELF64 artifact.\n' >&2
  exit 1
}
readelf -h "$INSTALL_ARTIFACT" | grep -Eq 'Type:[[:space:]]+DYN' || {
  printf 'Expected a shared object (ET_DYN).\n' >&2
  exit 1
}
readelf -h "$INSTALL_ARTIFACT" | grep -Eq 'Machine:[[:space:]]+Advanced Micro Devices X86-64' || {
  printf 'Expected an x86-64 machine type.\n' >&2
  exit 1
}

for symbol in cliproxy_plugin_init cliproxyPluginCall cliproxyPluginFree cliproxyPluginShutdown; do
  nm -D --defined-only "$INSTALL_ARTIFACT" | grep -Eq "[[:space:]]${symbol}$" || {
    printf 'Required exported symbol missing: %s\n' "$symbol" >&2
    exit 1
  }
done

# The cgo runtime's C functions run during dlopen, before Go's CPU feature
# detection. They must not contain VEX/EVEX (AVX/AVX-512) instructions, even
# though the Go parts of the library are compiled with GOAMD64=v1.
cgo_symbols=$(
  readelf --wide --syms "$INSTALL_ARTIFACT" |
    awk '$4 == "FUNC" && $7 != "UND" && ($8 ~ /^x_cgo_/ || $8 == "fatalf") {
      print $2, $3, $8
    }' |
    sort -u
)

for symbol in x_cgo_sigaction x_cgo_getstackbound x_cgo_thread_start fatalf; do
  printf '%s\n' "$cgo_symbols" | awk '{print $3}' | grep -Fxq "$symbol" || {
    printf 'Expected cgo runtime symbol not found: %s\n' "$symbol" >&2
    exit 1
  }
done

vex_pattern='^[[:space:]]*[0-9a-f]+:[[:space:]]+(c4|c5|62)([[:space:]]|$)'
failed=0
while read -r value size name; do
  [[ -n "$value" && -n "$size" ]] || continue
  start=$((16#$value))
  stop=$((start + 10#$size))
  (( stop > start )) || continue

  disassembly=$(
    objdump -d \
      --start-address="$(printf '0x%x' "$start")" \
      --stop-address="$(printf '0x%x' "$stop")" \
      "$INSTALL_ARTIFACT"
  )
  vex_lines=$(printf '%s\n' "$disassembly" | grep -E "$vex_pattern" || true)
  if [[ -n "$vex_lines" ]]; then
    printf 'VEX/EVEX instruction found in cgo runtime function %s (0x%x-0x%x):\n' \
      "$name" "$start" "$stop" >&2
    printf '%s\n' "$vex_lines" >&2
    failed=1
  fi
done <<< "$cgo_symbols"

if (( failed )); then
  printf '%s will not load on CPUs without AVX.\n' "$INSTALL_ARTIFACT" >&2
  exit 1
fi

printf 'Verified baseline x86-64 cgo runtime instructions in %s\n' "$INSTALL_ARTIFACT"
