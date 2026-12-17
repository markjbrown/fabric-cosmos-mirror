"""Private scenario contracts use fake responses and never contact Azure."""
import copy
import json
from pathlib import Path
import sys
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "python"))
import private_endpoint_gateway_oauth2 as private

GUID = "11111111-1111-1111-1111-111111111111"
GATEWAY_ID = "22222222-2222-2222-2222-222222222222"
CONFIG = dict(subscriptionId=GUID, tenantId=GUID, resourceGroup="source-rg",
    accountName="test-account", database="Test", containers=["Orders"], workspaceId=GUID,
    mirrorName="PrivateMirror", vnetResourceGroup="network-rg", vnetName="test-vnet",
    subnetName="gateway-subnet", gatewayName="PrivateGateway", connectionId=GUID,
    fabricApiBase="https://api.fabric.microsoft.com/v1")
TRUSTED = (f"/tenants/{GUID}/subscriptions/00000000-0000-0000-0000-000000000000"
    f"/resourceGroups/Fabric/providers/Microsoft.Fabric/workspaces/{GUID}")
ENDPOINT = "https://test-account.documents.azure.com:443/"


class FakePrivateApi:
    base = CONFIG["fabricApiBase"]

    def __init__(self):
        self.calls = []
        self.account = dict(kind="GlobalDocumentDB", location="westcentralus", properties=dict(
            provisioningState="Succeeded", publicNetworkAccess="Disabled",
            backupPolicy=dict(type="Continuous", migrationState=None),
            documentEndpoint=ENDPOINT, capabilities=[dict(name="EnableFabricNetworkAclBypass")],
            networkAclBypass="AzureServices", networkAclBypassResourceIds=[TRUSTED]))
        self.workspace = dict(capacityId=GUID, capacityRegion="West Central US")
        self.vnet = dict(location="West Central US", properties=dict(subnets=[
            dict(name="gateway-subnet", properties=dict(delegations=[dict(properties=dict(
                serviceName="Microsoft.PowerPlatform/vnetaccesslinks"))]))]))
        self.gateway = dict(id=GATEWAY_ID, **private.gateway_body(CONFIG, GUID))
        self.connection = dict(id=GUID, gatewayId=GATEWAY_ID, connectivityType="VirtualNetworkGateway",
            credentialDetails=dict(credentialType="OAuth2"),
            connectionDetails=dict(type="CosmosDB", path=json.dumps(dict(host=ENDPOINT))))
        self.registration = "Registered"
        self.mirrors = []
        self.mirror_status = "Running"
        self.start_error = None
        self.fail_update = False

    def request(self, method, url, body=None):
        self.calls.append((method, url, copy.deepcopy(body)))
        path = url.split("?")[0]
        if method == "GET":
            if path.endswith("test-account"):
                return copy.deepcopy(self.account)
            if "/workspaces/" in path:
                return self.workspace
            if "/virtualNetworks/" in path:
                return self.vnet
            if path.endswith("Microsoft.PowerPlatform"):
                return dict(registrationState=self.registration)
            if "/sqlDatabases/" in path:
                return {}
            if "/connections/" in path:
                return self.connection
        if method == "PATCH":
            self.account["properties"].update(body["properties"])
            if self.fail_update:
                self.account["properties"]["provisioningState"] = "Failed"
            return {}
        if method == "POST":
            if path.endswith("/register"):
                self.registration = "Registered"
                return {}
            if path.endswith("/gateways"):
                self.gateway = dict(id=GATEWAY_ID, **body)
                return self.gateway
            if path.endswith("/mirroredDatabases"):
                return dict(id=GUID)
            if path.endswith("/startMirroring"):
                if self.start_error:
                    error, self.start_error = self.start_error, None
                    raise error
                return {}
            if path.endswith("/getMirroringStatus"):
                return dict(status=self.mirror_status)
            if path.endswith("/getTablesMirroringStatus"):
                return dict(data=[dict(status="Replicating")])
        raise AssertionError(f"Unexpected request {method} {url}")

    def items(self, url):
        self.calls.append(("GET", url, None))
        if "/containers?" in url:
            return [dict(name="Orders"), dict(name="Customers")]
        if url.endswith("/gateways"):
            return [self.gateway] if self.gateway else []
        if url.endswith("/mirroredDatabases"):
            return self.mirrors
        raise AssertionError(url)

    @property
    def writes(self):
        return [c for c in self.calls if c[0] != "GET"]


