# Azure CLI obtains user tokens; curl sends REST requests and jq builds JSON.
set -euo pipefail
shopt -s inherit_errexit
for tool in az curl jq; do command -v "$tool" >/dev/null || {
  echo "ERROR: Install $tool." >&2
  exit 1
}; done
CONFIG=""
CHECK=false
NETWORK_MODE=${NETWORK_MODE:-}
while (($#)); do
  case "$1" in
    --config)
      CONFIG="${2:?Missing config path}"
      shift 2
      ;;
    --check-only)
      CHECK=true
      shift
      ;;
    --help)
      echo 'Usage: --config <file> [--check-only]'
      exit 0
      ;;
    *)
      echo "Usage: bash public-workspace-identity.sh --config <file> [--check-only]" >&2
      exit 1
      ;;
  esac
done
[[ -n "$CONFIG" ]] || {
  echo "ERROR: --config is required" >&2
  exit 1
}
source "$(dirname "${BASH_SOURCE[0]}")/shared.sh"
source "$(dirname "${BASH_SOURCE[0]}")/network.sh"
CONFIGURATION_JSON=$(cat "$CONFIG")
# Validate IDs, names and container selection before acquiring tokens or changing resources.
validate_configuration '["subscriptionId","resourceGroup","accountName","database","workspaceId","mirrorName","connectionName"]' '["subscriptionId","workspaceId","workspaceIdentityId","folderId"]' 'mirror.example.json'
SUBSCRIPTION_ID=$(get subscriptionId)
RESOURCE_GROUP=$(get resourceGroup)
ACCOUNT_NAME=$(get accountName)
DATABASE_NAME=$(get database)
WORKSPACE_ID=$(get workspaceId)
WORKSPACE_IDENTITY_ID=$(get workspaceIdentityId)
MIRROR_NAME=$(get mirrorName)
CONNECTION_NAME=$(get connectionName)
FOLDER_ID=$(get folderId)
BASE=$(get fabricApiBase)
init_rest
SCOPE="/subscriptions/$SUBSCRIPTION_ID/resourceGroups/$(encode "$RESOURCE_GROUP")/providers/Microsoft.DocumentDB/databaseAccounts/$ACCOUNT_NAME"
ACCOUNT_URL="$ARM$SCOPE?api-version=$VERSION"
arm() { echo "$ARM$SCOPE/$1?api-version=$VERSION"; }
WORKSPACE_URL="$BASE/workspaces/$WORKSPACE_ID"
SOURCE=$(api GET "$ACCOUNT_URL")
# Finish read-only source/workspace checks before irreversible backup or persistent RBAC changes.
jq -e '.properties.backupPolicy.type=="Periodic" or .properties.backupPolicy.type=="Continuous"' <<<"$SOURCE" >/dev/null || die "Cannot determine the account backup policy"
! jq -e '.properties.backupPolicy.migrationState.status=="Failed"' <<<"$SOURCE" >/dev/null || die "Continuous backup migration failed; resolve it before running this sample"
WORKSPACE=$(api GET "$WORKSPACE_URL")
jq -e '.kind=="GlobalDocumentDB" and (.properties.enableMultipleWriteLocations != true) and
  ([.properties.capabilities[]?.name | select(.=="EnableCassandra" or .=="EnableGremlin" or .=="EnableTable" or .=="EnableMongo")]|length==0)' \
  <<<"$SOURCE" >/dev/null || die "Only single-write-region Cosmos DATABASE_NAME for NoSQL is supported"
# Cosmos data roles need the workspace identity's object ID, not its application/client ID.
PRINCIPAL=$(jq -r '.workspaceIdentity.servicePrincipalId // ""' <<<"$WORKSPACE")
[[ -n "$PRINCIPAL" ]] || die "Workspace has no identity; ask a Fabric workspace admin to create one"
[[ -z "$WORKSPACE_IDENTITY_ID" || "${WORKSPACE_IDENTITY_ID,,}" == "${PRINCIPAL,,}" ]] || die "workspaceIdentityId must match servicePrincipalId, not App ID"
HUB=$(jq -r '.location // ""' <<<"$SOURCE")
CAPACITY=$(jq -r '.capacityRegion // ""' <<<"$WORKSPACE")
jq -e '.capacityId and .capacityRegion' <<<"$WORKSPACE" >/dev/null && [[ -n "$HUB" ]] || die "Cannot determine hub/capacity regions"
log "Cosmos hub: $HUB; Fabric capacity: $CAPACITY; workspace identity: $PRINCIPAL"
# Keep private networking separate; never open a firewall or switch credentials automatically.
if [[ -n "$NETWORK_MODE" ]]; then
  network_preflight
