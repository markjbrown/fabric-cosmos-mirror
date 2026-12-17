"""Offline contract tests: never acquire real tokens or modify cloud resources."""

import base64
import copy
import sys
import json
from pathlib import Path
from tempfile import TemporaryDirectory
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch

import requests

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "python"))
import public_workspace_identity as sample
import shared
GUID = "11111111-1111-1111-1111-111111111111"
CONFIG = dict(subscriptionId=GUID, resourceGroup="test-rg", accountName="test-account",
              database="Test", containers=[], workspaceId=GUID, mirrorName="TestMirror",
              connectionName="TestConnection", fabricApiBase="https://api.fabric.microsoft.com/v1")
SCOPE = f"/subscriptions/{GUID}/resourceGroups/test-rg/providers/Microsoft.DocumentDB/databaseAccounts/test-account"
ACCOUNT = dict(kind="GlobalDocumentDB", location="westus2", properties=dict(
    documentEndpoint="https://test-account.documents.azure.com:443/",
    publicNetworkAccess="Enabled", capabilities=[], ipRules=[],
    provisioningState="Succeeded", backupPolicy=dict(type="Continuous", migrationState=None,
        continuousModeProperties=dict(tier="Continuous30Days"))))
WORKSPACE = dict(capacityId=GUID, capacityRegion="West Central US",
                 workspaceIdentity=dict(servicePrincipalId=GUID))


def response(status=200, data=None, headers=None):
    r = requests.Response()
    r.status_code = status
    r._content = json.dumps(data or {}).encode()
    r.headers.update(headers or {})
    return r


class FakeApi:
    base = CONFIG["fabricApiBase"]

    def __init__(self):
        self.account = copy.deepcopy(ACCOUNT)
        self.workspace = copy.deepcopy(WORKSPACE)
        self.collections = dict(containers=[dict(name="Orders"), dict(name="Customers")],
                                mirroredDatabases=[], connections=[], sqlRoleDefinitions=[],
                                sqlRoleAssignments=[])
        self.calls = []
        self.start_error = None

    def request(self, method, url, body=None):
        self.calls.append((method, url, body))
        path = url.split("?")[0]
        tail = path.split("/")[-1]
        if method == "GET":
            if tail == "test-account":
                return self.account
            if tail == GUID:
                return self.workspace
            if tail == "Test":
                return {}
        if method == "PATCH":
            self.account["properties"]["backupPolicy"] = body["properties"]["backupPolicy"]
            return {}
        if method == "PUT":
            return dict(id=path.removeprefix(sample.ARM))
        if method == "POST":
            if tail in ("connections", "mirroredDatabases"):
                return dict(id=GUID)
            if tail == "startMirroring":
                if self.start_error:
                    error, self.start_error = self.start_error, None
                    raise error
                return {}
            if tail == "getMirroringStatus":
                return dict(status="Running")
            if tail == "getTablesMirroringStatus":
                return dict(data=[dict(status="Replicating", processedRows=10)])
        raise AssertionError(f"Unexpected request: {method} {url}")

    def items(self, url):
        self.calls.append(("GET", url, None))
        return copy.deepcopy(self.collections[url.split("?")[0].split("/")[-1]])

    @property
    def writes(self):
        return [c for c in self.calls if c[0] != "GET"]


class ConfigTests(unittest.TestCase):
    def load(self, changes):
        with TemporaryDirectory() as folder:
            path = Path(folder) / "config.json"
            path.write_text(json.dumps(CONFIG | changes), encoding="utf-8-sig")
            return sample.load_config(str(path))

    def test_defaults_and_optional_container_selection(self):
        self.assertEqual(self.load({})["containers"], [])
        self.assertEqual(self.load(dict(containers=["Orders", "Customers"]))["containers"],
                         ["Orders", "Customers"])

    def test_rejects_invalid_inputs(self):
        for change in [dict(database=""), dict(accountName="invalid/account"),
                       dict(workspaceId="not-an-id"), dict(containers=["Orders", "Orders"]),
                       dict(containers="Orders"), dict(containers=[{}]),
                       dict(fabricApiBase="http://api.fabric.microsoft.com/v1"),
                       dict(fabricApiBase="https://evil.example/v1"),
                       dict(fabricApiBase="https://api.fabric.microsoft.com.evil.example/v1"),
                       dict(fabricApiBase="https://notfabric.microsoft.com/v1"),
                       dict(fabricApiBase="https://api.fabric.microsoft.com:8443/v1"),
                       dict(fabricApiBase="https://user@api.fabric.microsoft.com/v1"),
                       dict(fabricApiBase="https://api.fabric.microsoft.com/v1?token=test")]:
            with self.subTest(change=change), self.assertRaises((ValueError, TypeError)):
                self.load(change)

    def test_definition_container_shapes_and_platform(self):
        for containers in ([], ["Orders"], ["Orders", "Customers"]):
            body = sample.mirror_body(CONFIG | dict(containers=containers, folderId=GUID), GUID)
            parts = {p["path"]: json.loads(base64.b64decode(p["payload"]))
                     for p in body["definition"]["parts"]}
            self.assertEqual(set(parts), {"mirroring.json", ".platform"})
            self.assertEqual(body["folderId"], GUID)
            props = parts["mirroring.json"]["properties"]
            self.assertEqual(props["source"]["typeProperties"]["connection"], GUID)
            if containers:
                self.assertEqual([t["source"]["typeProperties"]["tableName"]
                                  for t in props["mountedTables"]], containers)
            else:
                self.assertNotIn("mountedTables", props)


