package mirroring

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"net/netip"
	"net/url"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"

	"github.com/google/uuid"
)

const networkVersion = "2025-01-01"
const nspConfigVersion = "2025-05-01-preview"

type networkWorkflow interface {
	preflight(config, *api, object, object, string) error
	apply() error
	afterStart(string, object, string) error
	finish(bool) error
}

func networkRegion(value string) string { return strings.ReplaceAll(strings.ToLower(value), " ", "") }

func optionalNetworkResource(client *api, address string) (object, error) {
	value, err := client.call("GET", address, nil)
	var rest *restError
	if errors.As(err, &rest) && rest.code == 404 {
		return nil, nil
	}
	return value, err
}

func networkValue(value any) ([]byte, error) {
	data, err := json.Marshal(value)
	if err != nil {
		return nil, err
	}
	if len(data) > 0 && data[0] == '[' {
		var values []json.RawMessage
		if err = json.Unmarshal(data, &values); err != nil {
			return nil, err
		}
		sort.Slice(values, func(i, j int) bool { return bytes.Compare(values[i], values[j]) < 0 })
		return json.Marshal(values)
	}
	return data, nil
}

func networkFieldsMatch(properties, expected object) (bool, error) {
	for key, value := range expected {
		actual, err := networkValue(properties[key])
		if err != nil {
			return false, err
		}
		want, err := networkValue(value)
		if err != nil {
			return false, err
		}
		if !bytes.Equal(actual, want) {
			return false, nil
		}
	}
	return true, nil
}

func waitNetworkAccount(client *api, address string, expected object) error {
	for i := 0; i < 180; i++ {
		account, err := client.call("GET", address, nil)
		if err != nil {
			return err
		}
		properties := dict(account["properties"])
		status := text(properties["provisioningState"])
		if status == "Failed" || status == "Canceled" {
			return fmt.Errorf("account network update failed")
		}
		matches, err := networkFieldsMatch(properties, expected)
		if err != nil {
			return err
		}
		if status == "Succeeded" && matches {
			return nil
		}
		time.Sleep(10 * time.Second)
	}
	return fmt.Errorf("account network settings did not converge; inspect saved network state")
}

type networkBase struct {
	client            *api
	configuration     config
	account           object
	scope, accountURL string
	state             object
	started           bool
}

func (n *networkBase) prepare(configuration config, client *api, account, workspace object, scope string) error {
	n.client, n.configuration, n.account, n.scope = client, configuration, account, scope
	n.accountURL = armURL + scope + "?api-version=" + apiVersion
	if networkRegion(text(account["location"])) != networkRegion(text(workspace["capacityRegion"])) {
		return fmt.Errorf("these network scenarios require matching Cosmos hub and Fabric capacity regions")
	}
	if dict(account["properties"])["disableLocalAuth"] != true {
		return fmt.Errorf("disable account-key authentication before using this network scenario")
	}
	if !strings.HasSuffix(configuration.NetworkStateFile, ".local.json") {
		return fmt.Errorf("networkStateFile must name an ignored *.local.json recovery file")
	}
	if _, err := os.Stat(configuration.NetworkStateFile); err == nil {
		return fmt.Errorf("networkStateFile must be a new file")
	} else if !os.IsNotExist(err) {
		return err
	}
	parent, err := os.Stat(filepath.Dir(configuration.NetworkStateFile))
	if err != nil {
		return err
	}
	if !parent.IsDir() {
		return fmt.Errorf("networkStateFile parent must be an existing directory")
	}
	n.state = object{"accountId": scope, "status": "preflight", "networkBefore": object{}}
	return nil
}

func (n *networkBase) write(path string) error {
	data, err := json.MarshalIndent(n.state, "", "  ")
	if err != nil {
		return err
	}
	file, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0600)
	if err != nil {
		return err
	}
	_, writeErr := file.Write(data)
	syncErr := file.Sync()
	return errors.Join(writeErr, syncErr, file.Close())
}

func (n *networkBase) begin() error {
	if err := n.write(n.configuration.NetworkStateFile); err != nil {
		return err
	}
	n.started = true
	fmt.Printf("Network recovery state: %s\n", n.configuration.NetworkStateFile)
	return nil
}

