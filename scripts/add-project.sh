#!/usr/bin/env bash
set -euo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

usage() {
  printf '%s\n' \
    'Usage:' \
    '  bash scripts/add-project.sh add PROJECT AMOUNT [EXISTING_BUDGET_ID]' \
    '  bash scripts/add-project.sh connect PROJECT'
}

check_subscription() {
  gcloud pubsub subscriptions describe "$SUBSCRIPTION" --project="$ADMIN_PROJECT" --format=json |
    jq -e --arg topic "$TOPIC_RESOURCE" --arg url "$service_url" --arg sa "$PUSH_SA" '
      .topic == $topic and .pushConfig.pushEndpoint == ($url + "/pubsub") and
      .pushConfig.oidcToken.serviceAccountEmail == $sa and
      .pushConfig.oidcToken.audience == $url
    ' >/dev/null || fail "Check the shared topic and subscription configuration from the initial deployment."
}

find_project_budget() {
  jq -er --arg target "$target" '
    [to_entries[] | select(.value == $target) | .key]
    | if length > 1 then error("Multiple budgets are mapped to this project") else .[0] // "" end
  ' <<< "$mapping"
}

check_budget() {
  local budget_id=$1
  [[ $budget_id =~ $BUDGET_ID_PATTERN && $budget_id != "$ADMIN_BUDGET_ID" ]] ||
    fail "Invalid or protected budget ID."
  gcloud billing budgets describe "$budget_id" --billing-account="$BILLING_ACCOUNT_ID" \
    --project="$ADMIN_PROJECT" --format=json |
    jq -ce --arg project "projects/$target_number" --arg topic "$TOPIC_RESOURCE" '
      if .budgetFilter.projects != [$project] or
          (.budgetFilter.calendarPeriod // "MONTH") != "MONTH" or .budgetFilter.customPeriod != null
      then error("The budget must be monthly and scoped to the target project")
      elif (.notificationsRule.pubsubTopic // .allUpdatesRule.pubsubTopic // $topic) != $topic
      then error("The budget is already connected to another Pub/Sub topic")
      else . end
    '
}

ensure_target_role() {
  local role_name role_id suffix
  role_name=$(gcloud iam roles list --project="$target" --format=json |
    jq -r --arg description "$MANAGED_ROLE_DESCRIPTION" --arg legacy "projects/$target/roles/$ROLE_ID" '
      [ .[] | select(.description == $description or .name == $legacy) ]
      | sort_by(.description != $description, .name) | .[0].name // ""
    ')
  if [[ -z $role_name ]]; then
    # A deleted custom role ID can remain reserved in IAM for up to 44 days.
    suffix=$(od -An -N8 -tx1 /dev/urandom | tr -d '[:space:]')
    role_id="${ROLE_ID:0:47}_$suffix"
    role_name="projects/$target/roles/$role_id"
    gcloud iam roles create "$role_id" --project="$target" \
      --title='Billing guard unlink' --description="$MANAGED_ROLE_DESCRIPTION" --stage=GA \
      --permissions='resourcemanager.projects.get,resourcemanager.projects.deleteBillingAssignment'
  else
    gcloud iam roles describe "${role_name##*/}" --project="$target" --format=json |
      jq -e '(.includedPermissions | sort) ==
        ["resourcemanager.projects.deleteBillingAssignment", "resourcemanager.projects.get"]
      ' >/dev/null || fail "Existing role $role_name has different permissions."
  fi
  gcloud projects add-iam-policy-binding "$target" --member="serviceAccount:$RUNTIME_SA" \
    --role="$role_name" --condition=None
}

add_project() {
  local amount=$1 requested_budget=$2 budget_id budget_name budget_doc updated period message
  [[ $amount =~ ^[0-9]+([.][0-9]{1,9})?$ && $amount =~ [1-9] ]] ||
    fail "Enter a positive amount such as 50 or 49.90."

  budget_id=$(find_project_budget)
  requested_budget=$(printf '%s' "$requested_budget" | tr '[:upper:]' '[:lower:]')
  if [[ -n $requested_budget ]]; then
    [[ -z $budget_id || $budget_id == "$requested_budget" ]] ||
      fail "A different budget is already mapped to this project."
    budget_id=$requested_budget
  fi
  if [[ -z $budget_id ]]; then
    budget_name=$(gcloud billing budgets list --billing-account="$BILLING_ACCOUNT_ID" \
      --project="$ADMIN_PROJECT" --format=json |
      jq -er --arg managed "$MANAGED_BUDGET_PREFIX$target" --arg legacy "billing-guard-$target" '
        [ .[] | select(.displayName == $managed or .displayName == $legacy) | .name ]
        | if length > 1 then error("Multiple budgets were found. Specify an existing budget ID.")
          else .[0] // "" end
      ')
    budget_id=${budget_name##*/}
  fi
  if [[ -z $budget_id ]]; then
    budget_name=$(gcloud billing budgets create --project="$ADMIN_PROJECT" \
      --billing-account="$BILLING_ACCOUNT_ID" --display-name="$MANAGED_BUDGET_PREFIX$target" \
      --filter-projects="projects/$target_number" --calendar-period=month \
      --ownership-scope=billing-account --credit-types-treatment=include-all-credits \
      --budget-amount="$amount" --threshold-rule=percent=1.0,basis=current-spend --format='value(name)')
    budget_id=${budget_name##*/}
  fi

  budget_doc=$(check_budget "$budget_id")
  jq -e --arg amount "$amount" '
    .amount.specifiedAmount as $money | $money != null and
    (($money.units // 0 | tonumber) + (($money.nanos // 0) / 1000000000) == ($amount | tonumber))
  ' <<< "$budget_doc" >/dev/null ||
    fail "Budget $budget_id has a different amount. Update it in Cloud Billing or use the current amount."

  ensure_target_role

  read_service_config
  updated=$(jq -ce --arg budget "$budget_id" --arg project "$target" '
    if has($budget) and .[$budget] != $project then error("The budget is assigned to another project")
    elif any(to_entries[]; .value == $project and .key != $budget)
      then error("The project already has a different mapping entry")
    else .[$budget] = $project end
  ' <<< "$mapping")
  if [[ $updated != "$mapping" ]]; then
    gcloud run services update "$SERVICE" --project="$ADMIN_PROJECT" --region="$REGION" \
      --update-env-vars="^@^BUDGET_PROJECTS=$updated"
  fi
  period=$(TZ=America/Los_Angeles date '+%Y-%m-01T08:00:00Z')
  message=$(printf '{"costAmount":2,"budgetAmount":1,"costIntervalStart":"%s"}' "$period")
  gcloud pubsub topics publish "$TOPIC" --project="$ADMIN_PROJECT" \
    --attribute="schemaVersion=1.0,billingAccountId=$BILLING_ACCOUNT_ID,budgetId=$budget_id,testOnly=true" \
    --message="$message"
  printf 'Project %s, budget %s. After the logs show would_unlink for this message, run bash scripts/add-project.sh connect %s\n' \
    "$target" "$budget_id" "$target"
}

connect_project() {
  local budget_id
  budget_id=$(find_project_budget)
  [[ -n $budget_id ]] || fail "The project is missing from the Cloud Run mapping."
  check_budget "$budget_id" >/dev/null
  gcloud billing budgets update "$budget_id" --project="$ADMIN_PROJECT" \
    --billing-account="$BILLING_ACCOUNT_ID" --notifications-rule-pubsub-topic="$TOPIC_RESOURCE"
}

case ${1:-} in
  add) [[ $# == 3 || $# == 4 ]] || { usage; exit 1; } ;;
  connect) [[ $# == 2 ]] || { usage; exit 1; } ;;
  -h|--help) usage; exit 0 ;;
  *) usage; exit 1 ;;
esac
load_config
target=$2
[[ $target =~ $PROJECT_ID_PATTERN && $target != "$ADMIN_PROJECT" ]] ||
  fail "Specify a valid monitored project ID different from ADMIN_PROJECT."
target_number=$(gcloud projects describe "$target" --format='value(projectNumber)')
[[ $target_number =~ ^[0-9]+$ ]] || fail "Could not read the project number."
gcloud billing projects describe "$target" --format=json |
  jq -e --arg account "billingAccounts/$BILLING_ACCOUNT_ID" '
    .billingEnabled == true and .billingAccountName == $account
  ' >/dev/null || fail "The project must have active billing on account $BILLING_ACCOUNT_ID."

read_service_config
check_subscription
if [[ $1 == add ]]; then
  add_project "$3" "${4:-}"
else
  connect_project
fi