class WorkflowTests(unittest.TestCase):
    def setUp(self):
        self.api = FakeApi()
        self.output = patch("builtins.print").start()
        self.addCleanup(patch.stopall)
        patch.object(sample.time, "sleep").start()

    def test_check_only_has_no_writes_even_when_backup_and_roles_missing(self):
        self.api.account["properties"]["backupPolicy"] = dict(type="Periodic")
        sample.run(CONFIG, self.api, True)
        self.assertEqual(self.api.writes, [])

    def test_public_cross_region_is_allowed_preserves_30_day_backup(self):
        sample.run(CONFIG, self.api)
        self.assertFalse(any(c[0] == "PATCH" for c in self.api.writes))
        connection = next(c[2] for c in self.api.writes if c[1].endswith("/connections"))
        self.assertEqual(connection["credentialDetails"]["credentials"],
                         dict(credentialType="WorkspaceIdentity"))
        self.assertFalse(connection["credentialDetails"]["skipTestConnection"])
        assignments = [c[2]["properties"] for c in self.api.writes if "/sqlRoleAssignments/" in c[1]]
        self.assertEqual(len(assignments), 2)
        self.assertTrue(all(a["principalId"] == GUID and a["scope"] == SCOPE for a in assignments))

    def test_periodic_backup_is_migrated(self):
        self.api.account["properties"]["backupPolicy"] = dict(type="Periodic")
        sample.run(CONFIG, self.api)
        writes = self.api.writes
        self.assertEqual(writes[0][0], "PATCH")
        self.assertEqual(writes[0][2]["properties"]["backupPolicy"]["continuousModeProperties"]["tier"],
                         "Continuous7Days")

    def test_existing_migration_is_waited_for_not_restarted(self):
        self.api.account["properties"]["backupPolicy"] = dict(
            type="Periodic", migrationState=dict(status="InProgress"))
        original = self.api.request
        reads = 0

        def finish_migration(method, url, body=None):
            nonlocal reads
            if method == "GET" and "test-account?" in url:
                reads += 1
                if reads == 2:
                    self.api.account["properties"]["backupPolicy"] = dict(type="Continuous")
            return original(method, url, body)

        self.api.request = finish_migration
        sample.run(CONFIG, self.api)
        self.assertFalse(any(c[0] == "PATCH" for c in self.api.writes))

    def test_preflight_errors_never_write(self):
        cases = [
            ("identity", lambda a: a.workspace.update(workspaceIdentity=None)),
            ("same region", lambda a: a.account["properties"].update(publicNetworkAccess="Disabled")),
            ("Multi-region", lambda a: a.account["properties"].update(enableMultipleWriteLocations=True)),
            ("NoSQL", lambda a: a.account.update(kind="MongoDB")),
            ("migration failed", lambda a: a.account["properties"]["backupPolicy"].update(
                migrationState=dict(status="Failed"))),
            ("backup policy", lambda a: a.account["properties"].update(backupPolicy={})),
        ]
        for expected, configure in cases:
            with self.subTest(expected=expected):
                api = FakeApi()
                configure(api)
                with self.assertRaisesRegex(ValueError, expected):
                    sample.run(CONFIG, api)
                self.assertEqual(api.writes, [])

    def test_private_matching_region_still_rejected(self):
        self.api.workspace["capacityRegion"] = "West US 2"
        self.api.account["properties"]["publicNetworkAccess"] = "Disabled"
        with self.assertRaisesRegex(ValueError, "DMTS_InvalidCredentialTypeError"):
            sample.run(CONFIG, self.api)
        self.assertEqual(self.api.writes, [])

    def test_identity_mismatch(self):
        with self.assertRaisesRegex(ValueError, "servicePrincipalId"):
            sample.run(CONFIG | dict(workspaceIdentityId="different"), self.api)
        self.assertEqual(self.api.writes, [])

    def test_missing_container(self):
        with self.assertRaisesRegex(ValueError, "Containers do not exist"):
            sample.run(CONFIG | dict(containers=["Missing"]), self.api)
        self.assertEqual(self.api.writes, [])

    def test_existing_mirror_is_not_overwritten(self):
        self.api.collections["mirroredDatabases"] = [dict(displayName="testmirror")]
        with self.assertRaisesRegex(ValueError, "already exists"):
            sample.run(CONFIG, self.api)
        self.assertEqual(self.api.writes, [])

    def test_mirror_lookup_skips_missing_or_null_display_names(self):
        self.api.collections["mirroredDatabases"] = [dict(displayName=None), {}]
        sample.run(CONFIG, self.api, True)
        self.assertEqual(self.api.writes, [])

    def test_oauth_connection_is_not_reused(self):
        self.api.collections["connections"] = [dict(displayName=CONFIG["connectionName"],
            connectivityType="ShareableCloud", credentialDetails=dict(credentialType="OAuth2"),
            connectionDetails=dict(type="CosmosDB", path=json.dumps(dict(
                host=ACCOUNT["properties"]["documentEndpoint"]))))]
        with self.assertRaisesRegex(ValueError, "different source"):
            sample.run(CONFIG, self.api)
        self.assertEqual(self.api.writes, [])

    def test_existing_roles_assignments_and_connection_are_reused(self):
        rid = SCOPE + "/sqlRoleDefinitions/" + GUID
        self.api.collections["sqlRoleDefinitions"] = [dict(id=rid, properties=dict(
            roleName=sample.ROLE, assignableScopes=[SCOPE],
            permissions=[dict(dataActions=list(sample.ACTIONS))]))]
        self.api.collections["sqlRoleAssignments"] = [dict(properties=dict(
            principalId=GUID, scope=SCOPE, roleDefinitionId=r))
            for r in (rid, SCOPE + "/sqlRoleDefinitions/" + sample.CONTRIBUTOR)]
        self.api.collections["connections"] = [dict(id=GUID, displayName=CONFIG["connectionName"],
            connectivityType="ShareableCloud", credentialDetails=dict(credentialType="WorkspaceIdentity"),
            connectionDetails=dict(type="CosmosDB", path=json.dumps(dict(
                host=ACCOUNT["properties"]["documentEndpoint"]))))]
        sample.run(CONFIG, self.api)
        self.assertTrue(all(c[0] == "POST" and "/connections" not in c[1] for c in self.api.writes))

    def test_conflicting_role_fails_before_backup_migration(self):
        self.api.account["properties"]["backupPolicy"] = dict(type="Periodic")
        for changes in (dict(permissions=[dict(dataActions=[])]), dict(assignableScopes=["/dbs/Test"]),
                        dict(permissions=[dict(dataActions=list(sample.ACTIONS), notDataActions=["*"])])):
            self.api.collections["sqlRoleDefinitions"] = [dict(properties=dict(
                roleName=sample.ROLE, permissions=[dict(dataActions=list(sample.ACTIONS))],
                assignableScopes=[SCOPE]) | changes)]
            with self.assertRaises(ValueError):
                sample.run(CONFIG, self.api)
            self.assertEqual(self.api.writes, [])

    def test_only_initializing_start_error_is_retried(self):
        self.api.start_error = sample.ApiError(response(400, dict(
            errorCode="OperationNotAllowedInCurrentStatus", message="Initializing")))
        sample.run(CONFIG, self.api)
        self.assertEqual(sum(c[1].endswith("/startMirroring") for c in self.api.writes), 2)
        self.api = FakeApi()
        self.api.start_error = sample.ApiError(response(403, dict(message="Forbidden")))
        with self.assertRaises(sample.ApiError):
            sample.run(CONFIG, self.api)
        self.assertEqual(sum(c[1].endswith("/startMirroring") for c in self.api.writes), 1)


