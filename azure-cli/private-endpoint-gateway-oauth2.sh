#!/usr/bin/env bash
set -euo pipefail
shopt -s inherit_errexit
for tool in az curl jq; do command -v "$tool" >/dev/null || {
  echo "ERROR: Install $tool." >&2
  exit 1
}; done
source "$(dirname "${BASH_SOURCE[0]}")/shared.sh"
CONFIG=""
STEP=""
CHECK=false
while (($#)); do
  case "$1" in
    --config)
      CONFIG="${2:?Missing config path}"
      shift 2
      ;;
    --step)
      STEP="${2:?Missing step}"
      shift 2
      ;;
    --check-only)
      CHECK=true
      shift
      ;;
    *) die "Usage: bash private-endpoint-gateway-oauth2.sh --config <file> --step gateway|mirror [--check-only]" ;;
  esac
done
[[ -n "$CONFIG" && ("$STEP" == gateway || "$STEP" == mirror) ]] || die "--config and --step gateway|mirror are required"
CONFIGURATION_JSON=$(cat "$CONFIG")
# Validate local input before reading or changing any Azure/Fabric resources.
validate_configuration '["subscriptionId","tenantId","resourceGroup","accountName","database","workspaceId","mirrorName","vnetResourceGroup","vnetName","subnetName","gatewayName"]' '["subscriptionId","tenantId","workspaceId","connectionId","folderId"]' 'private-network.example.json'
SUBSCRIPTION_ID=$(get subscriptionId)
RESOURCE_GROUP=$(get resourceGroup)
ACCOUNT_NAME=$(get accountName)
DATABASE_NAME=$(get database)
WORKSPACE_ID=$(get workspaceId)
TENANT=$(get tenantId)
MIRROR_NAME=$(get mirrorName)
FOLDER_ID=$(get folderId)
VNET_RESOURCE_GROUP=$(get vnetResourceGroup)
VNET_NAME=$(get vnetName)
SUBNET_NAME=$(get subnetName)
GATEWAY_NAME=$(get gatewayName)
CONNECTION_ID=$(get connectionId)
BASE=$(get fabricApiBase)
init_rest
SCOPE="/subscriptions/$SUBSCRIPTION_ID/resourceGroups/$(encode "$RESOURCE_GROUP")/providers/Microsoft.DocumentDB/databaseAccounts/$ACCOUNT_NAME"
ACCOUNT_URL="$ARM$SCOPE?api-version=$VERSION"
PROVIDER_URL="$ARM/subscriptions/$SUBSCRIPTION_ID/providers/Microsoft.PowerPlatform"
WORKSPACE_URL="$BASE/workspaces/$WORKSPACE_ID"
# Both steps inspect the existing account, workspace and VNet before any mutations.
SOURCE=$(api GET "$ACCOUNT_URL")
WORKSPACE=$(api GET "$WORKSPACE_URL")
NETWORK=$(api GET "$ARM/subscriptions/$SUBSCRIPTION_ID/resourceGroups/$(encode "$VNET_RESOURCE_GROUP")/providers/Microsoft.Network/virtualNetworks/$(encode "$VNET_NAME")?api-version=2024-05-01")
jq -e '.kind=="GlobalDocumentDB" and .properties.enableMultipleWriteLocations!=true and
  ([.properties.capabilities[]?.name|select(.=="EnableCassandra" or .=="EnableGremlin" or .=="EnableTable" or .=="EnableMongo")]|length==0)' \
  <<<"$SOURCE" >/dev/null || die "A single-write-region Cosmos DATABASE_NAME for NoSQL account is required"
jq -e '.properties.publicNetworkAccess=="Disabled"' <<<"$SOURCE" >/dev/null || die "This private-network sample requires publicNetworkAccess Disabled; it never changes that setting"
# This workflow requires continuous backup/data permissions prepared beforehand, unlike public setup.
jq -e '.properties.backupPolicy.type=="Continuous" and .properties.provisioningState=="Succeeded" and
  (.properties.backupPolicy.migrationState.status!="InProgress") and (.properties.backupPolicy.migrationState.status!="Failed")' \
  <<<"$SOURCE" >/dev/null || die "Enable continuous backup and wait for the account to be ready before using this sample"
