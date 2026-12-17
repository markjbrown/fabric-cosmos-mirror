"""Network lifecycle contracts for the independently runnable WI scenarios."""
import copy
import json
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

from test_workflow import CONFIG, GUID, SCOPE, FakeApi, response
from network import FirewallNetwork, NspNetwork, SecuredNetwork, SelectedNetwork, wait_account
from shared import ARM, ApiError
from workspace_identity import ACTIONS, run

NSP = f"/subscriptions/{GUID}/resourceGroups/network-rg/providers/Microsoft.Network/networkSecurityPerimeters/test-nsp"
PROFILE = NSP + "/profiles/test-profile"


class NetworkApi(FakeApi):
    def __init__(self, private=False):
        super().__init__()
        self.account["location"] = "West Central US"
        self.account["properties"].update(
            disableLocalAuth=True, isVirtualNetworkFilterEnabled=False,
            virtualNetworkRules=[], networkAclBypass="None", networkAclBypassResourceIds=[],
        )
        if private:
            self.account["properties"].update(
                publicNetworkAccess="Disabled", ipRules=[{"ipAddressOrRange": "203.0.113.1"}],
                privateEndpointConnections=[{"properties": {
                    "privateLinkServiceConnectionState": {"status": "Approved"},
                }}],
            )
        self.resources = {}
        self.configurations = []
        self.profile_rules = []
        self.supported_tags = ["DataFactory.WestCentralUS", "PowerQueryOnline", "PowerBI.WestCentralUS"]
        self.fail_connection = False
        self.stopped = False

    def items(self, url):
        path = url.split("?")[0]
        if path.endswith("/networkSecurityPerimeterConfigurations"):
            self.calls.append(("GET", url, None))
            return copy.deepcopy(self.configurations)
        if path.endswith("/accessRules"):
            self.calls.append(("GET", url, None))
            return copy.deepcopy(self.profile_rules + [
                value for key, value in self.resources.items() if key.startswith(path + "/")
            ])
        if path.endswith("/nspServiceTags"):
            self.calls.append(("GET", url, None))
            return [{"serviceTags": self.supported_tags}]
        return super().items(url)

    def request(self, method, url, body=None):
        path = url.split("?")[0]
        if method == "GET" and path.endswith("/serviceTags"):
            self.calls.append((method, url, body))
            values = [{
                "name": service if service == "PowerQueryOnline" else service + ".WestCentralUS",
                "properties": {
                    "systemService": service, "region": "westcentralus",
                    "addressPrefixes": [f"20.0.{index}.0/24", "2001:db8::/64"],
                },
            } for index, service in enumerate(("DataFactory", "PowerBI", "PowerPlatformInfra", "PowerQueryOnline"))]
            values.append({"name": "DataFactory.EastUS", "properties": {
                "systemService": "DataFactory", "region": "eastus", "addressPrefixes": ["20.1.0.0/16"],
            }})
            return {"values": values}
        if path.endswith("/resourceGroups/network-rg"):
            self.calls.append((method, url, body))
            return {"id": path.removeprefix(ARM)}
        if "/networkSecurityPerimeters/" in path:
            self.calls.append((method, url, copy.deepcopy(body)))
            if method == "GET":
                if path not in self.resources:
                    raise ApiError(response(404))
                return copy.deepcopy(self.resources[path])
            if method == "DELETE":
                del self.resources[path]
                self.configurations = []
                return {}
            if method == "PUT":
                self.resources[path] = {"id": path.removeprefix(ARM), **copy.deepcopy(body)}
                if "/resourceAssociations/" in path:
                    self.configurations = [{"properties": {
                        "provisioningState": "Succeeded",
                        "networkSecurityPerimeter": {"id": NSP},
                        "profile": {"name": "test-profile", "accessRules": self.items(ARM + PROFILE + "/accessRules")},
                        "resourceAssociation": {"name": path.rsplit("/", 1)[1], "accessMode": body["properties"]["accessMode"]},
                    }}]
                return self.resources[path]
        if method == "PATCH":
            self.calls.append((method, url, copy.deepcopy(body)))
            self.account["properties"].update(copy.deepcopy(body["properties"]))
            return {}
        if method == "POST" and path.endswith("/connections") and self.fail_connection:
            self.calls.append((method, url, body))
            raise ApiError(response(400, {"errorCode": "IncorrectCredentials"}))
        if method == "POST" and path.endswith("/stopMirroring"):
            self.calls.append((method, url, body))
            self.stopped = True
            return {}
        if method == "POST" and path.endswith("/getMirroringStatus") and self.stopped:
            self.calls.append((method, url, body))
            return {"status": "Stopped"}
        if method == "POST" and path.endswith("/startMirroring"):
            self.stopped = False
        return super().request(method, url, body)

    def existing_association(self, mode="Enforced"):
        self.request("PUT", ARM + NSP, {"location": "West Central US", "properties": {}})
        self.request("PUT", ARM + PROFILE, {"properties": {}})
        self.request("PUT", ARM + NSP + "/resourceAssociations/existing", {"properties": {
            "accessMode": mode, "privateLinkResource": {"id": SCOPE}, "profile": {"id": PROFILE},
        }})
        self.calls.clear()