func (n *networkBase) save() error {
	temporary := n.configuration.NetworkStateFile + ".tmp.local.json"
	if err := n.write(temporary); err != nil {
		return err
	}
	return os.Rename(temporary, n.configuration.NetworkStateFile)
}

func (n *networkBase) afterStart(string, object, string) error { return nil }

func validateSelected(configuration config, account object) error {
	p := dict(account["properties"])
	if text(p["publicNetworkAccess"]) != "Enabled" || p["isVirtualNetworkFilterEnabled"] != true ||
		len(list(p["virtualNetworkRules"])) == 0 || len(list(p["ipRules"])) == 0 || len(list(p["privateEndpointConnections"])) > 0 {
		return fmt.Errorf("selected networks requires VNet rules, scoped IP rules, and no private endpoint")
	}
	return validateTrustedWorkspace(configuration, account)
}

func validateTrustedWorkspace(configuration config, account object) error {
	p := dict(account["properties"])
	if _, err := uuid.Parse(configuration.TenantID); err != nil {
		return fmt.Errorf("tenantId: %w", err)
	}
	trusted := "/tenants/" + configuration.TenantID + "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/Fabric/providers/Microsoft.Fabric/workspaces/" + configuration.WorkspaceID
	hasResource, hasCapability := false, false
	for _, value := range list(p["networkAclBypassResourceIds"]) {
		if equal(text(value), trusted) {
			hasResource = true
		}
	}
	for _, value := range list(p["capabilities"]) {
		if text(dict(value)["name"]) == "EnableFabricNetworkAclBypass" {
			hasCapability = true
		}
	}
	if text(p["networkAclBypass"]) != "AzureServices" || !hasResource || !hasCapability {
		return fmt.Errorf("configure Fabric trusted-workspace access on the account first")
	}
	return nil
}

func validatePrivate(configuration config, account object, publicAccess string) error {
	p := dict(account["properties"])
	approved := false
	for _, value := range list(p["privateEndpointConnections"]) {
		if text(dict(dict(dict(value)["properties"])["privateLinkServiceConnectionState"])["status"]) == "Approved" {
			approved = true
		}
	}
	if text(p["publicNetworkAccess"]) != publicAccess || !approved {
		return fmt.Errorf("this scenario requires public access %s with an approved private endpoint", publicAccess)
	}
	return validateTrustedWorkspace(configuration, account)
}

type preparedNetwork struct{ networkBase }
type selectedNetwork struct{ preparedNetwork }
type securedNetwork struct{ preparedNetwork }

func (n *securedNetwork) preflight(configuration config, client *api, account, workspace object, scope string) error {
	if err := n.prepare(configuration, client, account, workspace, scope); err != nil {
		return err
	}
	if err := validatePrivate(configuration, account, "SecuredByPerimeter"); err != nil {
		return err
	}
	configurations, err := client.items(armURL + scope + "/networkSecurityPerimeterConfigurations?api-version=" + nspConfigVersion)
	if err != nil {
		return err
	}
	if len(configurations) > 0 {
		return fmt.Errorf("this SecuredByPerimeter scenario requires no NSP association")
	}
	n.state["scenario"] = "secured-no-association"
	return nil
}

func (n *selectedNetwork) preflight(configuration config, client *api, account, workspace object, scope string) error {
	if err := n.prepare(configuration, client, account, workspace, scope); err != nil {
		return err
	}
	if err := validateSelected(configuration, account); err != nil {
		return err
	}
	configurations, err := client.items(armURL + scope + "/networkSecurityPerimeterConfigurations?api-version=" + nspConfigVersion)
	if err != nil {
		return err
	}
	if len(configurations) > 0 {
		return fmt.Errorf("use the dedicated Selected networks NSP entry point for an associated account")
	}
	n.state["scenario"] = "selected-networks"
	return nil
}
func (n *preparedNetwork) apply() error {
	if err := n.begin(); err != nil {
		return err
	}
	fmt.Println("Using prepared account rules and trusted-workspace access; networking is unchanged")
	return nil
}
func (n *preparedNetwork) finish(succeeded bool) error {
	if !n.started {
		return nil
	}
	n.state["status"] = "failed-network-unchanged"
	if succeeded {
		n.state["status"] = "completed-network-unchanged"
	}
	return n.save()
}