# Compare the account hub, not a secondary Cosmos read replica, with capacity/VNet locations.
HUB=$(jq -r '.location // ""|ascii_downcase|gsub(" ";"")' <<<"$SOURCE")
CAPACITY=$(jq -r '.capacityRegion // ""|ascii_downcase|gsub(" ";"")' <<<"$WORKSPACE")
VNET_REGION=$(jq -r '.location // ""|ascii_downcase|gsub(" ";"")' <<<"$NETWORK")
CAPACITY_ID=$(jq -r '.capacityId // ""' <<<"$WORKSPACE")
[[ -n "$HUB" && -n "$CAPACITY_ID" && "$HUB" == "$CAPACITY" && "$HUB" == "$VNET_REGION" ]] || die "Cosmos hub, Fabric capacity, and gateway VNet must be in the same region"
jq -e --arg s "$SUBNET_NAME" 'any(.properties.subnets[]; (.name|ascii_downcase)==($s|ascii_downcase) and
  any(.properties.delegations[]?; .properties.serviceName=="Microsoft.PowerPlatform/vnetaccesslinks"))' \
  <<<"$NETWORK" >/dev/null || die "An existing subnet delegated to Microsoft.PowerPlatform/vnetaccesslinks is required"
DBURL="$ARM$SCOPE/sqlDatabases/$(encode "$DATABASE_NAME")"
api GET "$DBURL?api-version=$VERSION" >/dev/null
CONTAINERS=$(items "$DBURL/containers?api-version=$VERSION")
jq -e --argjson c "$CONFIGURATION_JSON" '(($c.containers // []) - [.[].name])|length==0' <<<"$CONTAINERS" >/dev/null || die "One or more selected containers do not exist"
# Bind a one-member gateway to the supplied delegated subnet and workspace capacity.
EXPECTED=$(jq -cn --argjson config "$CONFIGURATION_JSON" --arg capacityId "$CAPACITY_ID" '{
  type: "VirtualNetwork",
  displayName: $config.gatewayName,
  capacityId: $capacityId,
  inactivityMinutesBeforeSleep: 30,
  numberOfMemberGateways: 1,
  virtualNetworkAzureResource: {
    subscriptionId: $config.subscriptionId,
    resourceGroupName: $config.vnetResourceGroup,
    virtualNetworkName: $config.vnetName,
    subnetName: $config.subnetName
  }
}')
# Reuse only a matching type/capacity/subnet, not merely a matching display name.
GATEWAYS=$(items "$BASE/gateways")
MATCHES=$(jq --arg n "$GATEWAY_NAME" '[.[]|select((.displayName // ""|ascii_downcase)==($n|ascii_downcase))]' <<<"$GATEWAYS")
[[ $(jq length <<<"$MATCHES") -le 1 ]] || die "Ambiguous gatewayName"
GATEWAY=$(jq -c '.[0] // {}' <<<"$MATCHES")
GATEWAY_ID=$(jq -r '.id // ""' <<<"$GATEWAY")
if [[ -n "$GATEWAY_ID" ]]; then
  jq -e --argjson e "$EXPECTED" '. as $g | .type=="VirtualNetwork" and
    (.capacityId|ascii_downcase)==($e.capacityId|ascii_downcase) and
    all($e.virtualNetworkAzureResource|to_entries[]; . as $kv |
      ($g.virtualNetworkAzureResource[$kv.key]|ascii_downcase)==($kv.value|ascii_downcase))' \
    <<<"$GATEWAY" >/dev/null || die "Existing gateway has a different type, capacity, or VNet/subnet"
