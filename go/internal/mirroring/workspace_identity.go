package mirroring

import (
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"net/url"
	"strings"
	"time"

	"github.com/google/uuid"
)

var mirrorActions = []string{
	"Microsoft.DocumentDB/databaseAccounts/readMetadata",
	"Microsoft.DocumentDB/databaseAccounts/readAnalytics",
}

func runSample(configuration config, checkOnly bool, network networkWorkflow) (err error) {
	// The signed-in CLI user provisions resources; the workspace identity reads Cosmos later.
	client, err := newAPI(configuration.FabricAPIBase)
	if err != nil {
		return err
	}
	scope := fmt.Sprintf("/subscriptions/%s/resourceGroups/%s/providers/Microsoft.DocumentDB/databaseAccounts/%s",
		configuration.SubscriptionID, url.PathEscape(configuration.ResourceGroup), configuration.AccountName)
	accountURL := armURL + scope + "?api-version=" + apiVersion
	resource := func(path string) string { return armURL + scope + "/" + path + "?api-version=" + apiVersion }
	workspaceURL := client.base + "/workspaces/" + configuration.WorkspaceID
	account, err := client.call("GET", accountURL, nil)
	if err != nil {
		return err
	}
	workspace, err := client.call("GET", workspaceURL, nil)
	if err != nil {
		return err
	}
	accountProperties := dict(account["properties"])
	if backupType := text(dict(accountProperties["backupPolicy"])["type"]); backupType != "Periodic" && backupType != "Continuous" {
		return fmt.Errorf("cannot determine the account backup policy")
	}
	if text(dict(dict(accountProperties["backupPolicy"])["migrationState"])["status"]) == "Failed" {
		return fmt.Errorf("continuous backup migration failed; resolve it before running this sample")
	}
	if text(account["kind"]) != "GlobalDocumentDB" {
		return fmt.Errorf("only Cosmos DB for NoSQL is supported")
	}
	for _, cap := range list(accountProperties["capabilities"]) {
		switch text(dict(cap)["name"]) {
		case "EnableCassandra", "EnableGremlin", "EnableTable", "EnableMongo":
			return fmt.Errorf("only Cosmos DB for NoSQL is supported")
		}
	}
	if accountProperties["enableMultipleWriteLocations"] == true {
		return fmt.Errorf("multi-region write accounts are not supported")
	}
	principal := text(dict(workspace["workspaceIdentity"])["servicePrincipalId"])
	// Data-plane role assignments need this object ID, not the workspace identity's App ID.
	if principal == "" {
		return fmt.Errorf("workspace has no identity; ask a Fabric workspace admin to create one")
	}
	if configuration.WorkspaceIdentityID != "" && !equal(configuration.WorkspaceIdentityID, principal) {
		return fmt.Errorf("workspaceIdentityId must match servicePrincipalId, not App ID")
	}
	hub, capacity := text(account["location"]), text(workspace["capacityRegion"])
	if hub == "" || capacity == "" || text(workspace["capacityId"]) == "" {
		return fmt.Errorf("cannot determine hub/capacity regions")
	}
	fmt.Printf("Cosmos hub: %s; Fabric capacity: %s; workspace identity: %s\n", hub, capacity, principal)
	// Keep private networking separate; do not open access or silently change credential types.
	if network != nil {
		if err = network.preflight(configuration, client, account, workspace, scope); err != nil {
			return err
		}
	} else if (text(accountProperties["publicNetworkAccess"]) != "" && text(accountProperties["publicNetworkAccess"]) != "Enabled") ||
		accountProperties["isVirtualNetworkFilterEnabled"] == true || len(list(accountProperties["ipRules"])) > 0 {
		if !equal(strings.ReplaceAll(hub, " ", ""), strings.ReplaceAll(capacity, " ", "")) {
			return fmt.Errorf("private networking requires matching Cosmos hub and Fabric capacity regions")
		}
		return fmt.Errorf("private-network region check passed, but VNet gateways rejected WorkspaceIdentity (DMTS_InvalidCredentialTypeError). Use the separate private-network/OAuth2 sample. Networking was not changed")
	}
	if _, err = client.call("GET", resource("sqlDatabases/"+url.PathEscape(configuration.Database)), nil); err != nil {
		return err
	}
	containers, err := client.items(resource("sqlDatabases/" + url.PathEscape(configuration.Database) + "/containers"))
	if err != nil {
		return err
	}
	for _, name := range configuration.Containers {
		found := false
		for _, item := range containers {
			if text(item["name"]) == name {
				found = true
			}
		}
		if !found {
			return fmt.Errorf("container not found: %s", name)
		}
	}
	mirrors, err := client.items(workspaceURL + "/mirroredDatabases")
	if err != nil {
		return err
	}
	for _, m := range mirrors {
		if equal(text(m["displayName"]), configuration.MirrorName) {
			return fmt.Errorf("mirror already exists; choose a new mirrorName. Nothing was changed")
		}
	}
	endpoint := text(accountProperties["documentEndpoint"])
	if endpoint == "" {
		return fmt.Errorf("account response omitted documentEndpoint")
	}
	// Reuse only a connection with the same name, source endpoint and Workspace Identity type.
	connections, err := client.items(client.base + "/connections")
	if err != nil {
		return err
	}
	var connection object
	for _, existingConnection := range connections {
		if !equal(text(existingConnection["displayName"]), configuration.ConnectionName) {
			continue
		}
		if connection != nil {
			return fmt.Errorf("ambiguous connectionName")
		}
		details := dict(existingConnection["connectionDetails"])
		host := text(details["path"])
		if strings.HasPrefix(host, "{") {
			var path object
			if err = json.Unmarshal([]byte(host), &path); err != nil {
				return err
			}
			host = text(path["host"])
		}
		if text(details["type"]) != "CosmosDB" || text(existingConnection["connectivityType"]) != "ShareableCloud" ||
			text(dict(existingConnection["credentialDetails"])["credentialType"]) != "WorkspaceIdentity" ||
			!equal(strings.TrimRight(host, "/"), strings.TrimRight(endpoint, "/")) {
			return fmt.Errorf("existing connection has a different source or authentication type")
		}
		connection = existingConnection
	}
	// Never overwrite a conflicting role definition that might be used by another application.
	roleName := "FabricMirroringRole"
	if configuration.MirroringRoleName != nil {
		roleName = *configuration.MirroringRoleName
		if strings.TrimSpace(roleName) == "" {
			return fmt.Errorf("mirroringRoleName must not be empty")
		}
	}
	definitions, err := client.items(resource("sqlRoleDefinitions"))
	if err != nil {
		return err
	}
	roleID := ""
	for _, role := range definitions {
		roleProperties := dict(role["properties"])
		if text(roleProperties["roleName"]) != roleName {
			continue
		}
		if roleID != "" {
			return fmt.Errorf("ambiguous FabricMirroringRole")
		}
		actions := map[string]bool{}
		for _, permission := range list(roleProperties["permissions"]) {
			if len(list(dict(permission)["notDataActions"])) > 0 {
				return fmt.Errorf("existing FabricMirroringRole has permission exclusions")
			}
			for _, action := range list(dict(permission)["dataActions"]) {
				actions[text(action)] = true
			}
		}
		for _, action := range mirrorActions {
			if !actions[action] {
				return fmt.Errorf("existing FabricMirroringRole is missing required actions")
			}
		}
		assignable := false
		for _, s := range list(roleProperties["assignableScopes"]) {
			if text(s) == "/" || equal(text(s), scope) {
				assignable = true
			}
		}
		if !assignable {
			return fmt.Errorf("existing FabricMirroringRole cannot be assigned at account scope")
		}
		roleID = text(role["id"])
	}
	assignments, err := client.items(resource("sqlRoleAssignments"))
	if err != nil {
		return err
	}
	fmt.Printf("Continuous backup: %s; mirroring role present: %t\n", text(dict(accountProperties["backupPolicy"])["type"]), roleID != "")
	// All persistent changes are below this boundary; preflight remains read-only.
	if checkOnly {
		fmt.Println("CHECK ONLY: no changes made.")
		return nil
	}
	// Preserve existing continuous retention and wait for migrations already underway.
	if text(dict(accountProperties["backupPolicy"])["type"]) != "Continuous" &&
		text(dict(dict(accountProperties["backupPolicy"])["migrationState"])["status"]) != "InProgress" {
		fmt.Println("Enabling Continuous7Days. Migration cannot be reversed to periodic backup.")
		_, err = client.call("PATCH", accountURL, object{
			"properties": object{
				"backupPolicy": object{

					"type": "Continuous",
					"continuousModeProperties": object{
						"tier": "Continuous7Days",
					},
				},
			},
		})
		if err != nil {
			return err
		}
	}
	ready := false
	for i := 0; i < 180; i++ {
		account, err = client.call("GET", accountURL, nil)
		if err != nil {
			return err
		}
		accountProperties = dict(account["properties"])
		backup := dict(accountProperties["backupPolicy"])
		migration := text(dict(backup["migrationState"])["status"])
		if text(accountProperties["provisioningState"]) == "Failed" || text(accountProperties["provisioningState"]) == "Canceled" || migration == "Failed" {
			return fmt.Errorf("account/backup update failed")
		}
		if text(backup["type"]) == "Continuous" && migration != "InProgress" && text(accountProperties["provisioningState"]) == "Succeeded" {
			ready = true
			break
		}
		time.Sleep(10 * time.Second)
	}
	if !ready {
		return fmt.Errorf("continuous backup not ready after 30 minutes")
	}
	if roleID == "" {
		role, err := client.call("PUT", resource("sqlRoleDefinitions/"+uuid.NewString()), object{
			"properties": object{

				"roleName":         roleName,
				"type":             "CustomRole",
				"assignableScopes": []string{scope},

				"permissions": []object{{"dataActions": mirrorActions}},
			},
		})
		if err != nil {
			return err
		}
		roleID = text(role["id"])
	}
	// Grant the tested account-level data roles to the workspace identity, not the CLI user.
	for _, roleDefinitionID := range []string{roleID, scope + "/sqlRoleDefinitions/00000000-0000-0000-0000-000000000002"} {
		found := false
		for _, assignment := range assignments {
			v := dict(assignment["properties"])
			if equal(text(v["principalId"]), principal) && equal(text(v["roleDefinitionId"]), roleDefinitionID) && equal(text(v["scope"]), scope) {
				found = true
			}
		}
		if !found {
			_, err = client.call("PUT", resource("sqlRoleAssignments/"+uuid.NewString()), object{
				"properties": object{

					"principalId":      principal,
					"roleDefinitionId": roleDefinitionID,
					"scope":            scope,
				},
			})
			if err != nil {
				return err
			}
		}
	}
	fmt.Println("RBAC configured; new assignments can take minutes to propagate.")
	succeeded := false
	defer func() {
		if network != nil {
			err = errors.Join(err, network.finish(succeeded))
		}
	}()
	if network != nil {
		if err = network.apply(); err != nil {
			return err
		}
	}
	// The connection uses WorkspaceIdentity for Cosmos access, not the caller's OAuth token.
	if connection == nil {
		connection, err = client.call("POST", client.base+"/connections", object{

			"connectivityType": "ShareableCloud",
			"displayName":      configuration.ConnectionName,

			"connectionDetails": object{
				"type":           "CosmosDB",
				"creationMethod": "CosmosDB.Contents",

				"parameters": []object{{"dataType": "Text", "name": "host", "value": endpoint}},
			},

			"privacyLevel":                   "Organizational",
			"allowUsageInUserControlledCode": true,

			"credentialDetails": object{
				"singleSignOnType":     "None",
				"connectionEncryption": "NotEncrypted",

				"skipTestConnection": false,
				"credentials": object{
					"credentialType": "WorkspaceIdentity",
				},
			},
		})
		if err != nil {
			return err
		}
	}
	connectionID := text(connection["id"])
	if connectionID == "" {
		return fmt.Errorf("connection response omitted id; inspect existing connections before retrying")
	}
	fmt.Printf("Connection ID: %s (retained on later failure)\n", connectionID)
	body, err := buildMirrorBody(configuration, connectionID)
	if err != nil {
		return err
	}
	mirror, err := client.call("POST", workspaceURL+"/mirroredDatabases", body)
	if err != nil {
		return err
	}
	if text(mirror["id"]) == "" {
		return fmt.Errorf("mirror response omitted id; inspect workspace items before retrying")
	}
	mirrorURL := workspaceURL + "/mirroredDatabases/" + text(mirror["id"])
	fmt.Printf("Mirror ID: %s (retained on startup failure)\n", text(mirror["id"]))
	if err = startAndMonitor(client, mirrorURL, mirror, connectionID); err != nil {
		return err
	}
	if network != nil {
		if err = network.afterStart(mirrorURL, mirror, connectionID); err != nil {
			return err
		}
	}
	succeeded = true
	return nil
}

func workspaceIdentityMain(args []string, name string, network networkWorkflow) error {
	flags := flag.NewFlagSet(name, flag.ContinueOnError)
	path := flags.String("config", "", "JSON configuration file (required)")
	checkOnly := flags.Bool("check-only", false, "Validate without changing resources")
	if err := flags.Parse(args); err != nil {
		return err
	}
	if *path == "" || flags.NArg() != 0 {
		return fmt.Errorf("usage: --config <file> [--check-only]")
	}
	configuration, err := readConfig(*path)
	if err != nil {
		return err
	}
	return runSample(configuration, *checkOnly, network)
}