class NetworkTests(unittest.TestCase):
    def setUp(self):
        self.folder = TemporaryDirectory()
        self.addCleanup(self.folder.cleanup)
        self.config = CONFIG | dict(
            tenantId=GUID, nspResourceGroup="network-rg", nspName="test-nsp",
            nspProfileName="test-profile", networkStateFile=str(Path(self.folder.name) / "network.local.json"),
        )
        patch("builtins.print").start()
        patch("time.sleep").start()
        self.addCleanup(patch.stopall)

    def test_all_new_check_only_scenarios_are_read_only_and_create_no_journal(self):
        for network, private in ((NspNetwork("Learning"), False), (NspNetwork("Enforced"), False), (FirewallNetwork(), True)):
            with self.subTest(network=type(network).__name__, private=private):
                api = NetworkApi(private)
                run(self.config, api, True, network)
                self.assertEqual(api.writes, [])
                self.assertFalse(Path(self.config["networkStateFile"]).exists())

    def test_completed_network_update_accepts_arm_reordering_without_retry(self):
        api = NetworkApi()
        rules = [
            {"id": "/subscriptions/test/subnets/writer", "ignoreMissingVNetServiceEndpoint": False},
            {"id": "/subscriptions/test/subnets/gateway", "ignoreMissingVNetServiceEndpoint": False},
        ]
        api.account["properties"].update(isVirtualNetworkFilterEnabled=True, virtualNetworkRules=rules[::-1])
        wait_account(api, ARM + SCOPE, {"isVirtualNetworkFilterEnabled": True, "virtualNetworkRules": rules})
        self.assertEqual(len(api.calls), 1)
        self.assertEqual(api.writes, [])

    def selected_api(self):
        api = NetworkApi()
        api.account["properties"].update(
            publicNetworkAccess="Enabled", isVirtualNetworkFilterEnabled=True,
            virtualNetworkRules=[{"id": "/subscriptions/test/subnets/service-endpoint"}],
            ipRules=[{"ipAddressOrRange": "20.0.0.0/24"}],
            networkAclBypass="AzureServices",
            capabilities=[{"name": "EnableFabricNetworkAclBypass"}],
            networkAclBypassResourceIds=[
                f"/tenants/{GUID}/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/Fabric/providers/Microsoft.Fabric/workspaces/{self.config['workspaceId']}"
            ],
        )
        return api

    def test_selected_entrypoints_preserve_prepared_network_rules(self):
        for network in (SelectedNetwork(), NspNetwork("Learning", selected=True), NspNetwork("Enforced", selected=True)):
            with self.subTest(network=type(network).__name__), TemporaryDirectory() as folder:
                config = self.config | {"networkStateFile": str(Path(folder) / "state.local.json")}
                api = self.selected_api()
                before = copy.deepcopy(api.account["properties"])
                run(config, api, True, network)
                self.assertEqual(api.writes, [])
                run(config, api, network=network)
                self.assertEqual(api.account["properties"], before)
                self.assertFalse(any(c[0] == "PATCH" for c in api.writes))
                if isinstance(network, SelectedNetwork):
                    self.assertFalse(any("/networkSecurityPerimeters/" in c[1] for c in api.writes))

    def test_selected_preflight_rejects_missing_network_or_trust_without_writes(self):
        for change in (
            {"publicNetworkAccess": "Disabled"},
            {"virtualNetworkRules": []},
            {"ipRules": []},
            {"networkAclBypass": "None"},
            {"networkAclBypassResourceIds": []},
            {"privateEndpointConnections": [{"id": "existing-private-endpoint"}]},
        ):
            with self.subTest(change=change):
                api = self.selected_api()
                api.account["properties"].update(change)
                with self.assertRaises(ValueError):
                    run(self.config, api, network=SelectedNetwork())
                self.assertEqual(api.writes, [])

    def private_api(self):
        api = self.selected_api()
        api.account["properties"].update(
            publicNetworkAccess="Disabled",
            isVirtualNetworkFilterEnabled=False,
            virtualNetworkRules=[],
            ipRules=[],
            privateEndpointConnections=[{"properties": {
                "privateLinkServiceConnectionState": {"status": "Approved"},
            }}],
        )
        return api

    def test_private_transition_preserves_account_and_restores_only_failed_association(self):
        for succeeded in (True, False):
            with self.subTest(succeeded=succeeded), TemporaryDirectory() as folder:
                config = self.config | {"networkStateFile": str(Path(folder) / "state.local.json")}
                api = self.private_api()
                before = copy.deepcopy(api.account["properties"])
                network = NspNetwork("Learning", private_endpoint=True)
                run(config, api, True, network)
                self.assertEqual(api.writes, [])
                self.assertFalse(Path(config["networkStateFile"]).exists())
                api.fail_connection = not succeeded
                if succeeded:
                    run(config, api, network=network)
                    self.assertEqual(api.configurations[0]["properties"]["resourceAssociation"]["accessMode"], "Learning")
                else:
                    with self.assertRaises(ApiError):
                        run(config, api, network=network)
                    self.assertEqual(api.configurations, [])
                self.assertEqual(api.account["properties"], before)
                self.assertFalse(any(c[0] == "PATCH" for c in api.writes))

    def test_secured_no_association_preserves_network_on_success_and_failure(self):
        for succeeded in (True, False):
            with self.subTest(succeeded=succeeded), TemporaryDirectory() as folder:
                config = self.config | {"networkStateFile": str(Path(folder) / "state.local.json")}
                api = self.private_api()
                api.account["properties"]["publicNetworkAccess"] = "SecuredByPerimeter"
                before = copy.deepcopy(api.account["properties"])
                run(config, api, True, SecuredNetwork())
                self.assertEqual(api.writes, [])
                self.assertFalse(Path(config["networkStateFile"]).exists())
                api.fail_connection = not succeeded
                if succeeded:
                    run(config, api, network=SecuredNetwork())
                else:
                    with self.assertRaises(ApiError):
                        run(config, api, network=SecuredNetwork())
                self.assertEqual(api.account["properties"], before)
                self.assertFalse(any("/networkSecurityPerimeters/" in c[1] or c[0] == "PATCH" for c in api.writes))

    def test_secured_no_association_rejects_wrong_mode_endpoint_trust_and_association(self):
        for conflict in ("mode", "endpoint", "trust", "association"):
            with self.subTest(conflict=conflict):
                api = self.private_api()
                api.account["properties"]["publicNetworkAccess"] = "SecuredByPerimeter"
                if conflict == "mode":
                    api.account["properties"]["publicNetworkAccess"] = "Disabled"
                elif conflict == "endpoint":
                    api.account["properties"]["privateEndpointConnections"] = []
                elif conflict == "trust":
                    api.account["properties"]["networkAclBypassResourceIds"] = []
                else:
                    api.existing_association("Learning")
                with self.assertRaises(ValueError):
                    run(self.config, api, network=SecuredNetwork())
                self.assertEqual(api.writes, [])

    def test_private_transition_requires_disabled_approved_endpoint_and_exact_trust(self):
        for change in (
            {"publicNetworkAccess": "Enabled"},
            {"privateEndpointConnections": []},
            {"privateEndpointConnections": [{"properties": {
                "privateLinkServiceConnectionState": {"status": "Pending"},
            }}]},
            {"networkAclBypassResourceIds": []},
            {"capabilities": []},
        ):
            with self.subTest(change=change):
                api = self.private_api()
                api.account["properties"].update(change)
                with self.assertRaises(ValueError):
                    run(self.config, api, network=NspNetwork("Learning", private_endpoint=True))
                self.assertEqual(api.writes, [])

    def test_fabric_tag_scenarios_create_exact_policy_and_keep_account_settings(self):
        for access, mode in (("Disabled", "Enforced"), ("SecuredByPerimeter", "Learning"), ("SecuredByPerimeter", "Enforced")):
            with self.subTest(access=access, mode=mode), TemporaryDirectory() as folder:
                config = self.config | {"networkStateFile": str(Path(folder) / "state.local.json")}
                api = self.private_api()
                api.account["properties"]["publicNetworkAccess"] = access
                before = copy.deepcopy(api.account["properties"])
                network = NspNetwork(mode, fabric_access=access)
                run(config, api, True, network)
                self.assertEqual(api.writes, [])
                self.assertFalse(Path(config["networkStateFile"]).exists())
                run(config, api, network=network)
                rules = api.items(ARM + PROFILE + "/accessRules")
                self.assertEqual(len(rules), 3)
                self.assertEqual(sorted(rule["properties"]["serviceTags"][0] for rule in rules), sorted(api.supported_tags))
                self.assertTrue(network.matches(api.configurations[0]))
                self.assertEqual(api.account["properties"], before)
                self.assertFalse(any(c[0] == "PATCH" for c in api.writes))

    def test_fabric_tag_policy_rejects_missing_tags_and_broad_or_partial_existing_rules(self):
        for conflict in ("unsupported", "empty", "wrong-region", "broad", "outbound"):
            with self.subTest(conflict=conflict):
                api = self.private_api()
                api.existing_association("Enforced")
                rules = [{"properties": {"direction": "Inbound", "serviceTags": [tag]}} for tag in api.supported_tags]
                if conflict == "unsupported":
                    api.supported_tags = ["PowerQueryOnline"]
                elif conflict == "empty":
                    rules = []
                elif conflict == "wrong-region":
                    rules[0]["properties"]["serviceTags"] = ["DataFactory.EastUS"]
                elif conflict == "broad":
                    rules[0]["properties"]["addressPrefixes"] = ["0.0.0.0/0"]
                else:
                    rules[0]["properties"]["direction"] = "Outbound"
                api.profile_rules = rules
                api.configurations[0]["properties"]["profile"]["accessRules"] = rules
                with self.assertRaises(ValueError):
                    run(self.config, api, network=NspNetwork("Enforced", fabric_access="Disabled"))
                self.assertEqual(api.writes, [])

    def test_fabric_tag_failure_preserves_rules_and_never_removes_reused_association(self):
        api = self.private_api()
        network = NspNetwork("Enforced", fabric_access="Disabled")
        api.fail_connection = True
        with self.assertRaises(ApiError):
            run(self.config, api, network=network)
        self.assertEqual(api.configurations, [])
        self.assertEqual(len(api.items(ARM + PROFILE + "/accessRules")), 3)
        api.existing_association("Enforced")
        api.configurations[0]["properties"]["profile"]["accessRules"] = api.items(ARM + PROFILE + "/accessRules")
        config = self.config | {"networkStateFile": str(Path(self.config["networkStateFile"]).with_name("reused.local.json"))}
        before = len(api.writes)
        with self.assertRaises(ApiError):
            run(config, api, network=NspNetwork("Enforced", fabric_access="Disabled"))
        self.assertFalse(any("/networkSecurityPerimeters/" in c[1] for c in api.writes[before:]))

    def test_nsp_success_retains_requested_mode_and_failure_removes_only_new_association(self):
        for succeeded, mode in ((True, "Learning"), (False, "Enforced")):
            with self.subTest(succeeded=succeeded), TemporaryDirectory() as folder:
                config = self.config | {"networkStateFile": str(Path(folder) / "state.local.json")}
                api = NetworkApi()
                api.fail_connection = not succeeded
                if succeeded:
                    run(config, api, network=NspNetwork(mode))
                else:
                    with self.assertRaises(ApiError):
                        run(config, api, network=NspNetwork(mode))
                self.assertIn(ARM + NSP, api.resources)
                self.assertIn(ARM + PROFILE, api.resources)
                deletes = [c[1] for c in api.writes if c[0] == "DELETE"]
                self.assertEqual(len(deletes), 0 if succeeded else 1)
                if succeeded:
                    self.assertEqual(api.configurations[0]["properties"]["resourceAssociation"]["accessMode"], mode)
                else:
                    self.assertIn("/resourceAssociations/", deletes[0])
                    self.assertEqual(api.configurations, [])

    def test_nsp_failure_does_not_remove_reused_association(self):
        api = NetworkApi()
        api.existing_association()
        api.fail_connection = True
        with self.assertRaises(ApiError):
            run(self.config, api, network=NspNetwork("Enforced"))
        self.assertFalse(any(c[0] == "DELETE" for c in api.writes))
        self.assertIn(ARM + NSP + "/resourceAssociations/existing", api.resources)

    def test_nsp_conflicts_and_existing_recovery_file_fail_before_mutation(self):
        for conflict in ("mode", "rules", "journal"):
            with self.subTest(conflict=conflict):
                api = NetworkApi()
                api.existing_association("Learning" if conflict == "mode" else "Enforced")
                if conflict == "rules":
                    api.profile_rules = [{"name": "existing-allow"}]
                if conflict == "journal":
                    Path(self.config["networkStateFile"]).write_text("preserve", encoding="utf-8")
                with self.assertRaises(ValueError):
                    run(self.config, api, network=NspNetwork("Enforced"))
                self.assertEqual(api.writes, [])

    def test_firewall_restores_on_success_and_connection_failure(self):
        for succeeded in (True, False):
            with self.subTest(succeeded=succeeded), TemporaryDirectory() as folder:
                config = self.config | {"networkStateFile": str(Path(folder) / "state.local.json")}
                api = NetworkApi(True)
                original = copy.deepcopy(api.account["properties"])
                api.fail_connection = not succeeded
                if succeeded:
                    run(config, api, network=FirewallNetwork())
                else:
                    with self.assertRaises(ApiError):
                        run(config, api, network=FirewallNetwork())
                for key in ("publicNetworkAccess", "ipRules", "virtualNetworkRules", "isVirtualNetworkFilterEnabled", "backupPolicy", "disableLocalAuth"):
                    self.assertEqual(api.account["properties"][key], original[key])
                self.assertEqual(api.account["properties"]["networkAclBypass"], "AzureServices")
                writes = api.writes
                temporary = next(c[2]["properties"] for c in writes if c[0] == "PATCH" and c[2]["properties"].get("publicNetworkAccess") == "Enabled")
                self.assertEqual({r["ipAddressOrRange"] for r in temporary["ipRules"]}, {f"20.0.{i}.0/24" for i in range(4)})
                restore_index = next(i for i, c in enumerate(writes) if c[0] == "PATCH" and c[2]["properties"].get("publicNetworkAccess") == "Disabled")
                if succeeded:
                    stop_index = next(i for i, c in enumerate(writes) if c[1].endswith("/stopMirroring"))
                    self.assertLess(restore_index, stop_index)
                    self.assertEqual(sum(c[1].endswith("/startMirroring") for c in writes), 2)
                self.assertFalse(any(c[0] == "DELETE" for c in writes))
                self.assertIn("restored", json.loads(Path(config["networkStateFile"]).read_text())["status"])

    def test_explicit_role_name_reuses_compatible_role_without_overwriting_default(self):
        api = NetworkApi()
        api.collections["sqlRoleDefinitions"] = [
            {"id": SCOPE + "/sqlRoleDefinitions/legacy", "properties": {"roleName": "FabricMirroringRole"}},
            {"id": SCOPE + "/sqlRoleDefinitions/custom", "properties": {
                "roleName": "ExistingAnalyticsRole", "assignableScopes": [SCOPE],
                "permissions": [{"dataActions": sorted(ACTIONS)}],
            }},
        ]
        run(self.config | {"mirroringRoleName": "ExistingAnalyticsRole"}, api, network=NspNetwork("Learning"))
        self.assertFalse(any("/sqlRoleDefinitions/" in c[1] for c in api.writes))


if __name__ == "__main__":
    unittest.main()
