package mirroring

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"strings"
	"time"

	"github.com/Azure/azure-sdk-for-go/sdk/azcore"
	"github.com/Azure/azure-sdk-for-go/sdk/azcore/policy"
	"github.com/Azure/azure-sdk-for-go/sdk/azidentity"
	"github.com/google/uuid"
)

type object = map[string]any

const armURL = "https://management.azure.com"
const apiVersion = "2024-11-15"

type config struct {
	SubscriptionID      string   `json:"subscriptionId"`
	ResourceGroup       string   `json:"resourceGroup"`
	AccountName         string   `json:"accountName"`
	Database            string   `json:"database"`
	Containers          []string `json:"containers"`
	WorkspaceID         string   `json:"workspaceId"`
	WorkspaceIdentityID string   `json:"workspaceIdentityId"`
	MirrorName          string   `json:"mirrorName"`
	ConnectionName      string   `json:"connectionName"`
	FolderID            string   `json:"folderId"`
	FabricAPIBase       string   `json:"fabricApiBase"`
	TenantID            string   `json:"tenantId"`
	NspResourceGroup    string   `json:"nspResourceGroup"`
	NspName             string   `json:"nspName"`
	NspProfileName      string   `json:"nspProfileName"`
	NetworkStateFile    string   `json:"networkStateFile"`
	MirroringRoleName   *string  `json:"mirroringRoleName"`
}

type restError struct {
	code int
	body string
}

func (e *restError) Error() string { return fmt.Sprintf("HTTP %d: %s", e.code, e.body) }

type api struct {
	base   string
	client *http.Client
	cred   azcore.TokenCredential
}

func text(value any) string {
	result, _ := value.(string)
	return result
}

func dict(value any) object {
	result, _ := value.(map[string]any)
	if result == nil {
		return object{}
	}
	return result
}

func list(value any) []any {
	result, _ := value.([]any)
	return result
}

func equal(left, right string) bool {
	return strings.EqualFold(left, right)
}

func (client *api) call(method, address string, body any) (object, error) {
	// Validate operation/pagination URLs before sending the caller's user token.
	u, err := url.Parse(address)
	if err != nil {
		return nil, err
	}
	base, err := url.Parse(client.base)
	if err != nil {
		return nil, err
	}
	if u.Scheme != "https" || (u.Host != base.Host && u.Host != "management.azure.com") {
		return nil, fmt.Errorf("unexpected API host: %s", address)
	}
	scope := "https://api.fabric.microsoft.com/.default"
	// ARM and Fabric require different audiences; neither token becomes a source credential.
	if u.Host == "management.azure.com" {
		scope = armURL + "/.default"
	}
	ctx := context.Background()
	token, err := client.cred.GetToken(ctx, policy.TokenRequestOptions{Scopes: []string{scope}})
	if err != nil {
		return nil, err
	}
	var data []byte
	if body != nil {
		data, err = json.Marshal(body)
		if err != nil {
			return nil, err
		}
	}
	req, err := http.NewRequestWithContext(ctx, method, address, bytes.NewReader(data))
	if err != nil {
		return nil, err
	}
	req.Header.Set("Authorization", "Bearer "+token.Token)
	req.Header.Set("Content-Type", "application/json")
	resp, err := client.client.Do(req)
	if err != nil {
		return nil, err
	}
	raw, err := io.ReadAll(io.LimitReader(resp.Body, 16*1024*1024))
	resp.Body.Close()
	if err != nil {
		return nil, err
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return nil, &restError{resp.StatusCode, string(raw)}
	}
	if resp.StatusCode == 202 && u.Host == "management.azure.com" && method == "PATCH" {
		return object{}, nil
	}
	if resp.StatusCode == 202 {
		isARM := u.Host == "management.azure.com"
		header := "Location"
		if isARM {
			header = "Azure-AsyncOperation"
		}
		location := resp.Header.Get(header)
		if location == "" {
			return nil, fmt.Errorf("202 response omitted %s", header)
		}
		resultURL := strings.TrimRight(location, "/") + "/result"
		if isARM {
			resultURL = address
		}
		for i := 0; i < 120; i++ {
			time.Sleep(5 * time.Second)
			op, err := client.call("GET", location, nil)
			if err != nil {
				return nil, err
			}
			switch text(op["status"]) {
			case "Failed", "Canceled", "Cancelled":
				return nil, fmt.Errorf("operation failed: %v", op)
			case "Succeeded":
				if isARM && method == "DELETE" {
					return object{}, nil
				}
				return client.call("GET", resultURL, nil)
			case "":
				return nil, fmt.Errorf("operation response omitted status")
			}
		}
		return nil, fmt.Errorf("operation timed out")
	}
	result := object{}
	if len(bytes.TrimSpace(raw)) != 0 {
		if err = json.Unmarshal(raw, &result); err != nil {
			return nil, err
		}
	}
	return result, nil
}