class TransportTests(unittest.TestCase):
    def setUp(self):
        with patch.object(shared, "AzureCliCredential") as credential:
            credential.return_value.get_token.return_value = SimpleNamespace(token="test-token")
            self.api = sample.Api(CONFIG["fabricApiBase"])
        self.api.session = Mock()
        self.sleep = patch.object(sample.time, "sleep").start()
        self.addCleanup(patch.stopall)

    def test_no_http_or_unexpected_host(self):
        for url in ("https://evil.example/v1", "http://api.fabric.microsoft.com/v1"):
            with self.assertRaises(ValueError):
                self.api.request("GET", url)
        self.api.session.request.assert_not_called()

    def test_no_redirect_following(self):
        self.api.session.request.return_value = response(302, headers=dict(Location="https://evil.example"))
        with self.assertRaises(sample.ApiError):
            self.api.request("GET", self.api.base)
        self.assertFalse(self.api.session.request.call_args.kwargs["allow_redirects"])

    def test_pagination(self):
        next_url = self.api.base + "/connections?continuationToken=next"
        self.api.session.request.side_effect = [
            response(data=dict(value=[dict(id="one")], continuationUri=next_url)),
            response(data=dict(value=[dict(id="two")]))]
        self.assertEqual(self.api.items(self.api.base + "/connections"),
                         [dict(id="one"), dict(id="two")])

    def test_lro_reads_result_only_after_success(self):
        location = self.api.base + "/operations/" + GUID
        self.api.session.request.side_effect = [
            response(202, headers=dict(Location=location)), response(data=dict(status="Running")),
            response(data=dict(status="Succeeded")), response(data=dict(id=GUID))]
        self.assertEqual(self.api.request("POST", self.api.base, {}), dict(id=GUID))
        self.assertEqual(self.api.session.request.call_args.args, ("GET", location + "/result"))

    def test_failed_lro_is_not_success(self):
        self.api.session.request.side_effect = [
            response(202, headers=dict(Location=self.api.base + "/operations/" + GUID)),
            response(data=dict(status="Failed", error=dict(errorCode="InternalError")))]
        with self.assertRaisesRegex(RuntimeError, "InternalError"):
            self.api.request("POST", self.api.base, {})

    def test_arm_accepted_backup_update_is_left_to_account_polling(self):
        self.api.session.request.return_value = response(202)
        self.assertEqual(self.api.request("PATCH", sample.ARM + SCOPE, {}), {})
        self.assertEqual(self.api.session.request.call_count, 1)

    def test_arm_role_write_polls_status_then_reads_original_resource(self):
        resource = f"{sample.ARM}{SCOPE}/sqlRoleAssignments/{GUID}?api-version={sample.VERSION}"
        status_url = sample.ARM + "/operationsStatus/" + GUID
        self.api.session.request.side_effect = [
            response(202, headers={
                "Azure-AsyncOperation": status_url,
                "Location": sample.ARM + "/operationResults/" + GUID,
            }),
            response(data=dict(status="InProgress")),
            response(data=dict(status="Succeeded")),
            response(data=dict(id=GUID)),
        ]
        self.assertEqual(self.api.request("PUT", resource, {}), dict(id=GUID))
        self.assertEqual([call.args for call in self.api.session.request.call_args_list], [
            ("PUT", resource), ("GET", status_url), ("GET", status_url), ("GET", resource),
        ])

    def test_arm_failed_or_malformed_status_does_not_read_resource(self):
        status_url = sample.ARM + "/operationsStatus/" + GUID
        for operation in (dict(status="Failed"), dict(status="Canceled"), {}):
            with self.subTest(operation=operation):
                self.api.session.request.reset_mock()
                self.api.session.request.side_effect = [
                    response(202, headers={"Azure-AsyncOperation": status_url}),
                    response(data=operation),
                ]
                with self.assertRaises(RuntimeError):
                    self.api.request("PUT", sample.ARM + SCOPE, {})
                self.assertEqual(self.api.session.request.call_count, 2)

    def test_arm_delete_waits_for_completion_without_reading_deleted_resource(self):
        resource = sample.ARM + SCOPE + "/association?api-version=test"
        operation = sample.ARM + "/operationsStatus/" + GUID
        self.api.session.request.side_effect = [
            response(202, headers={"Azure-AsyncOperation": operation}),
            response(data=dict(status="InProgress")),
            response(data=dict(status="Succeeded")),
        ]
        self.assertEqual(self.api.request("DELETE", resource), {})
        self.assertEqual([call.args for call in self.api.session.request.call_args_list], [
            ("DELETE", resource), ("GET", operation), ("GET", operation),
        ])

    def test_arm_missing_status_header_is_reported_without_polling_result(self):
        self.api.session.request.return_value = response(202, headers={
            "Location": sample.ARM + "/operationResults/" + GUID,
        })
        with self.assertRaisesRegex(RuntimeError, "Azure-AsyncOperation"):
            self.api.request("PUT", sample.ARM + SCOPE, {})
        self.assertEqual(self.api.session.request.call_count, 1)

    def test_get_retries_but_create_does_not(self):
        self.api.session.request.side_effect = [response(503), response(data=dict(id=GUID))]
        self.api.request("GET", self.api.base)
        self.assertEqual(self.api.session.request.call_count, 2)
        self.api.session.request.reset_mock()
        self.api.session.request.side_effect = [response(503)]
        with self.assertRaises(sample.ApiError):
            self.api.request("POST", self.api.base, {})
        self.assertEqual(self.api.session.request.call_count, 1)


if __name__ == "__main__":
    unittest.main()