elif jq -e '(.properties.publicNetworkAccess // "Enabled")!="Enabled" or .properties.isVirtualNetworkFilterEnabled==true or (.properties.ipRules|length)>0' <<<"$SOURCE" >/dev/null; then
  H=${HUB,,}
  P=${CAPACITY,,}
  [[ "${H// /}" == "${P// /}" ]] || die "Private networking requires matching Cosmos hub and Fabric capacity regions"
  die "Private-network region check passed, but VNet gateways rejected WorkspaceIdentity (DMTS_InvalidCredentialTypeError). Use the separate private-network/OAuth2 sample. Networking was not changed."
fi
api GET "$(arm "sqlDatabases/$(encode "$DATABASE_NAME")")" >/dev/null
AVAILABLE=$(items "$(arm "sqlDatabases/$(encode "$DATABASE_NAME")/containers")")
jq -e --argjson c "$CONFIGURATION_JSON" '(($c.containers // []) - [.[].name])|length==0' <<<"$AVAILABLE" >/dev/null || die "One or more containers do not exist"
MIRRORS=$(items "$WORKSPACE_URL/mirroredDatabases")
jq -e --arg n "$MIRROR_NAME" 'all(.[]; (.displayName // ""|ascii_downcase)!=($n|ascii_downcase))' <<<"$MIRRORS" >/dev/null || die "Mirror already exists; choose a new mirrorName. Nothing was changed."
ENDPOINT=$(jq -r '.properties.documentEndpoint' <<<"$SOURCE")
# Reuse a named connection only when its source account and Workspace Identity type match.
CONNECTIONS=$(items "$BASE/connections")
MATCHES=$(jq --arg n "$CONNECTION_NAME" '[.[]|select((.displayName // ""|ascii_downcase)==($n|ascii_downcase))]' <<<"$CONNECTIONS")
[[ $(jq length <<<"$MATCHES") -le 1 ]] || die "Ambiguous connectionName"
CONNECTION=$(jq -c '.[0] // {}' <<<"$MATCHES")
if [[ $(jq length <<<"$MATCHES") == 1 ]]; then
  jq -e --arg e "$ENDPOINT" '
    .connectionDetails.type=="CosmosDB" and .connectivityType=="ShareableCloud" and .credentialDetails.credentialType=="WorkspaceIdentity" and
    ((.connectionDetails.path | if startswith("{") then fromjson.host else . end | rtrimstr("/")|ascii_downcase)==($e|rtrimstr("/")|ascii_downcase))
  ' <<<"$CONNECTION" >/dev/null || die "Existing connection has a different source or authentication type"
