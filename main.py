import base64
import http.client
import json
import os
import re
import sys
from collections.abc import Mapping
from dataclasses import dataclass
from datetime import datetime
from decimal import Decimal, InvalidOperation
from types import MappingProxyType
from urllib.parse import urlsplit
from zoneinfo import ZoneInfo


METADATA_URL = (
    "http://metadata.google.internal/computeMetadata/v1/"
    "instance/service-accounts/default/token"
)
PACIFIC = ZoneInfo("America/Los_Angeles")
MAX_BODY_BYTES = 64 * 1024
PROJECT_ID_PATTERN = re.compile(r"[a-z][a-z0-9-]{4,28}[a-z0-9]")
BUDGET_ID_PATTERN = re.compile(r"[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}", re.I | re.ASCII)


def unique_json_object(pairs):
    result = {}
    for key, value in pairs:
        key = key.lower()
        if key in result:
            raise ValueError(f"Duplicate budget ID in BUDGET_PROJECTS: {key}")
        result[key] = value
    return result


@dataclass(frozen=True)
class Config:
    admin_project: str
    billing_account_id: str
    projects_by_budget: Mapping[str, str]
    subscription: str
    dry_run: bool
    admin_budget_id: str = ""

    @classmethod
    def from_env(cls, env):
        admin = env.get("ADMIN_PROJECT", "")
        account = env.get("BILLING_ACCOUNT_ID", "")
        admin_budget = env.get("ADMIN_BUDGET_ID", "").lower()
        subscription = env.get("PUSH_SUBSCRIPTION", "")
        dry_run = env.get("DRY_RUN", "true")
        if not PROJECT_ID_PATTERN.fullmatch(admin):
            raise ValueError("ADMIN_PROJECT must be a Google Cloud project ID")
        if admin_budget and not BUDGET_ID_PATTERN.fullmatch(admin_budget):
            raise ValueError("Invalid ADMIN_BUDGET_ID")
        if "BUDGET_PROJECTS" in env:
            projects = json.loads(env["BUDGET_PROJECTS"], object_pairs_hook=unique_json_object)
            if not isinstance(projects, dict):
                raise ValueError("BUDGET_PROJECTS must be a JSON object")
        else:
            projects = {env.get("BUDGET_ID", "").lower(): env.get("TARGET_PROJECT", "")}
        for budget, project in projects.items():
            if not BUDGET_ID_PATTERN.fullmatch(budget):
                raise ValueError("Invalid budget ID in BUDGET_PROJECTS or BUDGET_ID")
            if not isinstance(project, str) or not PROJECT_ID_PATTERN.fullmatch(project):
                raise ValueError("Budget targets must be Google Cloud project IDs")
            if project == admin or budget == admin_budget:
                raise ValueError("The administrative project and budget must not be monitored targets")
        if (
            not re.fullmatch(r"[A-Z0-9]{6}(?:-[A-Z0-9]{6}){2}", account)
            or not re.fullmatch(r"[a-zA-Z][a-zA-Z0-9_-]{2,254}", subscription)
            or dry_run not in {"true", "false"}
        ):
            raise ValueError("Invalid BILLING_ACCOUNT_ID, PUSH_SUBSCRIPTION or DRY_RUN")
        return cls(
            admin, account, MappingProxyType(projects),
            f"projects/{admin}/subscriptions/{subscription}", dry_run == "true", admin_budget,
        )


def request_json(url, method, headers, body=None):
    endpoint = urlsplit(url)
    connection_type = http.client.HTTPSConnection if endpoint.scheme == "https" else http.client.HTTPConnection
    connection = connection_type(endpoint.hostname, timeout=5)
    try:
        connection.request(method, endpoint.path, body, headers)
        response = connection.getresponse()
        if not 200 <= response.status < 300:
            raise RuntimeError(f"{method} {endpoint.hostname} returned HTTP {response.status}")
        result = json.load(response)
        if not isinstance(result, dict):
            raise RuntimeError(f"{method} {endpoint.hostname} returned an invalid response")
        return result
    finally:
        connection.close()