type nspNetwork struct {
	networkBase
	selected                                                                       bool
	privateEndpoint                                                                bool
	fabricAccess                                                                   string
	tags                                                                           []string
	mode                                                                           string
	nspID, profileID, nspURL, profileURL, configURL, associationID, associationURL string
	nsp, profile                                                                   object
	reuse, createdAssociation                                                      bool
}

func (n *nspNetwork) preflight(configuration config, client *api, account, workspace object, scope string) error {
	if n.mode != "Learning" && n.mode != "Enforced" {
		return fmt.Errorf("invalid NSP access mode")
	}
	if (n.selected && n.privateEndpoint) || (n.fabricAccess != "" && (n.selected || n.privateEndpoint)) {
		return fmt.Errorf("select exactly one prepared account network configuration")
	}
	if n.fabricAccess != "" && n.fabricAccess != "Disabled" && n.fabricAccess != "SecuredByPerimeter" {
		return fmt.Errorf("invalid prepared Fabric NSP account mode")
	}
	if err := n.prepare(configuration, client, account, workspace, scope); err != nil {
		return err
	}
	properties := dict(account["properties"])
	if n.selected {
		if err := validateSelected(configuration, account); err != nil {
			return err
		}
	} else if n.fabricAccess != "" {
		if err := validatePrivate(configuration, account, n.fabricAccess); err != nil {
			return err
		}
		location := networkRegion(text(account["location"]))
		items, err := client.items(armURL + "/subscriptions/" + configuration.SubscriptionID +
			"/providers/Microsoft.Network/locations/" + location + "/nspServiceTags?api-version=" + networkVersion)
		if err != nil {
			return err
		}
		available := map[string]string{}
		for _, item := range items {
			for _, value := range list(item["serviceTags"]) {
				available[strings.ToLower(text(value))] = text(value)
			}
		}
		n.tags = nil
		for _, requested := range []string{"DataFactory." + location, "PowerQueryOnline", "PowerBI." + location} {
			tag, ok := available[strings.ToLower(requested)]
			if !ok {
				return fmt.Errorf("required NSP service tag is unavailable: %s", requested)
			}
			n.tags = append(n.tags, tag)
		}
	} else if n.privateEndpoint {
		if err := validatePrivate(configuration, account, "Disabled"); err != nil {
			return err
		}
	} else if (text(properties["publicNetworkAccess"]) != "" && text(properties["publicNetworkAccess"]) != "Enabled") ||
		properties["isVirtualNetworkFilterEnabled"] == true || len(list(properties["ipRules"])) > 0 {
		return fmt.Errorf("this NSP scenario requires Public access: All networks")
	}
	for key, value := range map[string]string{"nspResourceGroup": configuration.NspResourceGroup, "nspName": configuration.NspName, "nspProfileName": configuration.NspProfileName} {
		if strings.TrimSpace(value) == "" {
			return fmt.Errorf("%s must not be empty", key)
		}
	}
	group := "/subscriptions/" + configuration.SubscriptionID + "/resourceGroups/" + url.PathEscape(configuration.NspResourceGroup)
	if _, err := client.call("GET", armURL+group+"?api-version=2021-04-01", nil); err != nil {
		return err
	}
	n.nspID = group + "/providers/Microsoft.Network/networkSecurityPerimeters/" + url.PathEscape(configuration.NspName)
	n.profileID = n.nspID + "/profiles/" + url.PathEscape(configuration.NspProfileName)
	n.nspURL = armURL + n.nspID + "?api-version=" + networkVersion
	n.profileURL = armURL + n.profileID + "?api-version=" + networkVersion
	n.configURL = armURL + scope + "/networkSecurityPerimeterConfigurations?api-version=" + nspConfigVersion
	var err error
	n.nsp, err = optionalNetworkResource(client, n.nspURL)
	if err != nil {
		return err
	}
	if n.nsp != nil && networkRegion(text(n.nsp["location"])) != networkRegion(text(account["location"])) {
		return fmt.Errorf("existing NSP is in a different region")
	}
	if n.nsp != nil {
		n.profile, err = optionalNetworkResource(client, n.profileURL)
		if err != nil {
			return err
		}
	}
	if n.profile != nil {
		rules, err := client.items(armURL + n.profileID + "/accessRules?api-version=" + networkVersion)
		if err != nil {
			return err
		}
		if !n.rulesMatch(rules) {
			return fmt.Errorf("existing NSP profile does not match the scenario policy; existing rules will not be changed")
		}
	}
	configurations, err := client.items(n.configURL)
	if err != nil {
		return err
	}
	n.reuse = len(configurations) > 0
	if n.reuse && (len(configurations) != 1 || !n.matches(configurations[0])) {
		return fmt.Errorf("existing NSP association differs from requested profile/mode; nothing was changed")
	}
	name := uuid.NewString()
	if n.reuse {
		name = text(dict(dict(configurations[0]["properties"])["resourceAssociation"])["name"])
	}
	n.associationID = n.nspID + "/resourceAssociations/" + url.PathEscape(name)
	n.associationURL = armURL + n.associationID + "?api-version=" + networkVersion
	n.state["scenario"], n.state["accessMode"], n.state["nspId"] = "nsp", n.mode, n.nspID
	n.state["profileId"], n.state["associationId"], n.state["reusedAssociation"] = n.profileID, n.associationID, n.reuse
	n.state["serviceTags"] = n.tags
	return nil
}

