import base64
import json
import unittest
from contextlib import redirect_stderr, redirect_stdout
from dataclasses import replace
from datetime import datetime
from io import BytesIO, StringIO
from unittest.mock import patch
from wsgiref.util import setup_testing_defaults
from wsgiref.validate import validator

from main import METADATA_URL, PACIFIC, Config, create_app, process_notification, request_json


ENV = {
    "ADMIN_PROJECT": "admin-project",
    "TARGET_PROJECT": "workload-project",
    "BILLING_ACCOUNT_ID": "ABCDEF-123456-XYZ789",
    "BUDGET_ID": "de72f49d-779b-4945-a127-4d6ce8def0bb",
    "PUSH_SUBSCRIPTION": "billing-guard-push",
    "DRY_RUN": "false",
}
CONFIG = Config.from_env(ENV)
NOW = datetime.fromisoformat("2026-03-01T07:59:59Z")
LINKED = f"billingAccounts/{CONFIG.billing_account_id}"


def notification(data=None, attributes=None):
    budget = {
        "costAmount": 51, "budgetAmount": 50, "currencyCode": "PLN",
        "costIntervalStart": "2026-02-01T08:00:00Z", **(data or {}),
    }
    return {
        "subscription": CONFIG.subscription,
        "message": {
            "messageId": "123",
            "attributes": {
                "billingAccountId": CONFIG.billing_account_id,
                "budgetId": ENV["BUDGET_ID"],
                "schemaVersion": "1.0",
                **(attributes or {}),
            },
            "data": base64.b64encode(json.dumps(budget).encode()).decode(),
        },
    }


class FakeBilling:
    def __init__(self, account=LINKED, fail_put=False):
        self.account = account
        self.fail_put = fail_put
        self.calls = []

    def __call__(self, url, method, headers, body=None):
        self.calls.append((method, url, headers, body))
        if url == METADATA_URL:
            return {"access_token": "test-token"}
        if method == "PUT":
            if self.fail_put:
                raise RuntimeError("PUT cloudbilling.googleapis.com returned HTTP 503")
            self.account = ""
        return {"billingAccountName": self.account, "billingEnabled": bool(self.account)}