def process_notification(envelope, config, api, now):
    message = envelope.get("message")
    attributes = message.get("attributes") if isinstance(message, dict) else None
    if (
        envelope.get("subscription") != config.subscription
        or not isinstance(attributes, dict)
        or attributes.get("billingAccountId") != config.billing_account_id
        or attributes.get("schemaVersion") != "1.0"
    ):
        return {"event": "ignored_source"}

    budget_id = attributes.get("budgetId")
    if not isinstance(budget_id, str):
        return {"event": "ignored_source"}
    budget_id = budget_id.lower()
    project = config.projects_by_budget.get(budget_id)
    if not project or project == config.admin_project or budget_id == config.admin_budget_id:
        return {"event": "ignored_source"}

    message_id = message.get("messageId")
    invalid = {"event": "invalid_message", "messageId": message_id, "project": project}
    try:
        payload = base64.b64decode(message["data"], validate=True)
        budget = json.loads(payload, parse_int=Decimal, parse_float=Decimal)
        period = budget["costIntervalStart"]
        start = datetime.fromisoformat(period)
        cost = budget["costAmount"]
        limit = budget["budgetAmount"]
    except (KeyError, TypeError, ValueError, InvalidOperation, RecursionError):
        return invalid
    if (
        start.tzinfo is None or start.day != 1
        or not isinstance(cost, Decimal) or not cost.is_finite()
        or not isinstance(limit, Decimal) or not limit.is_finite() or limit <= 0
    ):
        return invalid

    details = {
        "messageId": message_id,
        "project": project,
        "costAmount": str(cost),
        "budgetAmount": str(limit),
        "costIntervalStart": period,
        "currencyCode": budget.get("currencyCode"),
    }
    current = now.astimezone(PACIFIC)
    if (start.year, start.month) != (current.year, current.month):
        return {"event": "ignored_period", **details}
    if cost <= limit:
        return {"event": "within_budget", **details}

    token = api(METADATA_URL, "GET", {"Metadata-Flavor": "Google"}).get("access_token")
    if not isinstance(token, str) or not token:
        raise RuntimeError("Metadata response has no access token")

    url = f"https://cloudbilling.googleapis.com/v1/projects/{project}/billingInfo"
    headers = {"Authorization": f"Bearer {token}", "Content-Type": "application/json"}
    billing = api(url, "GET", headers)
    account = billing.get("billingAccountName")
    if not account:
        return {"event": "already_unlinked", **details}
    if account != f"billingAccounts/{config.billing_account_id}":
        return {"event": "billing_account_changed", **details}
    if config.dry_run or attributes.get("testOnly") == "true":
        return {"event": "would_unlink", **details}

    result = api(url, "PUT", headers, json.dumps({"billingAccountName": ""}))
    if result.get("billingAccountName") or result.get("billingEnabled") is True:
        raise RuntimeError("Cloud Billing API did not confirm unlinking")
    return {"event": "billing_unlinked", **details}


def read_envelope(environ):
    try:
        raw_length = environ.get("CONTENT_LENGTH")
        length = int(raw_length) if raw_length else MAX_BODY_BYTES + 1
        if raw_length and not 0 < length <= MAX_BODY_BYTES:
            return None
        body = environ["wsgi.input"].read(length)
        if len(body) > MAX_BODY_BYTES:
            return None
        envelope = json.loads(body)
    except (ValueError, RecursionError):
        return None
    return envelope if isinstance(envelope, dict) else None


def create_app(config=None, api=request_json):
    if config is None:
        config = Config.from_env(os.environ)

    def app(environ, start_response):
        empty_error_headers = [("Content-Type", "text/plain"), ("Content-Length", "0")]
        if environ["REQUEST_METHOD"] != "POST" or environ["PATH_INFO"] != "/pubsub":
            start_response("404 Not Found", empty_error_headers)
            return []

        message_id = None
        try:
            envelope = read_envelope(environ)
            if envelope is None:
                decision = {"event": "invalid_message"}
            else:
                message = envelope.get("message")
                if isinstance(message, dict):
                    message_id = message.get("messageId")
                decision = process_notification(envelope, config, api, datetime.now(PACIFIC))
            warnings = {"invalid_message", "billing_account_changed", "billing_unlinked"}
            severity = "WARNING" if decision["event"] in warnings else "INFO"
            print(json.dumps({"severity": severity, **decision}))
            start_response("204 No Content", [])
        except Exception as error:
            print(json.dumps({
                "severity": "ERROR", "event": "processing_failed",
                "messageId": message_id, "error": str(error),
            }), file=sys.stderr)
            start_response("503 Service Unavailable", empty_error_headers)
        return []

    return app