func (n *nspNetwork) rulesMatch(rules []object) bool {
	if len(n.tags) == 0 {
		return len(rules) == 0
	}
	if len(rules) != len(n.tags) {
		return false
	}
	actual := []string{}
	for _, rule := range rules {
		p := dict(rule["properties"])
		if p == nil {
			p = rule
		}
		if text(p["direction"]) != "Inbound" || len(list(p["serviceTags"])) != 1 {
			return false
		}
		for _, key := range []string{"addressPrefixes", "subscriptions", "fullyQualifiedDomainNames", "networkSecurityPerimeters", "emailAddresses", "phoneNumbers"} {
			if len(list(p[key])) != 0 {
				return false
			}
		}
		actual = append(actual, strings.ToLower(text(list(p["serviceTags"])[0])))
	}
	expected := make([]string, len(n.tags))
	for i, tag := range n.tags {
		expected[i] = strings.ToLower(tag)
	}
	sort.Strings(actual)
	sort.Strings(expected)
	return strings.Join(actual, "\n") == strings.Join(expected, "\n")
}

func (n *nspNetwork) matches(configuration object) bool {
	p := dict(configuration["properties"])
	rules := []object{}
	for _, rule := range list(dict(p["profile"])["accessRules"]) {
		rules = append(rules, dict(rule))
	}
	return text(p["provisioningState"]) == "Succeeded" &&
		equal(text(dict(p["networkSecurityPerimeter"])["id"]), n.nspID) &&
		equal(text(dict(p["profile"])["name"]), n.configuration.NspProfileName) &&
		n.rulesMatch(rules) && text(dict(p["resourceAssociation"])["accessMode"]) == n.mode
}

