package mirroring

import (
	"bytes"
	"encoding/json"
	"flag"
	"fmt"
	"net/url"
	"os"
	"strings"
	"time"

	"github.com/google/uuid"
)

type privateConfig struct {
	config
	VNetResourceGroup string `json:"vnetResourceGroup"`
	VNetName          string `json:"vnetName"`
	SubnetName        string `json:"subnetName"`
	GatewayName       string `json:"gatewayName"`
	ConnectionID      string `json:"connectionId"`
}

func PrivateMain(args []string) error {
	// Require an explicit gateway/mirror step so the manual OAuth2 handoff stays visible.
	flags := flag.NewFlagSet("private-endpoint-gateway-oauth2", flag.ContinueOnError)
	path := flags.String("config", "", "Configuration file")
	step := flags.String("step", "", "gateway or mirror")
	check := flags.Bool("check-only", false, "Read-only preflight")
	if err := flags.Parse(args); err != nil {
		return err
	}
	if *path == "" || (*step != "gateway" && *step != "mirror") || flags.NArg() != 0 {
		return fmt.Errorf("usage: --config <file> --step gateway|mirror [--check-only]")
	}
	data, err := os.ReadFile(*path)
	if err != nil {
		return err
	}
	var configuration privateConfig
	if err = json.Unmarshal(bytes.TrimPrefix(data, []byte{0xef, 0xbb, 0xbf}), &configuration); err != nil {
		return err
	}
	// Satisfy common config validation without introducing a new source connection name.
	configuration.ConnectionName = configuration.GatewayName
	configuration.config, err = validateConfig(configuration.config)
	if err != nil {
		return err
	}
	for k, v := range map[string]string{"tenantId": configuration.TenantID, "vnetResourceGroup": configuration.VNetResourceGroup,
		"vnetName": configuration.VNetName, "subnetName": configuration.SubnetName, "gatewayName": configuration.GatewayName} {
		if strings.TrimSpace(v) == "" {
			return fmt.Errorf("%s must not be empty", k)
		}
	}
	for _, v := range []string{configuration.TenantID, configuration.ConnectionID} {
		if v != "" {
			if _, err = uuid.Parse(v); err != nil {
				return err
			}
		}
	}
	client, err := newAPI(configuration.FabricAPIBase)
	if err != nil {
		return err
	}
	return runPrivate(configuration, client, *step, *check)
}

