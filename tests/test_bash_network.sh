#!/usr/bin/env bash
set -euo pipefail
shopt -s inherit_errexit
source "$(dirname "${BASH_SOURCE[0]}")/../azure-cli/shared.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../azure-cli/network.sh"

ROOT=$(mktemp -d)
trap 'rm -f "$ROOT/account" "$ROOT/calls" "$ROOT/state.local.json" "$ROOT/secured.local.json" "$ROOT/must-not-exist"; rmdir "$ROOT"' EXIT
NETWORK_MODE=Firewall
NETWORK_STATE_FILE="$ROOT/state.local.json"
ACCOUNT_URL=https://management.azure.com/test-account
NETWORK_ORIGINAL='{"publicNetworkAccess":"Disabled","ipRules":[{"ipAddressOrRange":"203.0.113.1"}],"virtualNetworkRules":[],"isVirtualNetworkFilterEnabled":false}'
NETWORK_TEMPORARY='{"publicNetworkAccess":"Enabled","ipRules":[{"ipAddressOrRange":"20.0.0.0/24"}],"virtualNetworkRules":[],"isVirtualNetworkFilterEnabled":false}'
NETWORK_STATE='{"status":"preflight"}'
NETWORK_TRUSTED='/tenants/test/workspaces/test'
jq -cn --argjson p "$NETWORK_ORIGINAL" '{properties:($p+{provisioningState:"Succeeded",capabilities:[],networkAclBypass:"None",networkAclBypassResourceIds:[]})}' >"$ROOT/account"
: >"$ROOT/calls"
sleep() { :; }
api() {
  local method=$1 url=$2 data=${3:-}
  printf '%s\n' "$method" >>"$ROOT/calls"
  [[ "$url" == "$ACCOUNT_URL" ]] || die 'Unexpected resource'
  if [[ "$method" == PATCH ]]; then
    local updated
    updated=$(jq -c --argjson body "$data" '.properties += $body.properties' "$ROOT/account")
    printf '%s\n' "$updated" >"$ROOT/account"
  elif [[ "$method" != GET ]]; then die 'Unexpected method'; fi
  cat "$ROOT/account"
}
network_apply
[[ $(jq -r .properties.publicNetworkAccess "$ROOT/account") == Enabled ]]
network_finish 1
[[ $(jq -r .properties.publicNetworkAccess "$ROOT/account") == Disabled ]]
[[ $(jq -r '.properties.ipRules[0].ipAddressOrRange' "$ROOT/account") == 203.0.113.1 ]]
[[ $(jq -r .properties.networkAclBypass "$ROOT/account") == AzureServices ]]
[[ $(jq -r .status "$NETWORK_STATE_FILE") == failed-firewall-restored ]]

(
  NSP_TAGS='["DataFactory.WestCentralUS","PowerQueryOnline","PowerBI.WestCentralUS"]'
  rules=$(jq -c '[.[] | {properties:{direction:"Inbound",serviceTags:[.]}}]' <<<"$NSP_TAGS")
  nsp_rules_match "$rules"
  broad=$(jq -c '.[0].properties.addressPrefixes=["0.0.0.0/0"]' <<<"$rules")
  if nsp_rules_match "$broad"; then die 'Overbroad NSP policy was accepted'; fi
  partial=$(jq -c '.[1:]' <<<"$rules")
  if nsp_rules_match "$partial"; then die 'Incomplete Fabric NSP policy was accepted'; fi
)

(
  NETWORK_MODE=Secured
  ARM=https://management.azure.com
  HUB='West Central US'; CAPACITY=$HUB
  SCOPE='/subscriptions/test/resourceGroups/test/providers/Microsoft.DocumentDB/databaseAccounts/test'
  WORKSPACE_ID=11111111-1111-1111-1111-111111111111
  CONFIGURATION_JSON=$(jq -cn --arg tenant "$WORKSPACE_ID" --arg path "$ROOT/secured.local.json" '{tenantId:$tenant,networkStateFile:$path}')
  trusted="/tenants/$WORKSPACE_ID/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/Fabric/providers/Microsoft.Fabric/workspaces/$WORKSPACE_ID"
  SOURCE=$(jq -c --arg trusted "$trusted" '.properties += {
    publicNetworkAccess:"SecuredByPerimeter",disableLocalAuth:true,
    networkAclBypassResourceIds:[$trusted],
    privateEndpointConnections:[{properties:{privateLinkServiceConnectionState:{status:"Approved"}}}]
  }' "$ROOT/account")
  original=$SOURCE
  CONFIGURATIONS='[]'
  items() { printf '%s\n' "$CONFIGURATIONS"; }
  api() { die "Secured no-association attempted a resource change"; }
  network_preflight
  [[ ! -e "$ROOT/secured.local.json" ]]
  network_apply
  network_finish 0
  [[ "$SOURCE" == "$original" && $(jq -r .status "$ROOT/secured.local.json") == completed-network-unchanged ]]
  rm -f "$ROOT/secured.local.json"
  CONFIGURATIONS='[{"properties":{"resourceAssociation":{"accessMode":"Learning"}}}]'
  set +e
  (set -e; network_preflight) >/dev/null 2>&1
  status=$?
  set -e
  [[ "$status" != 0 && ! -e "$ROOT/secured.local.json" ]]
)

# Cleanup must stop on failure rather than continue as though rollback succeeded.
set +e
(set -e; network_finish() { false; echo bad >"$ROOT/must-not-exist"; }; cleanup_rest() { :; }; workspace_exit 1)
status=$?
set -e
[[ "$status" != 0 && ! -e "$ROOT/must-not-exist" ]]
echo 'Bash network lifecycle contracts passed.'