func (n *nspNetwork) apply() error {
	if err := n.begin(); err != nil {
		return err
	}
	if n.fabricAccess != "" {
		account, err := n.client.call("GET", n.accountURL, nil)
		if err != nil {
			return err
		}
		if err = validatePrivate(n.configuration, account, n.fabricAccess); err != nil {
			return err
		}
		current, err := optionalNetworkResource(n.client, n.profileURL)
		if err != nil {
			return err
		}
		if (current == nil) != (n.profile == nil) {
			return fmt.Errorf("NSP profile changed after preflight; nothing was overwritten")
		}
		if current != nil {
			rules, err := n.client.items(armURL + n.profileID + "/accessRules?api-version=" + networkVersion)
			if err != nil {
				return err
			}
			if !n.rulesMatch(rules) {
				return fmt.Errorf("NSP profile changed after preflight; nothing was overwritten")
			}
		}
	}
	if n.reuse {
		fmt.Printf("Reusing NSP association: %s\n", n.associationID)
		return nil
	}
	if n.nsp == nil {
		if _, err := n.client.call("PUT", n.nspURL, object{"location": text(n.account["location"]), "properties": object{}}); err != nil {
			return err
		}
		fmt.Printf("NSP retained: %s\n", n.nspID)
	}
	if n.profile == nil {
		if _, err := n.client.call("PUT", n.profileURL, object{"properties": object{}}); err != nil {
			return err
		}
		for i, tag := range n.tags {
			address := fmt.Sprintf("%s%s/accessRules/fabric-%d?api-version=%s", armURL, n.profileID, i+1, networkVersion)
			existing, err := optionalNetworkResource(n.client, address)
			if err != nil {
				return err
			}
			if existing != nil {
				return fmt.Errorf("NSP rule appeared concurrently; refusing overwrite")
			}
			if _, err = n.client.call("PUT", address, object{"properties": object{"direction": "Inbound", "serviceTags": []string{tag}}}); err != nil {
				return err
			}
		}
		if len(n.tags) > 0 {
			rules, err := n.client.items(armURL + n.profileID + "/accessRules?api-version=" + networkVersion)
			if err != nil {
				return err
			}
			if !n.rulesMatch(rules) {
				return fmt.Errorf("created Fabric NSP rules could not be verified")
			}
		}
	}
	configurations, err := n.client.items(n.configURL)
	if err != nil {
		return err
	}
	existing, err := optionalNetworkResource(n.client, n.associationURL)
	if err != nil {
		return err
	}
	if len(configurations) > 0 || existing != nil {
		return fmt.Errorf("NSP association changed after preflight; refusing to overwrite it")
	}
	n.createdAssociation = true
	n.state["status"] = "creating-association"
	if err = n.save(); err != nil {
		return err
	}
	if _, err = n.client.call("PUT", n.associationURL, object{"properties": object{
		"accessMode": n.mode, "privateLinkResource": object{"id": n.scope}, "profile": object{"id": n.profileID},
	}}); err != nil {
		return err
	}
	for i := 0; i < 180; i++ {
		configurations, err = n.client.items(n.configURL)
		if err != nil {
			return err
		}
		if len(configurations) == 1 && n.matches(configurations[0]) {
			n.state["status"] = "association-ready"
			if err = n.save(); err != nil {
				return err
			}
			fmt.Printf("NSP association active: %s (%s)\n", n.associationID, n.mode)
			return nil
		}
		time.Sleep(10 * time.Second)
	}
	return fmt.Errorf("Cosmos NSP configuration did not synchronize")
}

func (n *nspNetwork) finish(succeeded bool) error {
	if !n.started {
		return nil
	}
	if !succeeded && n.createdAssociation {
		association, err := optionalNetworkResource(n.client, n.associationURL)
		if err != nil {
			return err
		}
		if association != nil {
			p := dict(association["properties"])
			if !equal(text(dict(p["privateLinkResource"])["id"]), n.scope) ||
				!equal(text(dict(p["profile"])["id"]), n.profileID) || text(p["accessMode"]) != n.mode {
				return fmt.Errorf("created association changed concurrently; manual recovery required")
			}
			if _, err = n.client.call("DELETE", n.associationURL, nil); err != nil {
				return err
			}
		}
		removed := false
		name := n.associationID[strings.LastIndex(n.associationID, "/")+1:]
		for i := 0; i < 180; i++ {
			configurations, err := n.client.items(n.configURL)
			if err != nil {
				return err
			}
			found := false
			for _, c := range configurations {
				p := dict(c["properties"])
				if equal(text(dict(p["networkSecurityPerimeter"])["id"]), n.nspID) && text(dict(p["resourceAssociation"])["name"]) == name {
					found = true
				}
			}
			if !found {
				removed = true
				break
			}
			time.Sleep(10 * time.Second)
		}
		if !removed {
			return fmt.Errorf("NSP rollback could not be verified; use saved recovery state")
		}
		fmt.Println("Removed only this run's NSP association; other created resources were retained")
	}
	n.state["status"] = "failed-association-restored"
	if succeeded {
		n.state["status"] = "configured"
	}
	return n.save()
}

type firewallNetwork struct {
	networkBase
	original, temporary object
	trusted             string
	changed, restored   bool
}

