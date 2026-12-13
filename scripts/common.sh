#!/usr/bin/env bash

fail() {
  printf '%s\n' "$*" >&2
  exit 1
}

load_config() {
  command -v gcloud >/dev/null || fail "Install the Google Cloud CLI."
  command -v jq >/dev/null || fail "Install jq."

  : "${ADMIN_PROJECT:?Set ADMIN_PROJECT.}"
  : "${BILLING_ACCOUNT_ID:?Set BILLING_ACCOUNT_ID.}"
  ADMIN_BUDGET_ID=$(printf '%s' "${ADMIN_BUDGET_ID:-}" | tr '[:upper:]' '[:lower:]')
  REGION=${REGION:-europe-central2}
  SERVICE=${SERVICE:-billing-guard}
  TOPIC=${TOPIC:-billing-guard-alerts}
  SUBSCRIPTION=${SUBSCRIPTION:-billing-guard-push}
  RUNTIME_ID=${RUNTIME_ID:-billing-guard-runtime}
  PUSH_ID=${PUSH_ID:-billing-guard-push}
  ROLE_ID=${ROLE_ID:-billingGuardUnlink}
  MANAGED_ROLE_DESCRIPTION="Managed by Billing Guard in $ADMIN_PROJECT"
  MANAGED_BUDGET_PREFIX='billing-guard-managed-'
  RUNTIME_SA="$RUNTIME_ID@$ADMIN_PROJECT.iam.gserviceaccount.com"
  PUSH_SA="$PUSH_ID@$ADMIN_PROJECT.iam.gserviceaccount.com"
  TOPIC_RESOURCE="projects/$ADMIN_PROJECT/topics/$TOPIC"

  PROJECT_ID_PATTERN='^[a-z][a-z0-9-]{4,28}[a-z0-9]$'
  BUDGET_ID_PATTERN='^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$'
  [[ $ADMIN_PROJECT =~ $PROJECT_ID_PATTERN ]] || fail "Invalid ADMIN_PROJECT."
  [[ $BILLING_ACCOUNT_ID =~ ^[A-Z0-9]{6}(-[A-Z0-9]{6}){2}$ ]] ||
    fail "Invalid BILLING_ACCOUNT_ID."
  [[ -z $ADMIN_BUDGET_ID || $ADMIN_BUDGET_ID =~ $BUDGET_ID_PATTERN ]] ||
    fail "Invalid ADMIN_BUDGET_ID."
}

read_service_config() {
  local service_config
  service_config=$(gcloud run services describe "$SERVICE" --project="$ADMIN_PROJECT" \
    --region="$REGION" --format=json) ||
    fail "Could not read the Cloud Run service. Check the initial deployment and your permissions."
  service_url=$(jq -er '.status.url | select(type == "string" and length > 0)' <<< "$service_config") ||
    fail "The Cloud Run service has no URL. Finish the initial deployment as described in the README."
  mapping=$(jq -ce --arg admin "$ADMIN_PROJECT" --arg account "$BILLING_ACCOUNT_ID" \
      --arg subscription "$SUBSCRIPTION" --arg protected "$ADMIN_BUDGET_ID" --arg sa "$RUNTIME_SA" '
        .spec.template.spec as $template
        | ($template.containers[0].env | map({key: .name, value: .value}) | from_entries) as $env
        | if $template.serviceAccountName != $sa or $env.ADMIN_PROJECT != $admin or
             $env.BILLING_ACCOUNT_ID != $account or $env.PUSH_SUBSCRIPTION != $subscription or
             ($env.ADMIN_BUDGET_ID // "" | ascii_downcase) != $protected
          then error("Cloud Run configuration does not match the script settings")
          elif $env | has("BUDGET_PROJECTS") then $env.BUDGET_PROJECTS | fromjson
          elif $env.BUDGET_ID and $env.TARGET_PROJECT then {($env.BUDGET_ID): $env.TARGET_PROJECT}
          else error("Missing budget configuration") end
        | if type == "object" then with_entries(.key |= ascii_downcase)
          else error("Invalid BUDGET_PROJECTS") end
      ' <<< "$service_config")
}