func runPrivate(configuration privateConfig, client *api, step string, check bool) error {
	// Both steps validate existing Azure/Fabric resources before changing any settings.
	scope := fmt.Sprintf("/subscriptions/%s/resourceGroups/%s/providers/Microsoft.DocumentDB/databaseAccounts/%s",
		configuration.SubscriptionID, url.PathEscape(configuration.ResourceGroup), configuration.AccountName)
	accountURL := armURL + scope + "?api-version=" + apiVersion
	providerURL := armURL + "/subscriptions/" + configuration.SubscriptionID + "/providers/Microsoft.PowerPlatform"
	workspaceURL := client.base + "/workspaces/" + configuration.WorkspaceID
	account, err := client.call("GET", accountURL, nil)
	if err != nil {
		return err
	}
	accountProperties := dict(account["properties"])
	workspace, err := client.call("GET", workspaceURL, nil)
	if err != nil {
		return err
	}
	vnet, err := client.call("GET", fmt.Sprintf("%s/subscriptions/%s/resourceGroups/%s/providers/Microsoft.Network/virtualNetworks/%s?api-version=2024-05-01",
		armURL, configuration.SubscriptionID, url.PathEscape(configuration.VNetResourceGroup), url.PathEscape(configuration.VNetName)), nil)
	if err != nil {
		return err
	}
	if text(account["kind"]) != "GlobalDocumentDB" || accountProperties["enableMultipleWriteLocations"] == true {
		return fmt.Errorf("a single-write-region Cosmos DB for NoSQL account is required")
	}
	for _, cap := range list(accountProperties["capabilities"]) {
		switch text(dict(cap)["name"]) {
		case "EnableCassandra", "EnableGremlin", "EnableTable", "EnableMongo":
			return fmt.Errorf("a single-write-region Cosmos DB for NoSQL account is required")
		}
	}
	if text(accountProperties["publicNetworkAccess"]) != "Disabled" {
		return fmt.Errorf("this private-network sample requires publicNetworkAccess Disabled; it never changes that setting")
	}
	// Unlike public setup, this scenario requires backup and data permissions prepared already.
	backup := dict(accountProperties["backupPolicy"])
	migration := text(dict(backup["migrationState"])["status"])
	if text(backup["type"]) != "Continuous" || migration == "InProgress" || migration == "Failed" || text(accountProperties["provisioningState"]) != "Succeeded" {
		return fmt.Errorf("enable continuous backup and wait for the account to be ready before using this sample")
	}
	// Compare the account hub, not a secondary Cosmos read replica's location.
	region := func(s string) string { return strings.ToLower(strings.ReplaceAll(s, " ", "")) }
	hub, capacity, vr := text(account["location"]), text(workspace["capacityRegion"]), text(vnet["location"])
	if text(workspace["capacityId"]) == "" || hub == "" || capacity == "" || vr == "" || region(hub) != region(capacity) || region(hub) != region(vr) {
		return fmt.Errorf("Cosmos hub, Fabric capacity, and gateway VNet must be in the same region")
	}
	delegated := false
	for _, s := range list(dict(vnet["properties"])["subnets"]) {
		subnet := dict(s)
		if equal(text(subnet["name"]), configuration.SubnetName) {
			for _, d := range list(dict(subnet["properties"])["delegations"]) {
				if text(dict(dict(d)["properties"])["serviceName"]) == "Microsoft.PowerPlatform/vnetaccesslinks" {
					delegated = true
				}
			}
		}
	}
	if !delegated {
		return fmt.Errorf("an existing subnet delegated to Microsoft.PowerPlatform/vnetaccesslinks is required")
	}
	dbURL := armURL + scope + "/sqlDatabases/" + url.PathEscape(configuration.Database)
	if _, err = client.call("GET", dbURL+"?api-version="+apiVersion, nil); err != nil {
		return err
	}
	containers, err := client.items(dbURL + "/containers?api-version=" + apiVersion)
	if err != nil {
		return err
	}
	for _, name := range configuration.Containers {
		found := false
		for _, t := range containers {
			if text(t["name"]) == name {
				found = true
			}
		}
		if !found {
			return fmt.Errorf("container not found: %s", name)
		}
	}
	// Bind a one-member gateway to the supplied delegated subnet and workspace capacity.
	network := object{
		"subscriptionId":     configuration.SubscriptionID,
		"resourceGroupName":  configuration.VNetResourceGroup,
		"virtualNetworkName": configuration.VNetName,
		"subnetName":         configuration.SubnetName,
	}
	expected := object{
		"type":        "VirtualNetwork",
		"displayName": configuration.GatewayName,
		"capacityId":  workspace["capacityId"],

		"inactivityMinutesBeforeSleep": 30,
		"numberOfMemberGateways":       1,
		"virtualNetworkAzureResource":  network,
	}
	gateways, err := client.items(client.base + "/gateways")
	if err != nil {
		return err
	}
	// A name collision is reusable only if its capacity, type and subnet also match.
	var gateway object
	for _, g := range gateways {
		if !equal(text(g["displayName"]), configuration.GatewayName) {
			continue
		}
		if gateway != nil {
			return fmt.Errorf("ambiguous gatewayName")
		}
		if text(g["type"]) != "VirtualNetwork" || !equal(text(g["capacityId"]), text(workspace["capacityId"])) {
			return fmt.Errorf("existing gateway has a different type or capacity")
		}
		for k, v := range network {
			if !equal(text(dict(g["virtualNetworkAzureResource"])[k]), text(v)) {
				return fmt.Errorf("existing gateway is bound to a different VNet/subnet")
			}
		}
		gateway = g
	}
	// The all-zero subscription segment is part of Fabric's trusted-workspace resource ID.
	trusted := "/tenants/" + configuration.TenantID + "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/Fabric/providers/Microsoft.Fabric/workspaces/" + configuration.WorkspaceID
	capabilities := list(accountProperties["capabilities"])
	resources := list(accountProperties["networkAclBypassResourceIds"])
	hasCap, hasWS := false, false
	for _, cap := range capabilities {
		if text(dict(cap)["name"]) == "EnableFabricNetworkAclBypass" {
			hasCap = true
		}
	}
	for _, r := range resources {
		if equal(text(r), trusted) {
			hasWS = true
		}
	}
	configured := hasCap && hasWS && text(accountProperties["networkAclBypass"]) == "AzureServices"
	provider, err := client.call("GET", providerURL+"?api-version=2021-04-01", nil)
	if err != nil {
		return err
	}
	if step == "gateway" {
		fmt.Printf("Gateway present: %t; trusted access configured: %t\n", gateway != nil, configured)
		if check {
			fmt.Println("CHECK ONLY: no changes made. OAuth2 connection creation remains manual.")
			return nil
		}
		// PowerPlatform registration lets the service link the gateway into the delegated subnet.
		if text(provider["registrationState"]) != "Registered" {
			if _, err = client.call("POST", providerURL+"/register?api-version=2021-04-01", nil); err != nil {
				return err
			}
			ready := false
			for i := 0; i < 60; i++ {
				provider, err = client.call("GET", providerURL+"?api-version=2021-04-01", nil)
				if err != nil {
					return err
				}
				if text(provider["registrationState"]) == "Registered" {
					ready = true
					break
				}
				time.Sleep(5 * time.Second)
			}
			if !ready {
				return fmt.Errorf("PowerPlatform provider registration timed out")
			}
		}
		// Merge existing lists; public access, IP rules and private endpoints remain untouched.
		if !configured {
			if !hasCap {
				capabilities = append(capabilities, object{
					"name": "EnableFabricNetworkAclBypass",
				})
			}
			if !hasWS {
				resources = append(resources, trusted)
			}
			if _, err = client.call("PATCH", accountURL, object{
				"properties": object{
					"capabilities":                capabilities,
					"networkAclBypass":            "AzureServices",
					"networkAclBypassResourceIds": resources,
				},
			}); err != nil {
				return err
			}
			ready := false
			for i := 0; i < 180; i++ {
				updated, err := client.call("GET", accountURL, nil)
				if err != nil {
					return err
				}
				state := text(dict(updated["properties"])["provisioningState"])
				if state == "Succeeded" {
					ready = true
					break
				}
				if state == "Failed" || state == "Canceled" {
					return fmt.Errorf("trusted-access account update failed")
				}
				time.Sleep(10 * time.Second)
			}
			if !ready {
				return fmt.Errorf("trusted-access update timed out")
			}
		}
		// Stop for interactive OAuth2 setup after creating/reusing the gateway itself.
		if gateway == nil {
			gateway, err = client.call("POST", client.base+"/gateways", expected)
			if err != nil {
				return err
			}
		}
		if text(gateway["id"]) == "" {
			return fmt.Errorf("gateway response omitted id")
		}
		fmt.Printf("Gateway ID: %s (retained).\n", text(gateway["id"]))
		fmt.Printf("MANUAL STEP: In Fabric create an Azure Cosmos DB v2 connection on gateway '%s' using OAuth 2.0 and endpoint %s. Test/save it, set connectionId, then run --step mirror.\n", configuration.GatewayName, text(accountProperties["documentEndpoint"]))
		return nil
	}
	// Mirror creation consumes prepared infrastructure and never repairs networking.
	if !configured || gateway == nil || text(provider["registrationState"]) != "Registered" {
		return fmt.Errorf("run --step gateway first to prepare trusted access and the gateway")
	}
	if configuration.ConnectionID == "" {
		return fmt.Errorf("create the OAuth2 connection manually in Fabric and set connectionId first")
	}
	// Validate authentication, gateway and source before trusting a pasted connection ID.
	connection, err := client.call("GET", client.base+"/connections/"+configuration.ConnectionID, nil)
	if err != nil {
		return err
	}
	details := dict(connection["connectionDetails"])
	host := text(details["path"])
	if strings.HasPrefix(host, "{") {
		var path object
		if err = json.Unmarshal([]byte(host), &path); err != nil {
			return err
		}
		host = text(path["host"])
	}
	if text(connection["connectivityType"]) != "VirtualNetworkGateway" || !equal(text(connection["gatewayId"]), text(gateway["id"])) ||
		text(dict(connection["credentialDetails"])["credentialType"]) != "OAuth2" || text(details["type"]) != "CosmosDB" ||
		!equal(strings.TrimRight(host, "/"), strings.TrimRight(text(accountProperties["documentEndpoint"]), "/")) {
		return fmt.Errorf("connection must be OAuth2 / CosmosDB on this gateway and source account")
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
	if check {
		fmt.Println("CHECK ONLY: gateway, trusted access and OAuth2 connection validated; no changes made.")
		return nil
	}
	// The mirror references the saved connection ID; OAuth tokens never enter its definition.
	body, err := buildMirrorBody(configuration.config, configuration.ConnectionID)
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
	fmt.Printf("Mirror ID: %s (retained on later failure)\n", text(mirror["id"]))
	return startAndMonitor(client, mirrorURL, mirror, "")
}