func servicePrefixes(tags []any, location string) ([]object, error) {
	prefixes := map[string]bool{}
	for _, service := range []string{"DataFactory", "PowerBI", "PowerPlatformInfra", "PowerQueryOnline"} {
		addresses := map[string]bool{}
		for _, entry := range tags {
			tag := dict(entry)
			p := dict(tag["properties"])
			matches := text(p["systemService"]) == service && networkRegion(text(p["region"])) == networkRegion(location)
			if service == "PowerQueryOnline" {
				matches = text(tag["name"]) == service
			}
			if !matches {
				continue
			}
			for _, value := range list(p["addressPrefixes"]) {
				raw := text(value)
				if !strings.Contains(raw, "/") {
					address, err := netip.ParseAddr(raw)
					if err != nil {
						return nil, err
					}
					if !address.Is4() {
						continue
					}
					raw += "/32"
				}
				prefix, err := netip.ParsePrefix(raw)
				if err != nil {
					return nil, err
				}
				if !prefix.Addr().Is4() {
					continue
				}
				if prefix.Bits() == 0 {
					return nil, fmt.Errorf("overly broad IPv4 service-tag prefix")
				}
				addresses[prefix.Masked().String()] = true
			}
		}
		if len(addresses) == 0 {
			return nil, fmt.Errorf("no scoped IPv4 service-tag prefixes found for %s", service)
		}
		for address := range addresses {
			prefixes[address] = true
		}
	}
	ordered := make([]string, 0, len(prefixes))
	for prefix := range prefixes {
		ordered = append(ordered, prefix)
	}
	sort.Strings(ordered)
	rules := make([]object, 0, len(ordered))
	for _, prefix := range ordered {
		rules = append(rules, object{"ipAddressOrRange": prefix})
	}
	return rules, nil
}

func (n *firewallNetwork) preflight(configuration config, client *api, account, workspace object, scope string) error {
	if err := n.prepare(configuration, client, account, workspace, scope); err != nil {
		return err
	}
	p := dict(account["properties"])
	if text(p["publicNetworkAccess"]) != "Disabled" {
		return fmt.Errorf("this scenario requires public access Disabled with an approved private endpoint")
	}
	approved := false
	for _, endpoint := range list(p["privateEndpointConnections"]) {
		if text(dict(dict(dict(endpoint)["properties"])["privateLinkServiceConnectionState"])["status"]) == "Approved" {
			approved = true
		}
	}
	if !approved {
		return fmt.Errorf("an approved Cosmos private endpoint is required")
	}
	if _, err := uuid.Parse(configuration.TenantID); err != nil {
		return fmt.Errorf("tenantId: %w", err)
	}
	configurations, err := client.items(armURL + scope + "/networkSecurityPerimeterConfigurations?api-version=" + nspConfigVersion)
	if err != nil {
		return err
	}
	if len(configurations) > 0 {
		return fmt.Errorf("temporary-firewall scenario does not support an NSP association")
	}
	ips, vnets := list(p["ipRules"]), list(p["virtualNetworkRules"])
	if ips == nil {
		ips = []any{}
	}
	if vnets == nil {
		vnets = []any{}
	}
	n.original = object{"publicNetworkAccess": "Disabled", "ipRules": ips, "isVirtualNetworkFilterEnabled": p["isVirtualNetworkFilterEnabled"] == true, "virtualNetworkRules": vnets}
	n.state["scenario"], n.state["networkBefore"] = "private-endpoint-firewall", n.original
	address := armURL + "/subscriptions/" + configuration.SubscriptionID + "/providers/Microsoft.Network/locations/" + networkRegion(text(account["location"])) + "/serviceTags?api-version=2024-05-01"
	tags, err := client.call("GET", address, nil)
	if err != nil {
		return err
	}
	rules, err := servicePrefixes(list(tags["values"]), text(account["location"]))
	if err != nil {
		return err
	}
	n.temporary = object{}
	for key, value := range n.original {
		n.temporary[key] = value
	}
	n.temporary["publicNetworkAccess"], n.temporary["ipRules"] = "Enabled", rules
	n.trusted = "/tenants/" + configuration.TenantID + "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/Fabric/providers/Microsoft.Fabric/workspaces/" + configuration.WorkspaceID
	return nil
}