func (client *api) items(address string) ([]object, error) {
	// Read every page so role checks and connection lookups do not miss existing resources.
	var result []object
	for address != "" {
		page, err := client.call("GET", address, nil)
		if err != nil {
			return nil, err
		}
		if _, ok := page["value"].([]any); !ok {
			return nil, fmt.Errorf("collection response omitted the value array: %s", address)
		}
		for _, item := range list(page["value"]) {
			result = append(result, dict(item))
		}
		address = text(page["continuationUri"])
		if address == "" {
			address = text(page["nextLink"])
		}
	}
	return result, nil
}

func readConfig(path string) (config, error) {
	var configuration config
	data, err := os.ReadFile(path)
	if err != nil {
		return configuration, err
	}
	if err = json.Unmarshal(bytes.TrimPrefix(data, []byte{0xef, 0xbb, 0xbf}), &configuration); err != nil {
		return configuration, err
	}
	return validateConfig(configuration)
}

func validateConfig(configuration config) (config, error) {
	// Fail locally on invalid identifiers or untrusted API hosts before making requests.
	var err error
	for key, value := range map[string]string{"subscriptionId": configuration.SubscriptionID, "resourceGroup": configuration.ResourceGroup,
		"accountName": configuration.AccountName, "database": configuration.Database, "workspaceId": configuration.WorkspaceID,
		"mirrorName": configuration.MirrorName, "connectionName": configuration.ConnectionName} {
		if strings.TrimSpace(value) == "" {
			return configuration, fmt.Errorf("%s must not be empty", key)
		}
	}
	for _, value := range []string{configuration.SubscriptionID, configuration.WorkspaceID, configuration.WorkspaceIdentityID, configuration.FolderID} {
		if value != "" {
			if _, err = uuid.Parse(value); err != nil {
				return configuration, err
			}
		}
	}
	if len(configuration.AccountName) < 3 || len(configuration.AccountName) > 50 || strings.Trim(configuration.AccountName, "abcdefghijklmnopqrstuvwxyz0123456789-") != "" {
		return configuration, fmt.Errorf("invalid accountName")
	}
	seen := map[string]bool{}
	for _, name := range configuration.Containers {
		if strings.TrimSpace(name) == "" || seen[name] {
			return configuration, fmt.Errorf("containers must be unique nonempty names")
		}
		seen[name] = true
	}
	if configuration.FabricAPIBase == "" {
		configuration.FabricAPIBase = "https://api.fabric.microsoft.com/v1"
	}
	u, err := url.Parse(configuration.FabricAPIBase)
	if err != nil {
		return configuration, err
	}
	if u.Scheme != "https" || u.Path != "/v1" || u.RawQuery != "" || u.Fragment != "" || u.User != nil ||
		(u.Port() != "" && u.Port() != "443") ||
		(!strings.HasSuffix(u.Hostname(), ".fabric.microsoft.com") &&
			!strings.HasSuffix(u.Hostname(), ".analysis.windows.net")) {
		return configuration, fmt.Errorf("invalid fabricApiBase")
	}
	return configuration, nil
}

