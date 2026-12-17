package mirroring

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"strings"
	"testing"

	"github.com/Azure/azure-sdk-for-go/sdk/azcore"
	"github.com/Azure/azure-sdk-for-go/sdk/azcore/policy"
)

type testCredential struct{}

func (testCredential) GetToken(context.Context, policy.TokenRequestOptions) (azcore.AccessToken, error) {
	return azcore.AccessToken{Token: "test-token"}, nil
}

type roundTripFunc func(*http.Request) (*http.Response, error)

func (f roundTripFunc) RoundTrip(request *http.Request) (*http.Response, error) {
	return f(request)
}

func TestARMRoleOperation(t *testing.T) {
	resource := armURL + "/sqlRoleAssignments/test?api-version=" + apiVersion
	statusURL := armURL + "/operationsStatus/test"
	for _, status := range []string{"Succeeded", "Failed"} {
		t.Run(status, func(t *testing.T) {
			calls := 0
			client := api{
				base: "https://api.fabric.microsoft.com/v1",
				cred: testCredential{},
				client: &http.Client{Transport: roundTripFunc(func(request *http.Request) (*http.Response, error) {
					calls++
					code, body := 200, `{"id":"test"}`
					headers := http.Header{}
					switch calls {
					case 1:
						if request.Method != "PUT" || request.URL.String() != resource {
							return nil, fmt.Errorf("unexpected create: %s %s", request.Method, request.URL)
						}
						code = 202
						headers.Set("Azure-AsyncOperation", statusURL)
						headers.Set("Location", armURL+"/operationResults/test")
					case 2:
						if request.Method != "GET" || request.URL.String() != statusURL {
							return nil, fmt.Errorf("unexpected poll: %s %s", request.Method, request.URL)
						}
						body = fmt.Sprintf(`{"status":%q}`, status)
					case 3:
						if request.Method != "GET" || request.URL.String() != resource {
							return nil, fmt.Errorf("unexpected result read: %s %s", request.Method, request.URL)
						}
					default:
						return nil, fmt.Errorf("unexpected request %d", calls)
					}
					return &http.Response{StatusCode: code, Header: headers, Body: io.NopCloser(strings.NewReader(body))}, nil
				})},
			}
			result, err := client.call("PUT", resource, object{})
			if status == "Succeeded" {
				if err != nil || text(result["id"]) != "test" || calls != 3 {
					t.Fatalf("result=%v error=%v calls=%d", result, err, calls)
				}
			} else if err == nil || !strings.Contains(err.Error(), "operation failed") || calls != 2 {
				t.Fatalf("error=%v calls=%d", err, calls)
			}
		})
	}
}

func TestARMDeleteOperation(t *testing.T) {
	calls := 0
	client := api{
		base: "https://api.fabric.microsoft.com/v1",
		cred: testCredential{},
		client: &http.Client{Transport: roundTripFunc(func(request *http.Request) (*http.Response, error) {
			calls++
			headers := http.Header{}
			code, body := 200, `{"status":"Succeeded"}`
			if calls == 1 {
				if request.Method != "DELETE" {
					return nil, fmt.Errorf("expected DELETE")
				}
				code = 202
				headers.Set("Azure-AsyncOperation", armURL+"/operationsStatus/delete")
			} else if calls != 2 || request.URL.Path != "/operationsStatus/delete" {
				return nil, fmt.Errorf("unexpected read of deleted resource")
			}
			return &http.Response{StatusCode: code, Header: headers, Body: io.NopCloser(strings.NewReader(body))}, nil
		})},
	}
	if _, err := client.call("DELETE", armURL+"/associations/test", nil); err != nil || calls != 2 {
		t.Fatalf("error=%v calls=%d", err, calls)
	}
}