fi
# Reject incompatible same-named roles instead of overwriting existing permissions.
ROLES=$(items "$(arm sqlRoleDefinitions)")
ROLE_NAME=$(jq -er 'if has("mirroringRoleName") then .mirroringRoleName else "FabricMirroringRole" end | select(type=="string" and test("\\S"))' <<<"$CONFIGURATION_JSON") || die "mirroringRoleName must not be empty"
ROLE=$(jq -c --arg name "$ROLE_NAME" '[.[]|select(.properties.roleName==$name)]' <<<"$ROLES")
[[ $(jq length <<<"$ROLE") -le 1 ]] || die "Ambiguous FabricMirroringRole"
ACTIONS='["Microsoft.DocumentDB/databaseAccounts/readMetadata","Microsoft.DocumentDB/databaseAccounts/readAnalytics"]'
if [[ $(jq length <<<"$ROLE") == 1 ]]; then
  jq -e --argjson required "$ACTIONS" '($required - [.[0].properties.permissions[].dataActions[]])|length==0' <<<"$ROLE" >/dev/null || die "Existing FabricMirroringRole is missing required actions"
  jq -e --arg s "$SCOPE" '.[0].properties |
    all(.permissions[]; (.notDataActions // []|length)==0) and
    any(.assignableScopes[]; .=="/" or (ascii_downcase==($s|ascii_downcase)))' <<<"$ROLE" >/dev/null || die "Existing FabricMirroringRole has exclusions or incompatible assignableScopes"
fi
ASSIGNMENTS=$(items "$(arm sqlRoleAssignments)")
BACKUP=$(jq -r '.properties.backupPolicy.type' <<<"$SOURCE")
log "Continuous backup: $BACKUP; matching mirroring roles: $(jq length <<<"$ROLE")"
# All resource mutations are below this read-only boundary.
if $CHECK; then
  log 'CHECK ONLY: no changes made.'
  exit 0
fi
# Keep existing continuous retention and do not restart an ongoing migration.
if [[ "$BACKUP" != Continuous ]] && ! jq -e '.properties.backupPolicy.migrationState.status=="InProgress"' <<<"$SOURCE" >/dev/null; then
  log 'Enabling Continuous7Days. Migration cannot be reversed to periodic backup.'
  api PATCH "$ACCOUNT_URL" '{"properties":{"backupPolicy":{"type":"Continuous","continuousModeProperties":{"tier":"Continuous7Days"}}}}' >/dev/null
fi
READY=false
for ((i = 0; i < 180; i++)); do
  SOURCE=$(api GET "$ACCOUNT_URL")
  jq -e '.properties.provisioningState=="Failed" or .properties.provisioningState=="Canceled" or .properties.backupPolicy.migrationState.status=="Failed"' <<<"$SOURCE" >/dev/null && die "Account/backup update failed"
  if jq -e '.properties.backupPolicy.type=="Continuous" and .properties.backupPolicy.migrationState.status!="InProgress" and .properties.provisioningState=="Succeeded"' <<<"$SOURCE" >/dev/null; then
    READY=true
    break
  fi
  sleep 10
done
$READY || die "Continuous backup not ready after 30 minutes"
ROLE_ID=$(jq -r '.[0].id // ""' <<<"$ROLE")
if [[ -z "$ROLE_ID" ]]; then
  BODY=$(jq -cn --arg scope "$SCOPE" --argjson actions "$ACTIONS" --arg roleName "$ROLE_NAME" '{
    properties: {
      roleName: $roleName,
      type: "CustomRole",
      assignableScopes: [$scope],
      permissions: [{ dataActions: $actions }]
    }
  }')
  ROLE_ID=$(api PUT "$(arm "sqlRoleDefinitions/$(id)")" "$BODY" | jq -r .id)
fi
# Grant the tested data-plane roles to the workspace identity, not the signed-in user.
for ROLE_DEFINITION_ID in "$ROLE_ID" "$SCOPE/sqlRoleDefinitions/00000000-0000-0000-0000-000000000002"; do
  if ! jq -e --arg principal "$PRINCIPAL" --arg role "$ROLE_DEFINITION_ID" --arg scope "$SCOPE" '
    any(.[];
      (.properties.principalId | ascii_downcase) == ($principal | ascii_downcase) and
      (.properties.roleDefinitionId | ascii_downcase) == ($role | ascii_downcase) and
      (.properties.scope | ascii_downcase) == ($scope | ascii_downcase)
    )' <<<"$ASSIGNMENTS" >/dev/null; then
    BODY=$(jq -cn --arg principal "$PRINCIPAL" --arg role "$ROLE_DEFINITION_ID" --arg scope "$SCOPE" '{
      properties: {
        principalId: $principal,
        roleDefinitionId: $role,
        scope: $scope
      }
    }')
    api PUT "$(arm "sqlRoleAssignments/$(id)")" "$BODY" >/dev/null
  fi
done
log 'RBAC configured; new assignments can take minutes to propagate.'
if [[ -n "$NETWORK_MODE" ]]; then
  trap 'workspace_exit $?' EXIT
  network_apply
fi
# The user creates this resource; Fabric later reads Cosmos using WorkspaceIdentity.
if [[ $(jq length <<<"$MATCHES") == 0 ]]; then
  BODY=$(jq -cn --arg name "$CONNECTION_NAME" --arg endpoint "$ENDPOINT" '{
    connectivityType: "ShareableCloud",
    displayName: $name,
    connectionDetails: {
      type: "CosmosDB",
      creationMethod: "CosmosDB.Contents",
      parameters: [{
        dataType: "Text",
        name: "host",
        value: $endpoint
      }]
    },
    privacyLevel: "Organizational",
    allowUsageInUserControlledCode: true,
    credentialDetails: {
      singleSignOnType: "None",
      connectionEncryption: "NotEncrypted",
      skipTestConnection: false,
      credentials: { credentialType: "WorkspaceIdentity" }
    }
  }')
  CONNECTION=$(api POST "$BASE/connections" "$BODY")
fi
CONNECTION_ID=$(jq -r .id <<<"$CONNECTION")
log "Connection ID: $CONNECTION_ID (retained on later failure)"
BODY=$(build_mirror_body "$CONFIGURATION_JSON" "$CONNECTION_ID")
MIRROR_ID=$(api POST "$WORKSPACE_URL/mirroredDatabases" "$BODY" | jq -r .id)
log "Mirror ID: $MIRROR_ID (retained on startup failure)"
MIRROR_URL="$WORKSPACE_URL/mirroredDatabases/$MIRROR_ID"
start_and_monitor "$MIRROR_URL" "$MIRROR_ID" "$CONNECTION_ID"
if [[ "$NETWORK_MODE" == Firewall ]]; then
  network_restore_firewall
  api POST "$MIRROR_URL/stopMirroring" >/dev/null
  STOPPED=false
  for ((i=0;i<120;i++)); do
    STATE=$(api POST "$MIRROR_URL/getMirroringStatus" | jq -r .status)
    if [[ "$STATE" == Stopped ]]; then STOPPED=true; break; fi
    [[ "$STATE" != Failed ]] || die 'Mirror failed while stopping after firewall restoration'
    sleep 5
  done
  $STOPPED || die 'Mirror did not stop after firewall restoration'
  start_and_monitor "$MIRROR_URL" "$MIRROR_ID" "$CONNECTION_ID"
fi
