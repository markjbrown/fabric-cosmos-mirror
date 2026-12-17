# Shared lifecycle for the fixed, independently runnable network scenarios.
NETWORK_STARTED=false
NETWORK_CHANGED=false
NETWORK_RESTORED=false
NETWORK_CREATED_ASSOCIATION=false

network_fields_match() {
  jq -e --argjson expected "$2" '
    def canonical: if type=="array" then map(canonical)|sort elif type=="object" then with_entries(.value |= canonical) else . end;
    . as $p | $expected | to_entries | all(.[]; ($p[.key]|canonical)==(.value|canonical))
  ' <<<"$1" >/dev/null
}

network_wait_account() {
  local expected=$1 properties status i
  for ((i=0;i<180;i++)); do
    properties=$(api GET "$ACCOUNT_URL" | jq -c .properties)
    status=$(jq -r .provisioningState <<<"$properties")
    [[ "$status" != Failed && "$status" != Canceled ]] || die "Account network update failed"
    if [[ "$status" == Succeeded ]] && network_fields_match "$properties" "$expected"; then return; fi
    sleep 10
  done
  die "Account network settings did not converge; inspect saved network state"
}

network_write_state() {
  local initial=${1:-false} path="$NETWORK_STATE_FILE.tmp.local.json"
  if $initial; then path=$NETWORK_STATE_FILE; fi
  (set -o noclobber; printf '%s\n' "$NETWORK_STATE" >"$path") || die "Cannot exclusively write network recovery state: $path"
  if $initial; then
    NETWORK_STARTED=true
    log "Network recovery state: $NETWORK_STATE_FILE"
  else
    mv -f "$path" "$NETWORK_STATE_FILE"
  fi
}

network_status() {
  NETWORK_STATE=$(jq -c --arg status "$1" '.status=$status' <<<"$NETWORK_STATE")
  network_write_state
}