func TestServicePrefixesRespectRegionAndExcludeIPv6(t *testing.T) {
	tags := []any{}
	for index, service := range []string{"DataFactory", "PowerBI", "PowerPlatformInfra", "PowerQueryOnline"} {
		name := service + ".WestCentralUS"
		if service == "PowerQueryOnline" {
			name = service
		}
		tags = append(tags, object{"name": name, "properties": object{
			"systemService": service, "region": "westcentralus",
			"addressPrefixes": []any{fmt.Sprintf("20.0.%d.0/24", index), "2001:db8::/64"},
		}})
	}
	tags = append(tags, object{"name": "DataFactory.EastUS", "properties": object{
		"systemService": "DataFactory", "region": "eastus", "addressPrefixes": []any{"20.1.0.0/16"},
	}})
	rules, err := servicePrefixes(tags, "West Central US")
	if err != nil || len(rules) != 4 {
		t.Fatalf("rules=%v error=%v", rules, err)
	}
	for _, rule := range rules {
		if !strings.HasPrefix(text(rule["ipAddressOrRange"]), "20.0.") {
			t.Fatal(rule)
		}
	}
	if _, err = servicePrefixes(tags[:3], "West Central US"); err == nil {
		t.Fatal("missing global PowerQueryOnline tag was accepted")
	}
}

func TestBuildMirrorBody(t *testing.T) {
	for _, selectedContainers := range [][]string{nil, {"Orders", "Customers"}} {
		scenario := "whole database"
		if len(selectedContainers) > 0 {
			scenario = "selected containers"
		}
		t.Run(scenario, func(t *testing.T) {
			configuration := config{
				Database:   "SampleDatabase",
				MirrorName: "SampleMirror",
				Containers: selectedContainers,
				FolderID:   "sample-folder",
			}
			body, err := buildMirrorBody(configuration, "sample-connection")
			if err != nil {
				t.Fatal(err)
			}
			if body["displayName"] != configuration.MirrorName || body["folderId"] != configuration.FolderID {
				t.Fatalf("unexpected item metadata: %#v", body)
			}

			parts := dict(body["definition"])["parts"].([]object)
			if len(parts) != 2 || parts[0]["path"] != "mirroring.json" || parts[1]["path"] != ".platform" {
				t.Fatalf("unexpected definition parts: %#v", parts)
			}
			decodedParts := make([]object, len(parts))
			for index, part := range parts {
				if part["payloadType"] != "InlineBase64" {
					t.Fatalf("unexpected payload type: %#v", part)
				}
				payload, err := base64.StdEncoding.DecodeString(text(part["payload"]))
				if err != nil {
					t.Fatal(err)
				}
				if err := json.Unmarshal(payload, &decodedParts[index]); err != nil {
					t.Fatal(err)
				}
			}

			properties := dict(decodedParts[0]["properties"])
			source := dict(properties["source"])
			sourceSettings := dict(source["typeProperties"])
			if source["type"] != "CosmosDb" || sourceSettings["connection"] != "sample-connection" ||
				sourceSettings["database"] != configuration.Database {
				t.Fatalf("unexpected source definition: %#v", source)
			}
			target := dict(properties["target"])
			targetSettings := dict(target["typeProperties"])
			if target["type"] != "MountedRelationalDatabase" || targetSettings["format"] != "Delta" ||
				targetSettings["defaultSchema"] != "dbo" {
				t.Fatalf("unexpected target definition: %#v", target)
			}
			tables, included := properties["mountedTables"]
			if included != (len(selectedContainers) > 0) {
				t.Fatalf("mountedTables must be omitted for whole-database mirroring")
			}
			if included && len(list(tables)) != len(selectedContainers) {
				t.Fatalf("unexpected selected table count: %#v", tables)
			}
			for index, table := range list(tables) {
				settings := dict(dict(dict(table)["source"])["typeProperties"])
				if settings["schemaName"] != "dbo" || settings["tableName"] != selectedContainers[index] {
					t.Fatalf("unexpected mounted table: %#v", table)
				}
			}
			if dict(decodedParts[1]["metadata"])["displayName"] != configuration.MirrorName ||
				text(dict(decodedParts[1]["config"])["logicalId"]) == "" {
				t.Fatalf("unexpected platform metadata: %#v", decodedParts[1])
			}
		})
	}
}
