#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../azure-cli/shared.sh"

ARM=https://management.azure.com
BASE=https://api.fabric.microsoft.com/v1
ARM_TOKEN=unused-test-token
FABRIC_TOKEN=unused-test-token
TMP=$(mktemp -d)
trap 'rm -f "$TMP/body" "$TMP/headers" "$TMP/request"; rmdir "$TMP"' EXIT

# Simulate an endpoint that rejects bodyless POSTs without an explicit length.
curl() {
  local method='' output='' headers='' data='' length=''
  while (($#)); do
    case "$1" in
      -X) method=$2; shift 2 ;;
      -o) output=$2; shift 2 ;;
      -D) headers=$2; shift 2 ;;
      --data-binary) data=$2; shift 2 ;;
      -H)
        if [[ "$2" == Content-Length:* ]]; then length=$2; fi
        shift 2
        ;;
      *) shift ;;
    esac
  done
  printf '{}' >"$output"
  : >"$headers"
  if [[ "$method" == POST && -z "$data" && "$length" != 'Content-Length: 0' ]]; then
    printf '411'
    return
  fi
  if [[ -n "$data" ]]; then
    [[ -z "$length" ]] || { echo 'JSON body must not be forced to zero length' >&2; return 1; }
    [[ "$(cat "${data#@}")" == '{"name":"example"}' ]] || return 1
  elif [[ "$method" == GET ]]; then
    [[ -z "$length" ]] || { echo 'GET must not acquire a POST length header' >&2; return 1; }
  fi
  printf '200'
}

for action in startMirroring getMirroringStatus getTablesMirroringStatus; do
  [[ "$(api POST "$BASE/workspaces/example/mirroredDatabases/example/$action")" == '{}' ]]
done
[[ "$(api POST "$BASE/connections" '{"name":"example"}')" == '{}' ]]
[[ "$(api GET "$BASE/workspaces")" == '{}' ]]
echo 'Bash transport contracts passed.'
