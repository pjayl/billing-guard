#!/usr/bin/env bash
set -euo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

disconnect_budget() {
  local name=$1 etag=$2 payload response access_token
  command -v curl >/dev/null || fail "Install curl."
  access_token=$(gcloud auth print-access-token)
  [[ -n $access_token ]] || fail "Could not obtain a Google Cloud CLI access token."
  payload=$(jq -cn --arg etag "$etag" '{etag: $etag, notificationsRule: {pubsubTopic: ""}}')
  if ! response=$(
    printf 'Authorization: Bearer %s\nX-Goog-User-Project: %s\n' "$access_token" "$ADMIN_PROJECT" |
      curl --silent --show-error --fail-with-body --max-time 30 --request PATCH --header @- \
        --header 'Content-Type: application/json' --data "$payload" \
        "https://billingbudgets.googleapis.com/v1/$name?updateMask=notificationsRule.pubsubTopic"
  ); then
    printf '%s\n' "$response" >&2
    fail "Could not disconnect budget ${name##*/}. Fix the cause and rerun the script."
  fi
  jq -e '(.notificationsRule.pubsubTopic // "") == ""' <<< "$response" >/dev/null ||
    fail "Cloud Billing did not confirm that the topic was disconnected from budget ${name##*/}."
  printf 'Disconnected the topic from budget %s.\n' "${name##*/}"
}

usage() {
  printf 'Usage: bash scripts/remove-project.sh PROJECT\n'
}

case ${1:-} in
  -h|--help) usage; exit 0 ;;
esac
[[ $# == 1 ]] || { usage >&2; exit 1; }
load_config

target=$1
[[ $target =~ $PROJECT_ID_PATTERN && $target != "$ADMIN_PROJECT" ]] ||
  fail "Specify a valid monitored project ID different from ADMIN_PROJECT."
target_number=$(gcloud projects describe "$target" --format='value(projectNumber)')
[[ $target_number =~ ^[0-9]+$ ]] || fail "Could not read the project number."

# Find budgets by scope so cleanup can be retried after the mapping is removed.
budget_entries=$(gcloud billing budgets list --billing-account="$BILLING_ACCOUNT_ID" \
  --project="$ADMIN_PROJECT" --format=json |
  jq -r --arg target "projects/$target_number" --arg topic "$TOPIC_RESOURCE" \
    --arg prefix "billingAccounts/$BILLING_ACCOUNT_ID/budgets/" \
    --arg protected "$ADMIN_BUDGET_ID" --arg pattern "$BUDGET_ID_PATTERN" \
    --arg managed "$MANAGED_BUDGET_PREFIX$target" '
      .[]
      | select(.budgetFilter.projects == [$target])
      | (.name | ltrimstr($prefix) | ascii_downcase) as $budget
      | (.notificationsRule.pubsubTopic // .allUpdatesRule.pubsubTopic // "") as $destination
      | select($budget != $protected)
      | if .displayName == $managed and ($destination == "" or $destination == $topic)
        then ["delete", .name, "-"]
        elif $destination == $topic and (.etag // "") != ""
        then ["disconnect", .name, .etag]
        elif $destination == $topic then error("Missing budget etag") else empty end
      | if ($budget | test($pattern)) then @tsv else error("Invalid budget ID") end
    ')

member="serviceAccount:$RUNTIME_SA"
role_entries=$(gcloud iam roles list --project="$target" --format=json |
  jq -r --arg description "$MANAGED_ROLE_DESCRIPTION" --arg known_role "projects/$target/roles/$ROLE_ID" '
    .[]
    | select(.description == $description or .name == $known_role)
    | if .description == $description
      then ["delete", .name] else ["unbind", .name] end | @tsv
  ')

read_service_config
updated=$(jq -ce --arg target "$target" 'with_entries(select(.value != $target))' <<< "$mapping")
if [[ $updated != "$mapping" ]]; then
  gcloud run services update "$SERVICE" --project="$ADMIN_PROJECT" --region="$REGION" \
    --update-env-vars="^@^BUDGET_PROJECTS=$updated"
fi

if [[ -n $budget_entries ]]; then
  while IFS=$'\t' read -r action name etag; do
    if [[ $action == delete ]]; then
      gcloud billing budgets delete "${name##*/}" --project="$ADMIN_PROJECT" \
        --billing-account="$BILLING_ACCOUNT_ID" --quiet
    else
      disconnect_budget "$name" "$etag"
    fi
  done <<< "$budget_entries"
fi

if [[ -n $role_entries ]]; then
  while IFS=$'\t' read -r action role_name; do
    policy=$(gcloud projects get-iam-policy "$target" --format=json)
    has_binding=$(jq -r --arg role "$role_name" --arg member "$member" '
      any(.bindings[]?; .role == $role and .condition == null and (.members | index($member)) != null)
    ' <<< "$policy")
    if [[ $has_binding == true ]]; then
      gcloud projects remove-iam-policy-binding "$target" \
        --member="$member" --role="$role_name" --condition=None --format=none
      policy=$(gcloud projects get-iam-policy "$target" --format=json)
    fi
    if [[ $action == delete ]]; then
      has_other_bindings=$(jq -r --arg role "$role_name" 'any(.bindings[]?; .role == $role)' <<< "$policy")
      if [[ $has_other_bindings == true ]]; then
        printf 'Kept role %s because it has other bindings.\n' "$role_name"
        continue
      fi
      role=$(gcloud iam roles describe "${role_name##*/}" --project="$target" --format=json)
      if jq -e '(.includedPermissions | sort) ==
        ["resourcemanager.projects.deleteBillingAssignment", "resourcemanager.projects.get"]' \
        <<< "$role" >/dev/null; then
        gcloud iam roles delete "${role_name##*/}" --project="$target" --quiet
      else
        printf 'Kept role %s because its permissions have changed.\n' "$role_name"
      fi
    fi
  done <<< "$role_entries"
fi

printf 'Removed project %s from Billing Guard.\n' "$target"
