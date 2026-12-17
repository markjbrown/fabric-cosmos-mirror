# Shared REST transport; each entry point owns its scenario and configuration.
die() {
  echo "ERROR: $*" >&2
  exit 1
}
log() { echo "$*" >&2; }
get() { jq -r --arg k "$1" '.[$k] // ""' <<<"$CONFIGURATION_JSON"; }
encode() { jq -rn --arg v "$1" '$v|@uri'; }
id() {
  if [[ -r /proc/sys/kernel/random/uuid ]]; then
    cat /proc/sys/kernel/random/uuid
  elif command -v uuidgen >/dev/null; then
    uuidgen
  else powershell.exe -NoProfile -Command '[guid]::NewGuid().ToString()' | tr -d '\r'; fi
}
init_rest() {
  # Restrict token-bearing requests to the configured Fabric host and Azure Resource Manager.
  BASE=${BASE:-https://api.fabric.microsoft.com/v1}
  [[ "$BASE" =~ ^https://[a-zA-Z0-9.-]+\.(fabric\.microsoft\.com|analysis\.windows\.net)/v1$ ]] || die "Invalid fabricApiBase"
  ARM=https://management.azure.com
  VERSION=2024-11-15
  TMP=$(mktemp -d)
  if command -v cygpath >/dev/null; then
    TMP=$(cygpath -w "$TMP")
    export MSYS_NO_PATHCONV=1
  fi
  trap 'cleanup_rest' EXIT
  # The CLI user authorizes setup; these tokens are never used as Cosmos source credentials.
  ARM_TOKEN=$(az account get-access-token --resource "$ARM" --query accessToken -o tsv --only-show-errors)
  FABRIC_TOKEN=$(az account get-access-token --resource https://api.fabric.microsoft.com --query accessToken -o tsv --only-show-errors)
  [[ -n "$ARM_TOKEN" && -n "$FABRIC_TOKEN" ]] || die "Token acquisition failed; run az login as a user"
}
cleanup_rest() {
  rm -f "$TMP/body" "$TMP/headers" "$TMP/request"
  rmdir "$TMP"
}
api() {
  # Do not follow redirects or retry writes: a timed-out create may already have succeeded.
  local method=$1 url=$2 data=${3:-} mode=${4:-} token=$FABRIC_TOKEN code location status result i header result_url
  case "$url" in
    "$ARM"/*) token=$ARM_TOKEN ;;
    "${BASE%/v1}"/*) ;;
    *) die "Refusing unexpected API host: $url" ;;
  esac
  local args=(--silent --show-error --proto '=https' --connect-timeout 15 --max-time 120
    -X "$method" -H "Authorization: Bearer $token" -H 'Content-Type: application/json'
    -D "$TMP/headers" -o "$TMP/body" -w '%{http_code}')
  # Use a file to avoid Windows command-line size limits for larger JSON request bodies.
  if [[ -n "$data" ]]; then
    printf '%s' "$data" >"$TMP/request"
    args+=(--data-binary "@$TMP/request")
  elif [[ "$method" == POST ]]; then
    args+=(-H 'Content-Length: 0')
  fi
  code=$(curl "${args[@]}" "$url")
  if [[ "$mode" == optional && "$method" == GET && "$code" == 404 ]]; then
    echo null
    return
  fi
  if [[ "$mode" == start && "$code" == 400 ]] && jq -e '.errorCode=="OperationNotAllowedInCurrentStatus" and (.message|contains("Initializing"))' "$TMP/body" >/dev/null; then
    echo '{"initializing":true}'
    return
  fi
  [[ "$code" =~ ^2 ]] || die "HTTP $code: $(cat "$TMP/body")"
  # Account updates are polled by provisioning state in the calling scenario.
  if [[ "$code" == 202 && "$url" == "$ARM"/* && "$method" == PATCH ]]; then
    echo '{}'
    return
  fi
  if [[ "$code" == 202 ]]; then
    header=Location
    [[ "$url" == "$ARM"/* ]] && header=Azure-AsyncOperation
    location=$(awk -v header="$header:" 'tolower($1)==tolower(header) {$1=""; sub(/^ /,""); sub(/\r$/,""); print}' "$TMP/headers")
    [[ -n "$location" ]] || die "202 response omitted $header"
    result_url="${location%/}/result"
    [[ "$url" == "$ARM"/* ]] && result_url="$url"
    for ((i = 0; i < 120; i++)); do
      sleep 5
      result=$(api GET "$location")
      status=$(jq -r '.status' <<<"$result")
      case "$status" in
        Succeeded)
          if [[ "$url" == "$ARM"/* && "$method" == DELETE ]]; then echo '{}'; return; fi
          api GET "$result_url"
          return
          ;;
        Failed | Canceled | Cancelled) die "Operation failed: $result" ;;
        null | '') die "Operation response omitted status" ;;
      esac
    done
    die "Operation timed out"
  fi
  if [[ -s "$TMP/body" ]]; then cat "$TMP/body"; else echo '{}'; fi
}
items() {
  # Collect all pages so role checks and named-resource lookups are complete.
  local url=$1 result='[]' page
  while [[ -n "$url" ]]; do
    page=$(api GET "$url")
    jq -e '.value|type=="array"' <<<"$page" >/dev/null || die "Malformed collection response"
    result=$(printf '%s\n%s\n' "$result" "$page" | jq -cs '.[0] + .[1].value')
    url=$(jq -r '.continuationUri // .nextLink // ""' <<<"$page")
  done
  echo "$result"
}

build_mirror_body() {
  local configuration=$1 connection_id=$2 mirror_name folder_id MIRRORING PLATFORM BODY
  mirror_name=$(jq -r '.mirrorName' <<<"$configuration")
  folder_id=$(jq -r '.folderId // ""' <<<"$configuration")
  # Omit mountedTables for the whole database; otherwise list the requested source containers.
  MIRRORING=$(jq -cn --argjson config "$configuration" --arg connectionId "$connection_id" '{
      properties: {
        source: {
          type: "CosmosDb",
          typeProperties: {
            connection: $connectionId,
            database: $config.database
          }
        },
        target: {
          type: "MountedRelationalDatabase",
          typeProperties: {
            defaultSchema: "dbo",
            format: "Delta"
          }
        }
      }
    } |
    if ($config.containers // [] | length) > 0 then
      .properties.mountedTables = [
        $config.containers[] | {
          source: {
            typeProperties: { schemaName: "dbo", tableName: . }
          }
        }
      ]
    else
      .
    end')
  # Fabric requires both the definition and item metadata as Base64-encoded JSON file parts.
  PLATFORM=$(jq -cn --arg name "$mirror_name" --arg logicalId "$(id)" '{
    "$schema": "https://developer.microsoft.com/json-schemas/fabric/gitIntegration/platformProperties/2.0.0/schema.json",
    metadata: {
      type: "MirroredDatabase",
      displayName: $name
    },
    config: {
      version: "2.0",
      logicalId: $logicalId
    }
  }')
  BODY=$(jq -cn --arg name "$mirror_name" --arg mirroring "$MIRRORING" --arg platform "$PLATFORM" --arg folderId "$folder_id" '{
      displayName: $name,
      definition: {
        parts: [
          {
            path: "mirroring.json",
            payload: ($mirroring | @base64),
            payloadType: "InlineBase64"
          },
          {
            path: ".platform",
            payload: ($platform | @base64),
            payloadType: "InlineBase64"
          }
        ]
      }
    } |
    if $folderId != "" then .folderId = $folderId else . end')
  printf '%s\n' "$BODY"
}

start_and_monitor() {
  local MIRROR_URL=$1 MIRROR_ID=$2 CONNECTION_ID=${3:-} READY RESULT STATE TABLES i
  # Retry only the explicit initializing response; other startup failures terminate the script.
  READY=false
  for ((i = 0; i < 60; i++)); do
    RESULT=$(api POST "$MIRROR_URL/startMirroring" '' start)
    if [[ $(jq -r '.initializing // false' <<<"$RESULT") != true ]]; then
      READY=true
      break
    fi
    sleep 5
  done
  $READY || die "Mirror initialization timed out"
  # Running confirms startup; table metrics are needed to confirm actual data arrival.
  for ((i = 0; i < 60; i++)); do
    STATE=$(api POST "$MIRROR_URL/getMirroringStatus" | jq -r .status)
    if [[ "$STATE" == Running ]]; then
      TABLES=$(api POST "$MIRROR_URL/getTablesMirroringStatus")
      jq -n --arg m "$MIRROR_ID" --arg c "$CONNECTION_ID" --argjson t "$TABLES" '{mirrorId:$m,status:"Running",tables:$t} + (if $c!="" then {connectionId:$c} else {} end)'
      log 'Inspect table metrics to confirm data arrival.'
      return
    fi
    [[ "$STATE" != Failed && "$STATE" != Stopped ]] || die "Mirroring status: $STATE"
    sleep 5
  done
  die "Mirroring not Running after five minutes"
}

validate_configuration() {
  local required=$1 guids=$2 example=$3
  jq -e --argjson required "$required" --argjson guids "$guids" '
    . as $c |
    ($required | all(.[]; . as $k | ($c[$k] | type=="string" and test("\\S")))) and
    (.accountName | test("^[a-z0-9][a-z0-9-]{1,48}[a-z0-9]$")) and
    ((.containers // []) | type=="array" and all(.[]; type=="string" and test("\\S"))) and
    ((.containers // []) | length==(unique|length)) and
    ($guids | all(.[]; . as $k |
      (($c[$k] // "")=="" or ($c[$k] | test("^[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$")))))
  ' <<<"$CONFIGURATION_JSON" >/dev/null || die "Invalid configuration; see $example"
}
