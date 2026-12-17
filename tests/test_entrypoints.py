"""Regression checks for independently runnable Python scenarios."""
import json
import os
from pathlib import Path
import subprocess
import sys
import unittest


ROOT = Path(__file__).resolve().parents[1]
SCENARIOS = (
    "public_workspace_identity", "private_endpoint_gateway_oauth2",
    "nsp_transition_workspace_identity", "nsp_enforced_workspace_identity",
    "private_endpoint_firewall_workspace_identity",
    "selected_networks_workspace_identity",
    "selected_nsp_transition_workspace_identity",
    "selected_nsp_enforced_workspace_identity",
    "private_nsp_transition_workspace_identity",
    "secured_no_association_workspace_identity",
    "private_nsp_enforced_workspace_identity",
    "secured_nsp_transition_workspace_identity",
    "secured_nsp_enforced_workspace_identity",
)


class EntrypointTests(unittest.TestCase):
    def test_scenario_help_is_available_from_outside_the_repository(self):
        for scenario in SCENARIOS:
            with self.subTest(scenario=scenario):
                result = subprocess.run(
                    [sys.executable, "-B", str(ROOT / "python" / f"{scenario}.py"), "--help"],
                    cwd=ROOT.parent, capture_output=True, text=True, timeout=20,
                )
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn("--config", result.stdout)
                self.assertIn("--check-only", result.stdout)
                if scenario == "private_endpoint_gateway_oauth2":
                    self.assertIn("--step", result.stdout)

    def test_each_scenario_imports_shared_code_without_importing_the_other(self):
        for scenario in SCENARIOS:
            with self.subTest(scenario=scenario):
                others = [name for name in SCENARIOS if name != scenario]
                code = (
                    "import importlib, json, sys; "
                    f"sys.path.insert(0, {str(ROOT / 'python')!r}); "
                    f"importlib.import_module({scenario!r}); "
                    f"print(json.dumps(['shared' in sys.modules, any(n in sys.modules for n in {others!r})]))"
                )
                result = subprocess.run(
                    [sys.executable, "-B", "-c", code],
                    cwd=ROOT.parent, capture_output=True, text=True, timeout=20,
                    env={**os.environ, "PYTHONIOENCODING": "utf-8"},
                )
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(json.loads(result.stdout), [True, False])
