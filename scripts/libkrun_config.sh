#!/usr/bin/env bash
# Source from build and validation scripts, including direct runs outside mise.
libkrun_setting() {
  python3 - "$1" "$(dirname "${BASH_SOURCE[0]}")/../mise.toml" <<'PYTHON'
import sys
import tomllib

with open(sys.argv[2], 'rb') as stream:
    print(tomllib.load(stream)['vars']['LIBKRUN_' + sys.argv[1]])
PYTHON
}

libkrun_source_status() {
  git -C "$1" status --porcelain=v1 --untracked-files=all -- . ':(exclude).checkout-*'
}

verify_libkrun_hash() {
  local file="$1" provenance="$2" key="$3" recorded actual
  recorded="$(awk -F= -v key="$key" '$1 == key {print $2}' "$provenance")" || return 1
  actual="$(shasum -a 256 "$file" | awk '{print $1}')" || return 1
  [[ -n "$recorded" && "$actual" == "$recorded" ]] || {
    echo "$file does not match $key in $provenance" >&2
    return 1
  }
}