nsp_rules_match() {
  jq -e --argjson tags "${NSP_TAGS:-[]}" '
    if ($tags|length)==0 then length==0 else
      length==($tags|length) and
      all(.[]; (.properties // .) |
        .direction=="Inbound" and (.serviceTags // []|length)==1 and
        ([.addressPrefixes,.subscriptions,.fullyQualifiedDomainNames,.networkSecurityPerimeters,.emailAddresses,.phoneNumbers] | all(.[]; (. // []|length)==0))) and
      ([.[] | (.properties // .).serviceTags[] | ascii_downcase] | sort)==($tags | map(ascii_downcase) | sort)
    end' <<<"$1" >/dev/null
}

nsp_matches() {
  jq -e --arg nsp "$NSP_ID" --arg profile "$NSP_PROFILE" --arg mode "$NETWORK_MODE" '
    length==1 and (.[0].properties |
      .provisioningState=="Succeeded" and
      (.networkSecurityPerimeter.id|ascii_downcase)==($nsp|ascii_downcase) and
      (.profile.name|ascii_downcase)==($profile|ascii_downcase) and
      .resourceAssociation.accessMode==$mode)
  ' <<<"$1" >/dev/null &&
    nsp_rules_match "$(jq -c '.[0].properties.profile.accessRules // []' <<<"$1")"
}

network_preflight() {
  local h=${HUB,,} c=${CAPACITY,,} configurations group nsp profile name tags service addresses prefixes='[]'
  local selected=false private_endpoint=false trusted public_access=Disabled
  NETWORK_FABRIC_ACCESS=''
  NSP_TAGS='[]'
  case "$NETWORK_MODE" in
    Selected) selected=true ;;
    SelectedLearning) selected=true; NETWORK_MODE=Learning ;;
    SelectedEnforced) selected=true; NETWORK_MODE=Enforced ;;
    PrivateLearning) private_endpoint=true; NETWORK_MODE=Learning ;;
    Secured) private_endpoint=true; public_access=SecuredByPerimeter ;;
    PrivateEnforcedTags) private_endpoint=true; NETWORK_MODE=Enforced; NETWORK_FABRIC_ACCESS=Disabled ;;
    SecuredLearningTags) private_endpoint=true; public_access=SecuredByPerimeter; NETWORK_MODE=Learning; NETWORK_FABRIC_ACCESS=$public_access ;;
    SecuredEnforcedTags) private_endpoint=true; public_access=SecuredByPerimeter; NETWORK_MODE=Enforced; NETWORK_FABRIC_ACCESS=$public_access ;;
  esac
  [[ "${h// /}" == "${c// /}" ]] || die "These network scenarios require matching Cosmos hub and Fabric capacity regions"
  jq -e '.properties.disableLocalAuth==true' <<<"$SOURCE" >/dev/null || die "Disable account-key authentication before using this network scenario"
  NETWORK_STATE_FILE=$(get networkStateFile)
  [[ "$NETWORK_STATE_FILE" == *.local.json && ! -e "$NETWORK_STATE_FILE" && -d "$(dirname "$NETWORK_STATE_FILE")" ]] || die "networkStateFile must be a new *.local.json file in an existing directory"
  NETWORK_STATE=$(jq -cn --arg id "$SCOPE" '{accountId:$id,status:"preflight",networkBefore:{}}')
  NETWORK_CONFIG_URL="$ARM$SCOPE/networkSecurityPerimeterConfigurations?api-version=2025-05-01-preview"
  configurations=$(items "$NETWORK_CONFIG_URL")
  if $selected; then
    jq -e '.properties | .publicNetworkAccess=="Enabled" and .isVirtualNetworkFilterEnabled==true and
      (.virtualNetworkRules // []|length)>0 and (.ipRules // []|length)>0 and
      (.privateEndpointConnections // []|length)==0' <<<"$SOURCE" >/dev/null || die "Selected networks requires VNet rules, scoped IP rules, and no private endpoint"
  fi
  if $private_endpoint; then
    jq -e --arg access "$public_access" '.properties.publicNetworkAccess==$access and
      any(.properties.privateEndpointConnections[]?; .properties.privateLinkServiceConnectionState.status=="Approved")' <<<"$SOURCE" >/dev/null || die "This scenario requires public access $public_access with an approved private endpoint"
  fi
  if $selected || $private_endpoint; then
    jq -e '.tenantId|type=="string" and test("^[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$")' <<<"$CONFIGURATION_JSON" >/dev/null || die "tenantId must be a GUID"
    trusted="/tenants/$(get tenantId)/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/Fabric/providers/Microsoft.Fabric/workspaces/$WORKSPACE_ID"
    jq -e --arg trusted "$trusted" '.properties | .networkAclBypass=="AzureServices" and
      any(.networkAclBypassResourceIds[]?; ascii_downcase==($trusted|ascii_downcase)) and
      any(.capabilities[]?; .name=="EnableFabricNetworkAclBypass")' <<<"$SOURCE" >/dev/null || die "Configure Fabric trusted-workspace access on the account first"
    if [[ "$NETWORK_MODE" == Selected || "$NETWORK_MODE" == Secured ]]; then
      [[ $(jq length <<<"$configurations") == 0 ]] || die "This prepared-network scenario requires no NSP association"
      NETWORK_STATE=$(jq -c --arg mode "$NETWORK_MODE" '.scenario=(if $mode=="Secured" then "secured-no-association" else "selected-networks" end)' <<<"$NETWORK_STATE")
      return
    fi
  fi
  if [[ "$NETWORK_MODE" != Firewall ]]; then
    [[ "$NETWORK_MODE" == Learning || "$NETWORK_MODE" == Enforced ]] || die "Invalid NSP mode"
    if ! $selected && ! $private_endpoint; then
      jq -e '(.properties.publicNetworkAccess // "Enabled")=="Enabled" and .properties.isVirtualNetworkFilterEnabled!=true and (.properties.ipRules // []|length)==0' <<<"$SOURCE" >/dev/null || die "This NSP scenario requires Public access: All networks"
    fi
    if [[ -n "$NETWORK_FABRIC_ACCESS" ]]; then
      tags=$(items "$ARM/subscriptions/$SUBSCRIPTION_ID/providers/Microsoft.Network/locations/${h// /}/nspServiceTags?api-version=2025-01-01")
      for service in "DataFactory.${h// /}" PowerQueryOnline "PowerBI.${h// /}"; do
        name=$(jq -er --arg requested "$service" '[.[].serviceTags[] | select(ascii_downcase==($requested|ascii_downcase))] | if length==1 then .[0] else error("Required NSP service tag is unavailable: "+$requested) end' <<<"$tags")
        NSP_TAGS=$(jq -c --arg tag "$name" '.+[$tag]' <<<"$NSP_TAGS")
      done
    fi
    for name in nspResourceGroup nspName nspProfileName; do
      jq -e --arg key "$name" '.[$key] | type=="string" and test("\\S")' <<<"$CONFIGURATION_JSON" >/dev/null || die "$name must not be empty"
    done
    group="/subscriptions/$SUBSCRIPTION_ID/resourceGroups/$(encode "$(get nspResourceGroup)")"
    api GET "$ARM$group?api-version=2021-04-01" >/dev/null
    NSP_ID="$group/providers/Microsoft.Network/networkSecurityPerimeters/$(encode "$(get nspName)")"
    NSP_PROFILE=$(get nspProfileName)
    NSP_PROFILE_ID="$NSP_ID/profiles/$(encode "$NSP_PROFILE")"
    NSP_URL="$ARM$NSP_ID?api-version=2025-01-01"
    NSP_PROFILE_URL="$ARM$NSP_PROFILE_ID?api-version=2025-01-01"
    nsp=$(api GET "$NSP_URL" '' optional)
    NSP_EXISTS=false; NSP_PROFILE_EXISTS=false
    if [[ "$nsp" != null ]]; then
      NSP_EXISTS=true
      jq -e --arg hub "$HUB" '(.location|ascii_downcase|gsub(" ";""))==($hub|ascii_downcase|gsub(" ";""))' <<<"$nsp" >/dev/null || die "Existing NSP is in a different region"
      profile=$(api GET "$NSP_PROFILE_URL" '' optional)
      if [[ "$profile" != null ]]; then
        NSP_PROFILE_EXISTS=true
        nsp_rules_match "$(items "$ARM$NSP_PROFILE_ID/accessRules?api-version=2025-01-01")" || die "Existing NSP profile does not match the scenario policy; existing rules will not be changed"
      fi
    fi
    NSP_REUSE=false
    if [[ $(jq length <<<"$configurations") != 0 ]]; then
      nsp_matches "$configurations" || die "Existing NSP association differs from requested profile/mode; nothing was changed"
      NSP_REUSE=true
      name=$(jq -r '.[0].properties.resourceAssociation.name' <<<"$configurations")
    else name=$(id); fi
    NSP_ASSOCIATION_ID="$NSP_ID/resourceAssociations/$(encode "$name")"
    NSP_ASSOCIATION_URL="$ARM$NSP_ASSOCIATION_ID?api-version=2025-01-01"
    NETWORK_STATE=$(jq -c --arg mode "$NETWORK_MODE" --arg nsp "$NSP_ID" --arg profile "$NSP_PROFILE_ID" --arg association "$NSP_ASSOCIATION_ID" --argjson reuse "$NSP_REUSE" --argjson tags "$NSP_TAGS" \
      '.+{scenario:"nsp",accessMode:$mode,nspId:$nsp,profileId:$profile,associationId:$association,reusedAssociation:$reuse,serviceTags:$tags}' <<<"$NETWORK_STATE")
    return
  fi
  jq -e '.properties.publicNetworkAccess=="Disabled" and any(.properties.privateEndpointConnections[]?; .properties.privateLinkServiceConnectionState.status=="Approved")' <<<"$SOURCE" >/dev/null || die "This scenario requires public access Disabled with an approved private endpoint"
  jq -e '.tenantId|type=="string" and test("^[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$")' <<<"$CONFIGURATION_JSON" >/dev/null || die "tenantId must be a GUID"
  [[ $(jq length <<<"$configurations") == 0 ]] || die "This temporary-firewall scenario does not support an NSP association"
  NETWORK_ORIGINAL=$(jq -c '.properties | {publicNetworkAccess:"Disabled",ipRules:(.ipRules // []),isVirtualNetworkFilterEnabled:(.isVirtualNetworkFilterEnabled==true),virtualNetworkRules:(.virtualNetworkRules // [])}' <<<"$SOURCE")
  NETWORK_STATE=$(jq -c --argjson original "$NETWORK_ORIGINAL" '.+{scenario:"private-endpoint-firewall",networkBefore:$original}' <<<"$NETWORK_STATE")
  tags=$(api GET "$ARM/subscriptions/$SUBSCRIPTION_ID/providers/Microsoft.Network/locations/${h// /}/serviceTags?api-version=2024-05-01")
  for service in DataFactory PowerBI PowerPlatformInfra PowerQueryOnline; do
    addresses=$(jq -c --arg service "$service" --arg region "${h// /}" '
      [.values[] | select(if $service=="PowerQueryOnline" then .name==$service else
        .properties.systemService==$service and ((.properties.region // ""|ascii_downcase|gsub(" ";""))==$region) end) |
        .properties.addressPrefixes[] | select(contains(":")|not)] | unique' <<<"$tags")
    jq -e 'length>0 and all(.[]; split("/") as $p |
      ($p|length)<=2 and ($p[0]|split(".")|length)==4 and
      all($p[0]|split(".")[]; test("^[0-9]+$") and (tonumber>=0 and tonumber<=255)) and
      ($p[1] // "32"|tonumber) >= 1 and ($p[1] // "32"|tonumber) <= 32)' <<<"$addresses" >/dev/null || die "Missing or invalid scoped IPv4 service-tag prefixes for $service"
    prefixes=$(jq -cn --argjson previous "$prefixes" --argjson current "$addresses" '$previous+$current|unique')
  done
  NETWORK_TEMPORARY=$(jq -c --argjson prefixes "$prefixes" '.publicNetworkAccess="Enabled" | .ipRules=[$prefixes[]|{ipAddressOrRange:.}]' <<<"$NETWORK_ORIGINAL")
  NETWORK_TRUSTED="/tenants/$(get tenantId)/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/Fabric/providers/Microsoft.Fabric/workspaces/$WORKSPACE_ID"
}

network_apply() {
  local configurations existing i current trusted body url tag
  network_write_state true
  if [[ "$NETWORK_MODE" == Selected || "$NETWORK_MODE" == Secured ]]; then
    log "Using prepared account rules and trusted-workspace access; networking is unchanged"
    return
  fi
  if [[ "$NETWORK_MODE" != Firewall ]]; then
    if [[ -n "${NETWORK_FABRIC_ACCESS:-}" ]]; then
      current=$(api GET "$ACCOUNT_URL" | jq -c .properties)
      body=$(jq -c '.properties | {publicNetworkAccess,networkAclBypass,networkAclBypassResourceIds,capabilities,privateEndpointConnections}' <<<"$SOURCE")
      network_fields_match "$current" "$body" || die "Prepared account settings changed after preflight"
      current=$(api GET "$NSP_PROFILE_URL" '' optional)
      if $NSP_PROFILE_EXISTS; then
        [[ "$current" != null ]] && nsp_rules_match "$(items "$ARM$NSP_PROFILE_ID/accessRules?api-version=2025-01-01")" || die "NSP profile changed after preflight; nothing was overwritten"
      else
        [[ "$current" == null ]] || die "NSP profile changed after preflight; nothing was overwritten"
      fi
    fi
    if $NSP_REUSE; then log "Reusing NSP association: $NSP_ASSOCIATION_ID"; return; fi
    if ! $NSP_EXISTS; then
      api PUT "$NSP_URL" "$(jq -cn --arg location "$HUB" '{location:$location,properties:{}}')" >/dev/null
      log "NSP retained: $NSP_ID"
    fi
    if ! $NSP_PROFILE_EXISTS; then
      api PUT "$NSP_PROFILE_URL" '{"properties":{}}' >/dev/null
      for ((i=0;i<$(jq length <<<"${NSP_TAGS:-[]}");i++)); do
        tag=$(jq -r --argjson i "$i" '.[$i]' <<<"$NSP_TAGS")
        url="$ARM$NSP_PROFILE_ID/accessRules/fabric-$((i+1))?api-version=2025-01-01"
        [[ $(api GET "$url" '' optional) == null ]] || die "NSP rule appeared concurrently; refusing overwrite"
        api PUT "$url" "$(jq -cn --arg tag "$tag" '{properties:{direction:"Inbound",serviceTags:[$tag]}}')" >/dev/null
      done
      nsp_rules_match "$(items "$ARM$NSP_PROFILE_ID/accessRules?api-version=2025-01-01")" || die "Created NSP rules could not be verified"
    fi
    configurations=$(items "$NETWORK_CONFIG_URL")
    existing=$(api GET "$NSP_ASSOCIATION_URL" '' optional)
    [[ $(jq length <<<"$configurations") == 0 && "$existing" == null ]] || die "NSP association changed after preflight; refusing to overwrite it"
    NETWORK_CREATED_ASSOCIATION=true
    network_status creating-association
    body=$(jq -cn --arg mode "$NETWORK_MODE" --arg scope "$SCOPE" --arg profile "$NSP_PROFILE_ID" '{properties:{accessMode:$mode,privateLinkResource:{id:$scope},profile:{id:$profile}}}')
    api PUT "$NSP_ASSOCIATION_URL" "$body" >/dev/null
    for ((i=0;i<180;i++)); do
      configurations=$(items "$NETWORK_CONFIG_URL")
      if nsp_matches "$configurations"; then
        network_status association-ready
        log "NSP association active: $NSP_ASSOCIATION_ID ($NETWORK_MODE)"
        return
      fi
      sleep 10
    done
    die "Cosmos NSP configuration did not synchronize"
  fi
  current=$(api GET "$ACCOUNT_URL" | jq -c .properties)
  network_fields_match "$current" "$NETWORK_ORIGINAL" || die "Account networking changed after preflight; refusing temporary access"
  trusted=$(jq -c --arg trusted "$NETWORK_TRUSTED" '{
    capabilities:((.capabilities // []) | if any(.[]; .name=="EnableFabricNetworkAclBypass") then . else .+[{name:"EnableFabricNetworkAclBypass"}] end),
    networkAclBypass:"AzureServices",
    networkAclBypassResourceIds:((.networkAclBypassResourceIds // []) | if any(.[]; ascii_downcase==($trusted|ascii_downcase)) then . else .+[$trusted] end)
  }' <<<"$current")
  if ! network_fields_match "$current" "$trusted"; then
    api PATCH "$ACCOUNT_URL" "$(jq -cn --argjson p "$trusted" '{properties:$p}')" >/dev/null
    network_wait_account "$trusted"
  fi
  NETWORK_CHANGED=true
  NETWORK_STATE=$(jq -c --argjson temporary "$NETWORK_TEMPORARY" '.temporaryNetwork=$temporary' <<<"$NETWORK_STATE")
  network_status temporary-firewall
  api PATCH "$ACCOUNT_URL" "$(jq -cn --argjson p "$NETWORK_TEMPORARY" '{properties:$p}')" >/dev/null
  network_wait_account "$NETWORK_TEMPORARY"
}

network_restore_firewall() {
  local current
  if ! $NETWORK_CHANGED || $NETWORK_RESTORED; then return; fi
  current=$(api GET "$ACCOUNT_URL" | jq -c .properties)
  if ! network_fields_match "$current" "$NETWORK_ORIGINAL"; then
    network_fields_match "$current" "$NETWORK_TEMPORARY" || die "Account networking changed concurrently; use recovery file instead of overwriting it"
    api PATCH "$ACCOUNT_URL" "$(jq -cn --argjson p "$NETWORK_ORIGINAL" '{properties:$p}')" >/dev/null
  fi
  network_wait_account "$NETWORK_ORIGINAL"
  NETWORK_RESTORED=true
  network_status firewall-restored
  log "Original public access and firewall rules restored; trusted-workspace access retained"
}

network_finish() {
  local status=$1 association configurations removed=false i
  $NETWORK_STARTED || return 0
  if [[ "$NETWORK_MODE" == Selected || "$NETWORK_MODE" == Secured ]]; then
    if [[ "$status" == 0 ]]; then network_status completed-network-unchanged; else network_status failed-network-unchanged; fi
    return
  fi
  if [[ "$NETWORK_MODE" == Firewall ]]; then
    network_restore_firewall
    if [[ "$status" == 0 ]]; then network_status completed-firewall-restored; else network_status failed-firewall-restored; fi
    return
  fi
  if [[ "$status" != 0 ]] && $NETWORK_CREATED_ASSOCIATION; then
    association=$(api GET "$NSP_ASSOCIATION_URL" '' optional)
    if [[ "$association" != null ]]; then
      jq -e --arg scope "$SCOPE" --arg profile "$NSP_PROFILE_ID" --arg mode "$NETWORK_MODE" '
        .properties | (.privateLinkResource.id|ascii_downcase)==($scope|ascii_downcase) and
        (.profile.id|ascii_downcase)==($profile|ascii_downcase) and .accessMode==$mode' <<<"$association" >/dev/null || die "Created association changed concurrently; manual recovery required"
      api DELETE "$NSP_ASSOCIATION_URL" >/dev/null
    fi
    for ((i=0;i<180;i++)); do
      configurations=$(items "$NETWORK_CONFIG_URL")
      if jq -e --arg nsp "$NSP_ID" --arg name "${NSP_ASSOCIATION_ID##*/}" '
        all(.[]; (.properties.networkSecurityPerimeter.id|ascii_downcase)!=($nsp|ascii_downcase) or .properties.resourceAssociation.name!=$name)' <<<"$configurations" >/dev/null; then
        removed=true; break
      fi
      sleep 10
    done
    $removed || die "NSP rollback could not be verified; use saved recovery state"
    log "Removed only this run's NSP association; other created resources were retained"
  fi
  if [[ "$status" == 0 ]]; then network_status configured; else network_status failed-association-restored; fi
}

workspace_exit() {
  local status=$1 cleanup_status
  trap - EXIT
  set +e
  (set -e; network_finish "$status")
  cleanup_status=$?
  cleanup_rest
  if [[ "$cleanup_status" != 0 ]]; then log "ERROR: Network cleanup failed; inspect $NETWORK_STATE_FILE"; exit "$cleanup_status"; fi
  exit "$status"
}