fi
# The all-zero subscription segment is part of Fabric's trusted-workspace resource ID.
TRUSTED="/tenants/$TENANT/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/Fabric/providers/Microsoft.Fabric/workspaces/$WORKSPACE_ID"
CONFIGURED=$(jq --arg t "$TRUSTED" '.properties|.networkAclBypass=="AzureServices" and
  any(.capabilities[]?; .name=="EnableFabricNetworkAclBypass") and
  any(.networkAclBypassResourceIds[]?; ascii_downcase==($t|ascii_downcase))' <<<"$SOURCE")
PROVIDER=$(api GET "$PROVIDER_URL?api-version=2021-04-01")
if [[ "$STEP" == gateway ]]; then
  log "Gateway: ${GATEWAY_ID:-will create}; trusted access configured: $CONFIGURED"
  if $CHECK; then
    log "CHECK ONLY: no changes made. OAuth2 connection creation remains manual."
    exit 0
  fi
  # PowerPlatform registration permits the service to link into the delegated subnet.
  if [[ $(jq -r .registrationState <<<"$PROVIDER") != Registered ]]; then
    api POST "$PROVIDER_URL/register?api-version=2021-04-01" >/dev/null
    READY=false
    for ((i = 0; i < 60; i++)); do
      PROVIDER=$(api GET "$PROVIDER_URL?api-version=2021-04-01")
      if [[ $(jq -r .registrationState <<<"$PROVIDER") == Registered ]]; then
        READY=true
        break
      fi
      sleep 5
    done
    $READY || die "PowerPlatform provider registration timed out"
  fi
  # Merge trusted workspaces/capabilities; public access, IP rules and endpoints are untouched.
  if [[ "$CONFIGURED" != true ]]; then
    BODY=$(jq -c --arg trustedWorkspace "$TRUSTED" '.properties | {
      properties: {
        capabilities: (
          (.capabilities // []) |
          if any(.[]; .name == "EnableFabricNetworkAclBypass") then
            .
          else
            . + [{ name: "EnableFabricNetworkAclBypass" }]
          end
        ),
        networkAclBypass: "AzureServices",
        networkAclBypassResourceIds: (
          (.networkAclBypassResourceIds // []) |
          if any(.[]; ascii_downcase == ($trustedWorkspace | ascii_downcase)) then
            .
          else
            . + [$trustedWorkspace]
          end
        )
      }
    }' <<<"$SOURCE")
    api PATCH "$ACCOUNT_URL" "$BODY" >/dev/null
    READY=false
    for ((i = 0; i < 180; i++)); do
      STATE=$(api GET "$ACCOUNT_URL" | jq -r .properties.provisioningState)
      if [[ "$STATE" == Succeeded ]]; then
        READY=true
        break
      fi
      [[ "$STATE" != Failed && "$STATE" != Canceled ]] || die "Trusted-access account update failed"
      sleep 10
    done
    $READY || die "Trusted-access update timed out"
  fi
  # Stop for interactive OAuth2 setup; creating the gateway does not create its connection.
  if [[ -z "$GATEWAY_ID" ]]; then
    GATEWAY=$(api POST "$BASE/gateways" "$EXPECTED")
    GATEWAY_ID=$(jq -er '.id|select(type=="string" and length>0)' <<<"$GATEWAY")
  fi
  log "Gateway ID: $GATEWAY_ID (retained)."
  log "MANUAL STEP: In Fabric create an Azure Cosmos DB v2 connection on gateway '$GATEWAY_NAME' using OAuth 2.0 and endpoint $(jq -r .properties.documentEndpoint <<<"$SOURCE"). Test/save it, set connectionId, then run --step mirror."
  exit 0
fi
# The mirror step consumes prepared infrastructure and never repairs networking.
[[ "$CONFIGURED" == true && -n "$GATEWAY_ID" && $(jq -r .registrationState <<<"$PROVIDER") == Registered ]] || die "Run --step gateway first to prepare trusted access and the gateway"
[[ -n "$CONNECTION_ID" ]] || die "Create the OAuth2 connection manually in Fabric and set connectionId first"
# Reject a pasted ID unless OAuth2 authentication, gateway and source endpoint all match.
CONNECTION=$(api GET "$BASE/connections/$CONNECTION_ID")
ENDPOINT=$(jq -r .properties.documentEndpoint <<<"$SOURCE")
jq -e --arg g "$GATEWAY_ID" --arg e "$ENDPOINT" '.connectivityType=="VirtualNetworkGateway" and
  (.gatewayId|ascii_downcase)==($g|ascii_downcase) and .credentialDetails.credentialType=="OAuth2" and
  .connectionDetails.type=="CosmosDB" and ((.connectionDetails.path|
    if startswith("{") then fromjson.host else . end | rtrimstr("/")|ascii_downcase)==($e|rtrimstr("/")|ascii_downcase))' \
  <<<"$CONNECTION" >/dev/null || die "Connection must be OAuth2 / CosmosDB on this gateway and source account"
MIRRORS=$(items "$WORKSPACE_URL/mirroredDatabases")
jq -e --arg n "$MIRROR_NAME" 'all(.[]; (.displayName // ""|ascii_downcase)!=($n|ascii_downcase))' <<<"$MIRRORS" >/dev/null || die "Mirror already exists; choose a new mirrorName. Nothing was changed."
if $CHECK; then
  log "CHECK ONLY: gateway, trusted access and OAuth2 connection validated; no changes made."
  exit 0
fi
BODY=$(build_mirror_body "$CONFIGURATION_JSON" "$CONNECTION_ID")
MIRROR_ID=$(api POST "$WORKSPACE_URL/mirroredDatabases" "$BODY" | jq -er '.id|select(type=="string" and length>0)')
log "Mirror ID: $MIRROR_ID (retained on later failure)"
URL="$WORKSPACE_URL/mirroredDatabases/$MIRROR_ID"
start_and_monitor "$URL" "$MIRROR_ID"