class BudgetGuardTests(unittest.TestCase):
    def test_selects_target_project_from_budget_id(self):
        second_budget = "a29218d2-8f5e-46ed-9778-c60a4d487201"
        projects = {ENV["BUDGET_ID"]: ENV["TARGET_PROJECT"], second_budget: "second-project"}
        config = Config.from_env({**ENV, "BUDGET_PROJECTS": json.dumps(projects)})
        for budget_id, project in projects.items():
            with self.subTest(budget_id=budget_id):
                api = FakeBilling()
                decision = process_notification(notification(attributes={"budgetId": budget_id}), config, api, NOW)
                self.assertEqual(decision["event"], "billing_unlinked")
                self.assertEqual(decision["project"], project)
                url = f"https://cloudbilling.googleapis.com/v1/projects/{project}/billingInfo"
                self.assertEqual([(method, target) for method, target, *_ in api.calls], [
                    ("GET", METADATA_URL), ("GET", url), ("PUT", url),
                ])

    def test_configuration_rejects_administrative_project_or_budget(self):
        budget_id = ENV["BUDGET_ID"]
        configurations = (
            {"TARGET_PROJECT": ENV["ADMIN_PROJECT"]},
            {"BUDGET_PROJECTS": json.dumps({budget_id: ENV["ADMIN_PROJECT"]})},
            {"BUDGET_PROJECTS": json.dumps({budget_id: ENV["TARGET_PROJECT"]}),
             "ADMIN_BUDGET_ID": budget_id.upper()},
        )
        for overrides in configurations:
            with self.subTest(overrides=overrides):
                with self.assertRaisesRegex(ValueError, "administrative"):
                    Config.from_env({**ENV, **overrides})

    def test_protected_targets_cannot_call_billing_at_runtime(self):
        api = FakeBilling()
        for config in (replace(CONFIG, admin_project=ENV["TARGET_PROJECT"]),
                       replace(CONFIG, admin_budget_id=ENV["BUDGET_ID"])):
            self.assertEqual(process_notification(notification(), config, api, NOW)["event"], "ignored_source")
        self.assertEqual(api.calls, [])

    def test_invalid_budget_map_does_not_fall_back_to_legacy_settings(self):
        budget_id = ENV["BUDGET_ID"]
        for mapping in ("", "[]", json.dumps({budget_id: []}),
                        f'{{"{budget_id}":"first-project","{budget_id.upper()}":"second-project"}}'):
            with self.subTest(mapping=mapping):
                with self.assertRaises(ValueError):
                    Config.from_env({**ENV, "BUDGET_PROJECTS": mapping})

    def test_empty_budget_map_ignores_all_notifications(self):
        config = Config.from_env({**ENV, "BUDGET_PROJECTS": "{}"})
        api = FakeBilling()
        self.assertEqual(process_notification(notification(), config, api, NOW)["event"], "ignored_source")
        self.assertEqual(api.calls, [])

    def test_detaches_configured_project_once_on_redelivery(self):
        api = FakeBilling()
        self.assertEqual(process_notification(notification(), CONFIG, api, NOW)["event"], "billing_unlinked")
        self.assertEqual(process_notification(notification(), CONFIG, api, NOW)["event"], "already_unlinked")
        updates = [call for call in api.calls if call[0] == "PUT"]
        self.assertEqual(len(updates), 1)
        _, url, headers, body = updates[0]
        self.assertEqual(url, "https://cloudbilling.googleapis.com/v1/projects/workload-project/billingInfo")
        self.assertEqual(headers["Authorization"], "Bearer test-token")
        self.assertEqual(json.loads(body), {"billingAccountName": ""})
        self.assertEqual(api.calls[0][2], {"Metadata-Flavor": "Google"})

    def test_equal_or_lower_spend_and_forecasts_never_act(self):
        api = FakeBilling()
        for cost in (49, 50):
            message = notification({"costAmount": cost, "forecastThresholdExceeded": 1})
            self.assertEqual(process_notification(message, CONFIG, api, NOW)["event"], "within_budget")
        self.assertEqual(api.calls, [])

    def test_invalid_sources_amounts_and_periods_are_acknowledged(self):
        api = FakeBilling()
        cases = [
            (notification(attributes={"budgetId": "other"}), "ignored_source"),
            (notification(attributes={"budgetId": []}), "ignored_source"),
            (notification(attributes={"billingAccountId": "other"}), "ignored_source"),
            ({**notification(), "subscription": "other"}, "ignored_source"),
            (notification({"costAmount": "100"}), "invalid_message"),
            (notification({"costAmount": True}), "invalid_message"),
            (notification({"budgetAmount": 0}), "invalid_message"),
            (notification({"costIntervalStart": "2026-01-01T08:00:00Z"}), "ignored_period"),
            (notification({"costIntervalStart": "2026-03-01T08:00:00Z"}), "ignored_period"),
        ]
        for message, event in cases:
            with self.subTest(event=event, message=message):
                self.assertEqual(process_notification(message, CONFIG, api, NOW)["event"], event)
        self.assertEqual(api.calls, [])

    def test_simulations_read_without_writing(self):
        api = FakeBilling()
        self.assertTrue(Config.from_env({key: value for key, value in ENV.items() if key != "DRY_RUN"}).dry_run)
        simulated = replace(CONFIG, dry_run=True)
        self.assertEqual(process_notification(notification(), simulated, api, NOW)["event"], "would_unlink")
        sample = notification(attributes={"testOnly": "true"})
        self.assertEqual(process_notification(sample, CONFIG, api, NOW)["event"], "would_unlink")
        self.assertEqual([method for method, *_ in api.calls], ["GET", "GET", "GET", "GET"])

    def test_different_billing_account_is_preserved(self):
        api = FakeBilling("billingAccounts/OTHER")
        self.assertEqual(process_notification(notification(), CONFIG, api, NOW)["event"], "billing_account_changed")
        self.assertEqual([method for method, *_ in api.calls], ["GET", "GET"])

    def test_wsgi_acknowledges_messages_and_retries_api_failure(self):
        app = validator(create_app(CONFIG, FakeBilling(fail_put=True)))
        period = datetime.now(PACIFIC).strftime("%Y-%m-01T08:00:00Z")

        def send(method, body):
            status_codes = []
            environ = {
                "REQUEST_METHOD": method, "PATH_INFO": "/pubsub", "SCRIPT_NAME": "", "QUERY_STRING": "",
                "CONTENT_LENGTH": str(len(body)), "wsgi.input": BytesIO(body),
            }
            setup_testing_defaults(environ)
            response = app(environ, lambda status, _headers, _exc_info=None: status_codes.append(status.split()[0]))
            try:
                self.assertEqual(list(response), [])
            finally:
                response.close()
            return status_codes[0]

        with redirect_stdout(StringIO()), redirect_stderr(StringIO()):
            self.assertEqual(send("GET", b""), "404")
            self.assertEqual(send("POST", b"invalid"), "204")
            self.assertEqual(send("POST", b"x" * (64 * 1024 + 1)), "204")
            for cost, status in ((50, "204"), (51, "503")):
                body = json.dumps(notification({"costIntervalStart": period, "costAmount": cost})).encode()
                self.assertEqual(send("POST", body), status)

    @patch("main.http.client.HTTPSConnection")
    def test_api_client_sends_path_and_rejects_non_success(self, connect):
        connection = connect.return_value
        response = connection.getresponse.return_value
        response.status = 302
        with self.assertRaisesRegex(RuntimeError, "HTTP 302"):
            request_json("https://cloudbilling.googleapis.com/v1/projects/test/billingInfo", "GET", {})
        connect.assert_called_once_with("cloudbilling.googleapis.com", timeout=5)
        connection.request.assert_called_once_with("GET", "/v1/projects/test/billingInfo", None, {})
        connection.close.assert_called_once()