func buildMirrorBody(configuration config, connectionID string) (object, error) {
	properties := object{
		"source": object{
			"type": "CosmosDb",
			"typeProperties": object{
				"connection": connectionID,
				"database":   configuration.Database,
			},
		},

		"target": object{
			"type": "MountedRelationalDatabase",
			"typeProperties": object{
				"defaultSchema": "dbo",
				"format":        "Delta",
			},
		},
	}
	// Omitting mountedTables selects the whole database; otherwise enumerate the containers.
	if len(configuration.Containers) > 0 {
		tables := []object{}
		for _, name := range configuration.Containers {
			tables = append(tables, object{
				"source": object{
					"typeProperties": object{
						"schemaName": "dbo",
						"tableName":  name,
					},
				},
			})
		}
		properties["mountedTables"] = tables
	}
	// Fabric requires Base64 JSON for both the mirror definition and its item metadata.
	parts := []object{}
	for _, part := range []struct {
		path string
		data object
	}{
		{"mirroring.json", object{
			"properties": properties,
		}},
		{".platform", object{
			"$schema": "https://developer.microsoft.com/json-schemas/fabric/gitIntegration/platformProperties/2.0.0/schema.json",

			"metadata": object{
				"type":        "MirroredDatabase",
				"displayName": configuration.MirrorName,
			},
			"config": object{
				"version":   "2.0",
				"logicalId": uuid.NewString(),
			},
		}},
	} {
		data, err := json.Marshal(part.data)
		if err != nil {
			return nil, err
		}
		parts = append(parts, object{
			"path":        part.path,
			"payloadType": "InlineBase64",
			"payload":     base64.StdEncoding.EncodeToString(data),
		})
	}
	body := object{
		"displayName": configuration.MirrorName,
		"definition": object{
			"parts": parts,
		},
	}
	if configuration.FolderID != "" {
		body["folderId"] = configuration.FolderID
	}
	return body, nil
}

func newAPI(base string) (*api, error) {
	credential, err := azidentity.NewAzureCLICredential(nil)
	if err != nil {
		return nil, err
	}
	return &api{base, &http.Client{Timeout: 120 * time.Second, CheckRedirect: func(_ *http.Request, _ []*http.Request) error {
		return http.ErrUseLastResponse
	}}, credential}, nil
}

func startAndMonitor(client *api, mirrorURL string, mirror object, connectionID string) error {
	// Only retry an explicit initializing error, not ambiguous create/start failures.
	started := false
	for i := 0; i < 60; i++ {
		_, err := client.call("POST", mirrorURL+"/startMirroring", nil)
		if err == nil {
			started = true
			break
		}
		var apiError *restError
		if !errors.As(err, &apiError) || apiError.code != 400 || !strings.Contains(apiError.body, "Initializing") {
			return err
		}
		time.Sleep(5 * time.Second)
	}
	if !started {
		return fmt.Errorf("mirror initialization timed out")
	}
	// Running means startup completed; table metrics separately confirm source rows arrived.
	for i := 0; i < 60; i++ {
		state, err := client.call("POST", mirrorURL+"/getMirroringStatus", nil)
		if err != nil {
			return err
		}
		switch text(state["status"]) {
		case "Running":
			tables, err := client.call("POST", mirrorURL+"/getTablesMirroringStatus", nil)
			if err != nil {
				return err
			}
			result := object{"mirrorId": mirror["id"], "status": "Running", "tables": tables}
			if connectionID != "" {
				result["connectionId"] = connectionID
			}
			data, err := json.MarshalIndent(result, "", "  ")
			if err != nil {
				return err
			}
			fmt.Println(string(data))
			fmt.Println("Inspect table metrics to confirm data arrival.")
			return nil
		case "Failed", "Stopped":
			return fmt.Errorf("mirroring status: %v", state)
		}
		time.Sleep(5 * time.Second)
	}
	return fmt.Errorf("mirroring not Running after five minutes")
}