class PrivateTests(unittest.TestCase):
    def setUp(self):
        self.api = FakePrivateApi()
        patch("builtins.print").start()
        patch.object(private.time, "sleep").start()
        self.addCleanup(patch.stopall)

    def test_config_defaults_and_missing_connection_for_gateway(self):
        with TemporaryDirectory() as folder:
            path = Path(folder) / "config.json"
            path.write_text(json.dumps(CONFIG | dict(connectionId="")), encoding="utf-8-sig")
            config = private.load_private_config(path)
            self.assertEqual(config["connectionName"], CONFIG["gatewayName"])
            self.assertEqual(config["connectionId"], "")
            for key in ("tenantId", "vnetName", "subnetName", "gatewayName"):
                path.write_text(json.dumps(CONFIG | {key: ""}))
                with self.assertRaises(ValueError):
                    private.load_private_config(path)

    def test_both_check_steps_never_write(self):
        for step in ("gateway", "mirror"):
            private.run_private(CONFIG, self.api, step, True)
        self.assertEqual(self.api.writes, [])

    def test_missing_gateway_is_reported_without_creation_in_check_only(self):
        self.api.gateway = None
        self.api.registration = "NotRegistered"
        self.api.account["properties"].update(capabilities=[], networkAclBypassResourceIds=[])
        private.run_private(CONFIG | dict(connectionId=""), self.api, "gateway", True)
        self.assertEqual(self.api.writes, [])

    def test_prepare_preserves_existing_access_and_capabilities(self):
        self.api.gateway = None
        self.api.registration = "NotRegistered"
        p = self.api.account["properties"]
        p.update(capabilities=[dict(name="UnrelatedCapability")],
                 networkAclBypassResourceIds=["/existing/trusted/workspace"], networkAclBypass="None")
        private.run_private(CONFIG | dict(connectionId=""), self.api, "gateway")
        methods = [(c[0], c[1].split("?")[0].split("/")[-1]) for c in self.api.writes]
        self.assertEqual(methods, [("POST", "register"), ("PATCH", "test-account"), ("POST", "gateways")])
        updated = self.api.writes[1][2]["properties"]
        self.assertEqual(updated["capabilities"], [dict(name="UnrelatedCapability"),
                                                  dict(name="EnableFabricNetworkAclBypass")])
        self.assertEqual(updated["networkAclBypassResourceIds"], ["/existing/trusted/workspace", TRUSTED])
        self.assertNotIn("publicNetworkAccess", updated)
        self.assertNotIn("ipRules", updated)
        self.assertEqual(self.api.writes[2][2]["virtualNetworkAzureResource"]["resourceGroupName"], "network-rg")
        self.assertFalse(any("/connections" in c[1] for c in self.api.writes))

    def test_prepare_reuses_matching_gateway_with_no_writes(self):
        private.run_private(CONFIG, self.api, "gateway")
        self.assertEqual(self.api.writes, [])

    def test_prepare_idempotence(self):
        self.api.gateway = None
        self.api.account["properties"].update(capabilities=[], networkAclBypassResourceIds=[])
        private.run_private(CONFIG, self.api, "gateway")
        self.api.calls.clear()
        private.run_private(CONFIG, self.api, "gateway")
        self.assertEqual(self.api.writes, [])

    def test_failed_account_update_does_not_create_gateway(self):
        self.api.gateway = None
        self.api.account["properties"]["capabilities"] = []
        self.api.fail_update = True
        with self.assertRaisesRegex(RuntimeError, "update failed"):
            private.run_private(CONFIG, self.api, "gateway")
        self.assertFalse(any(c[1].endswith("/gateways") for c in self.api.writes))

    def test_preflight_errors_happen_before_writes(self):
        cases = [
            ("same region", lambda a: a.workspace.update(capacityRegion="West US 2")),
            ("same region", lambda a: a.vnet.update(location="Australia Southeast")),
            ("delegated", lambda a: a.vnet["properties"].update(subnets=[])),
            ("continuous backup", lambda a: a.account["properties"].update(backupPolicy=dict(type="Periodic"))),
            ("continuous backup", lambda a: a.account["properties"]["backupPolicy"].update(migrationState=dict(status="Failed"))),
            ("Disabled", lambda a: a.account["properties"].update(publicNetworkAccess="Enabled")),
            ("single-write", lambda a: a.account["properties"].update(enableMultipleWriteLocations=True)),
            ("single-write", lambda a: a.account.update(kind="MongoDB")),
            ("capacity", lambda a: a.gateway.update(capacityId="different")),
            ("VNet/subnet", lambda a: a.gateway["virtualNetworkAzureResource"].update(subnetName="different")),
        ]
        for expected, change in cases:
            api = FakePrivateApi()
            change(api)
            with self.subTest(expected=expected), self.assertRaisesRegex(ValueError, expected):
                private.run_private(CONFIG, api, "gateway")
            self.assertEqual(api.writes, [])

    def test_mirror_requires_manual_connection_and_prepared_gateway(self):
        with self.assertRaisesRegex(ValueError, "manually"):
            private.run_private(CONFIG | dict(connectionId=""), self.api, "mirror")
        self.api.gateway = None
        with self.assertRaisesRegex(ValueError, "gateway first"):
            private.run_private(CONFIG, self.api, "mirror")
        self.assertEqual(self.api.writes, [])

    def test_mirror_rejects_wrong_connection_without_writes(self):
        for change in (
            dict(gatewayId="different"), dict(connectivityType="ShareableCloud"),
            dict(credentialDetails=dict(credentialType="WorkspaceIdentity")),
            dict(connectionDetails=dict(type="CosmosDB", path=json.dumps(dict(host="https://wrong.documents.azure.com")))),
        ):
            api = FakePrivateApi()
            api.connection.update(change)
            with self.subTest(change=change), self.assertRaisesRegex(ValueError, "OAuth2"):
                private.run_private(CONFIG, api, "mirror")
            self.assertEqual(api.writes, [])

    def test_existing_mirror_is_not_overwritten(self):
        self.api.mirrors = [dict(displayName="privatemirror")]
        with self.assertRaisesRegex(ValueError, "already exists"):
            private.run_private(CONFIG, self.api, "mirror")
        self.assertEqual(self.api.writes, [])

    def test_null_display_names_in_listings_are_ignored(self):
        real_items = self.api.items

        def items(url):
            extra = [dict(id="unnamed", displayName=None), dict(id="missing")]
            return extra + real_items(url) if url.endswith(("/gateways", "/mirroredDatabases")) else real_items(url)

        self.api.items = items
        private.run_private(CONFIG, self.api, "gateway", True)
        private.run_private(CONFIG, self.api, "mirror", True)
        self.assertEqual(self.api.writes, [])

    def test_missing_container_fails_before_gateway_changes(self):
        with self.assertRaisesRegex(ValueError, "containers"):
            private.run_private(CONFIG | dict(containers=["Missing"]), self.api, "gateway")
        self.assertEqual(self.api.writes, [])

    def test_mirror_uses_existing_oauth_connection_without_arm_writes(self):
        private.run_private(CONFIG, self.api, "mirror")
        writes = self.api.writes
        self.assertTrue(all(c[0] == "POST" and c[1].startswith(self.api.base + "/workspaces/") for c in writes))
        import base64
        body = writes[0][2]
        definition = json.loads(base64.b64decode(body["definition"]["parts"][0]["payload"]))
        self.assertEqual(definition["properties"]["source"]["typeProperties"]["connection"], CONFIG["connectionId"])
        self.assertEqual(definition["properties"]["mountedTables"][0]["source"]["typeProperties"]["tableName"], "Orders")

    def test_failed_replication_is_not_silently_accepted(self):
        self.api.mirror_status = "Failed"
        with self.assertRaisesRegex(RuntimeError, "Mirroring did not start:.*Failed"):
            private.run_private(CONFIG, self.api, "mirror")


if __name__ == "__main__":
    unittest.main()