func (n *firewallNetwork) apply() error {
	if err := n.begin(); err != nil {
		return err
	}
	account, err := n.client.call("GET", n.accountURL, nil)
	if err != nil {
		return err
	}
	p := dict(account["properties"])
	matches, err := networkFieldsMatch(p, n.original)
	if err != nil {
		return err
	}
	if !matches {
		return fmt.Errorf("account networking changed after preflight; refusing temporary access")
	}
	caps, resources := append([]any{}, list(p["capabilities"])...), append([]any{}, list(p["networkAclBypassResourceIds"])...)
	hasCap, hasResource := false, false
	for _, capability := range caps {
		if text(dict(capability)["name"]) == "EnableFabricNetworkAclBypass" {
			hasCap = true
		}
	}
	for _, resource := range resources {
		if equal(text(resource), n.trusted) {
			hasResource = true
		}
	}
	if !hasCap {
		caps = append(caps, object{"name": "EnableFabricNetworkAclBypass"})
	}
	if !hasResource {
		resources = append(resources, n.trusted)
	}
	trusted := object{"capabilities": caps, "networkAclBypass": "AzureServices", "networkAclBypassResourceIds": resources}
	matches, err = networkFieldsMatch(p, trusted)
	if err != nil {
		return err
	}
	if !matches {
		if _, err = n.client.call("PATCH", n.accountURL, object{"properties": trusted}); err != nil {
			return err
		}
		if err = waitNetworkAccount(n.client, n.accountURL, trusted); err != nil {
			return err
		}
	}
	n.changed = true
	n.state["status"], n.state["temporaryNetwork"] = "temporary-firewall", n.temporary
	if err = n.save(); err != nil {
		return err
	}
	if _, err = n.client.call("PATCH", n.accountURL, object{"properties": n.temporary}); err != nil {
		return err
	}
	return waitNetworkAccount(n.client, n.accountURL, n.temporary)
}

func (n *firewallNetwork) restore() error {
	if !n.changed || n.restored {
		return nil
	}
	account, err := n.client.call("GET", n.accountURL, nil)
	if err != nil {
		return err
	}
	p := dict(account["properties"])
	matches, err := networkFieldsMatch(p, n.original)
	if err != nil {
		return err
	}
	if !matches {
		matches, err = networkFieldsMatch(p, n.temporary)
		if err != nil {
			return err
		}
		if !matches {
			return fmt.Errorf("account networking changed concurrently; use recovery file instead of overwriting it")
		}
		if _, err = n.client.call("PATCH", n.accountURL, object{"properties": n.original}); err != nil {
			return err
		}
	}
	if err = waitNetworkAccount(n.client, n.accountURL, n.original); err != nil {
		return err
	}
	n.restored = true
	n.state["status"] = "firewall-restored"
	if err = n.save(); err != nil {
		return err
	}
	fmt.Println("Original public access and firewall rules restored; trusted-workspace access retained")
	return nil
}

func (n *firewallNetwork) afterStart(address string, mirror object, connectionID string) error {
	if err := n.restore(); err != nil {
		return err
	}
	if _, err := n.client.call("POST", address+"/stopMirroring", nil); err != nil {
		return err
	}
	stopped := false
	for i := 0; i < 120; i++ {
		state, err := n.client.call("POST", address+"/getMirroringStatus", nil)
		if err != nil {
			return err
		}
		if text(state["status"]) == "Stopped" {
			stopped = true
			break
		}
		if text(state["status"]) == "Failed" {
			return fmt.Errorf("mirror failed while stopping after firewall restoration")
		}
		time.Sleep(5 * time.Second)
	}
	if !stopped {
		return fmt.Errorf("mirror did not stop after firewall restoration")
	}
	return startAndMonitor(n.client, address, mirror, connectionID)
}

func (n *firewallNetwork) finish(succeeded bool) error {
	if !n.started {
		return nil
	}
	if err := n.restore(); err != nil {
		return err
	}
	n.state["status"] = "failed-firewall-restored"
	if succeeded {
		n.state["status"] = "completed-firewall-restored"
	}
	return n.save()
}
