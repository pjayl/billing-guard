# Billing Guard on Cloud Run

A single Cloud Run service in an administrative project monitors multiple projects on the same Cloud Billing account. Each monitored project has its own monthly budget. The service uses the notification's `budgetId` to look up the target project in `BUDGET_PROJECTS`.

**Cost reporting is delayed. Unlinking billing can stop services and cause resource loss.** [Budget notifications](https://docs.cloud.google.com/billing/docs/how-to/budgets-programmatic-notifications) · [Effects of unlinking billing](https://docs.cloud.google.com/billing/docs/how-to/modify-project)

## Set up your local terminal

On macOS, use Homebrew to install the Google Cloud CLI and `jq`. If both tools are already installed, continue to sign in. [Homebrew package](https://formulae.brew.sh/cask/gcloud-cli) · [Google Cloud CLI installation on other platforms](https://docs.cloud.google.com/sdk/docs/install-sdk)

```bash
brew install --cask gcloud-cli
brew install jq
```

If you use Zsh, run `bash`. From Bash, open the local directory containing the `Dockerfile` and sign in with an account that can deploy Cloud Run, manage IAM, and create budgets. `gcloud auth login` opens your browser. [Google Cloud CLI authentication](https://docs.cloud.google.com/sdk/docs/authenticate)

```bash
cd /path/to/billing-guard
gcloud auth login
gcloud auth list --filter='status:ACTIVE' --format='value(account)'
```

If `gcloud` prompts you to install the `beta` component while creating the Pub/Sub service identity, accept the installation and rerun the command. [Google Cloud CLI components](https://docs.cloud.google.com/sdk/docs/components)

The first deployment uploads the source to Cloud Build, which builds the container image in Google Cloud. [Deploy from source](https://docs.cloud.google.com/run/docs/deploying-source-code)

### Load `.env` before running scripts

Deployment settings are stored in the local `.env` file. If you do not have one, copy [`.env.example`](.env.example) and fill in the administrative project ID and Cloud Billing account ID. For an existing deployment, use its resource names and the `ADMIN_BUDGET_ID` value configured in Cloud Run. Git ignores `.env`.

```bash
cp -n .env.example .env
```

**In every new Bash session, load `.env` from the `billing-guard` directory before running a project script.** This exports the settings used by the scripts.

```bash
source ./.env
```

## 1. Deploy for the first monitored project

Set up the first deployment manually. Create the Cloud Run service, Pub/Sub topic, and push subscription in the administrative project. Create a budget and grant the required permissions for the first monitored project.

### 1.1. Prepare the administrative project

Load `.env` and set the first monitored project's ID and monthly limit. `BILLING_ACCOUNT_ID` identifies the Cloud Billing account that pays for the monitored project. `REGION` sets the Cloud Run location. The budget covers the monitored project's costs across all regions.

```bash
source ./.env
TARGET_PROJECT='first-monitored-project-id'
BUDGET_AMOUNT='50'  # Amount in the billing account's currency.
```

Run the commands in the same Bash session. The administrative project must have active billing.

Billing Guard protects `ADMIN_PROJECT` from unlinking. Setting `ADMIN_BUDGET_ID` also prevents an alert from that budget from acting on another project. Restrict permission to publish to the Pub/Sub topic to trusted publishers.

```bash
gcloud services enable run.googleapis.com cloudbuild.googleapis.com \
  artifactregistry.googleapis.com pubsub.googleapis.com cloudbilling.googleapis.com \
  billingbudgets.googleapis.com --project="$ADMIN_PROJECT"

ADMIN_NUMBER=$(gcloud projects describe "$ADMIN_PROJECT" --format='value(projectNumber)')
gcloud iam service-accounts create "$RUNTIME_ID" --project="$ADMIN_PROJECT"
gcloud iam service-accounts create "$PUSH_ID" --project="$ADMIN_PROJECT"
gcloud pubsub topics create "$TOPIC" --project="$ADMIN_PROJECT"
gcloud pubsub topics add-iam-policy-binding "$TOPIC" --project="$ADMIN_PROJECT" \
  --member='serviceAccount:billing-budget-alert@system.gserviceaccount.com' \
  --role='roles/pubsub.publisher'

gcloud beta services identity create --service=pubsub.googleapis.com --project="$ADMIN_PROJECT"
gcloud iam service-accounts add-iam-policy-binding "$PUSH_SA" --project="$ADMIN_PROJECT" \
  --member="serviceAccount:service-${ADMIN_NUMBER}@gcp-sa-pubsub.iam.gserviceaccount.com" \
  --role='roles/iam.serviceAccountTokenCreator'

BUILD_SA=$(gcloud builds get-default-service-account --region="$REGION" \
  --project="$ADMIN_PROJECT" --format='value(serviceAccountEmail)')
gcloud projects add-iam-policy-binding "$ADMIN_PROJECT" \
  --member="serviceAccount:${BUILD_SA##*/}" --role='roles/run.builder' --condition=None
```

### 1.2. Grant permissions and create the project budget

Verify that `TARGET_PROJECT` differs from `ADMIN_PROJECT`, has `billingEnabled: true`, and has a `billingAccountName` matching `BILLING_ACCOUNT_ID`.

```bash
gcloud billing projects describe "$TARGET_PROJECT"
```

Grant the shared runtime service account its role in the monitored project and create a budget scoped to that project. Reuse an existing role or budget where applicable. When reusing a budget, set `BUDGET_ID` to its UUID.

```bash
gcloud iam roles create "$ROLE_ID" --project="$TARGET_PROJECT" \
  --title='Billing guard unlink' --description="Managed by Billing Guard in $ADMIN_PROJECT" --stage=GA \
  --permissions='resourcemanager.projects.get,resourcemanager.projects.deleteBillingAssignment'
gcloud projects add-iam-policy-binding "$TARGET_PROJECT" \
  --member="serviceAccount:$RUNTIME_SA" \
  --role="projects/$TARGET_PROJECT/roles/$ROLE_ID" --condition=None

TARGET_NUMBER=$(gcloud projects describe "$TARGET_PROJECT" --format='value(projectNumber)')
BUDGET_NAME=$(gcloud billing budgets create --project="$ADMIN_PROJECT" \
  --billing-account="$BILLING_ACCOUNT_ID" --display-name="billing-guard-managed-$TARGET_PROJECT" \
  --filter-projects="projects/$TARGET_NUMBER" --calendar-period=month \
  --ownership-scope=billing-account \
  --credit-types-treatment=include-all-credits --budget-amount="$BUDGET_AMOUNT" \
  --threshold-rule=percent=1.0,basis=current-spend --format='value(name)')
BUDGET_ID=${BUDGET_NAME##*/}
```

Verify the amount and check that `budgetFilter.projects` contains only the monitored project's number.

```bash
gcloud billing budgets describe "$BUDGET_ID" --billing-account="$BILLING_ACCOUNT_ID" \
  --project="$ADMIN_PROJECT"
```

### 1.3. Deploy Cloud Run and create the subscription

After creating the first budget, deploy the service in the administrative project and create the shared push subscription. The service starts with `DRY_RUN=true`. If `gcloud` prompts you to create an Artifact Registry repository on the first deployment, accept. [Deploy Cloud Run from source](https://docs.cloud.google.com/run/docs/deploying-source-code)

```bash
BUDGET_PROJECTS=$(printf '{"%s":"%s"}' "$BUDGET_ID" "$TARGET_PROJECT")
gcloud run deploy "$SERVICE" --source=. --project="$ADMIN_PROJECT" --region="$REGION" \
  --service-account="$RUNTIME_SA" --ingress=internal --invoker-iam-check \
  --no-allow-unauthenticated --min=0 --max=1 --concurrency=1 \
  --memory=256Mi --timeout=25s \
  --set-env-vars="^@^ADMIN_PROJECT=$ADMIN_PROJECT@ADMIN_BUDGET_ID=$ADMIN_BUDGET_ID@BILLING_ACCOUNT_ID=$BILLING_ACCOUNT_ID@BUDGET_PROJECTS=$BUDGET_PROJECTS@PUSH_SUBSCRIPTION=$SUBSCRIPTION@DRY_RUN=true"

```

After deployment succeeds, grant the push service account permission to invoke the service and create the subscription.

```bash
gcloud run services add-iam-policy-binding "$SERVICE" --project="$ADMIN_PROJECT" \
  --region="$REGION" --member="serviceAccount:$PUSH_SA" --role='roles/run.invoker'
SERVICE_URL=$(gcloud run services describe "$SERVICE" --project="$ADMIN_PROJECT" \
  --region="$REGION" --format='value(status.url)')
gcloud pubsub subscriptions create "$SUBSCRIPTION" --project="$ADMIN_PROJECT" \
  --topic="$TOPIC" --push-endpoint="$SERVICE_URL/pubsub" \
  --push-auth-service-account="$PUSH_SA" --push-auth-token-audience="$SERVICE_URL" \
  --ack-deadline=30 --expiration-period=never --message-retention-duration=1d \
  --min-retry-delay=10s --max-retry-delay=60s
```

### 1.4. Test delivery, connect the budget, and enable billing unlinking

Publish a test notification for the budget. The `testOnly=true` attribute forces a dry run for this message.

```bash
gcloud pubsub topics publish "$TOPIC" --project="$ADMIN_PROJECT" \
  --attribute="schemaVersion=1.0,billingAccountId=$BILLING_ACCOUNT_ID,budgetId=$BUDGET_ID,testOnly=true" \
  --message="$(printf '{"costAmount":2,"budgetAmount":1,"costIntervalStart":"%s"}' \
    "$(TZ=America/Los_Angeles command date '+%Y-%m-01T08:00:00Z')")"

gcloud run services logs read "$SERVICE" --project="$ADMIN_PROJECT" \
  --region="$REGION" --limit=20
```

When the logs show `would_unlink` with the published message ID and the expected `project`, connect the budget to the topic. Cloud Billing can then publish actual budget alerts.

```bash
gcloud billing budgets update "$BUDGET_ID" --project="$ADMIN_PROJECT" \
  --billing-account="$BILLING_ACCOUNT_ID" \
  --notifications-rule-pubsub-topic="projects/$ADMIN_PROJECT/topics/$TOPIC"
```

Set `DRY_RUN=false` when you want Billing Guard to unlink billing after a budget is exceeded. This setting applies to every project in the mapping. The `billing_unlinked` log event confirms that billing was unlinked.

```bash
gcloud run services update "$SERVICE" --project="$ADMIN_PROJECT" --region="$REGION" \
  --update-env-vars=DRY_RUN=false
```

## 2. Add a budget and enable monitoring for another project

The new project must have active billing on the same Cloud Billing account. Reuse the existing Cloud Run service, Pub/Sub topic, and subscription. The new project needs a runtime service account role binding, its own budget, and a new `BUDGET_PROJECTS` entry.

### Set variables in a new session

In a new Bash session, open the `billing-guard` directory and load `.env` before following the manual instructions or running `add-project.sh`. Set `TARGET_PROJECT` and `BUDGET_AMOUNT` for the project you are adding.

```bash
source ./.env
TARGET_PROJECT='next-monitored-project-id'
BUDGET_AMOUNT='50'  # Amount in the billing account's currency.
```

For manual setup, set `BUDGET_ID` after creating the budget. The script looks up the ID or uses the UUID you supply as its optional final argument.

### Add a project with the script

```bash
bash scripts/add-project.sh add "$TARGET_PROJECT" "$BUDGET_AMOUNT"
gcloud run services logs read "$SERVICE" --project="$ADMIN_PROJECT" --region="$REGION" --limit=20
```

The `add` command creates or reuses a monthly budget, grants permissions, updates the mapping, and publishes a `testOnly=true` message. To use an existing budget with the correct amount and scope, pass its UUID as the last argument.

When the logs show `would_unlink` with the test message ID and the expected `project`, connect the budget to the shared topic.

```bash
bash scripts/add-project.sh connect "$TARGET_PROJECT"
```

### Add a project manually

1. Follow step 1.2 with the new `TARGET_PROJECT` and `BUDGET_AMOUNT` to grant permissions and set `BUDGET_ID`. If you reuse a budget, set `BUDGET_ID` to its UUID.
2. Update the mapping with the command below.
3. Publish a test notification. After seeing `would_unlink`, use the commands in step 1.4 to connect the new `BUDGET_ID` to the topic.

Read the current mapping and append the new budget-to-project entry. Apply these updates one at a time to preserve existing entries. [Read the Cloud Run service configuration](https://docs.cloud.google.com/sdk/gcloud/reference/run/services/describe)

```bash
BUDGET_PROJECTS=$(
  set -o pipefail
  gcloud run services describe "$SERVICE" --project="$ADMIN_PROJECT" \
    --region="$REGION" --format=json |
    jq -ce --arg budget "$BUDGET_ID" --arg project "$TARGET_PROJECT" '
      .spec.template.spec.containers[0].env
      | map({key: .name, value: .value}) | from_entries
      | if has("BUDGET_PROJECTS") then .BUDGET_PROJECTS | fromjson
        elif .BUDGET_ID and .TARGET_PROJECT then {(.BUDGET_ID): .TARGET_PROJECT}
        else error("No existing budget configuration") end
      | if $budget == "" or $project == "" then error("Missing budget or project ID")
        elif has($budget) and .[$budget] != $project then error("Budget is assigned to another project")
        else .[$budget] = $project end
    '
) && gcloud run services update "$SERVICE" --project="$ADMIN_PROJECT" --region="$REGION" \
  --update-env-vars="^@^BUDGET_PROJECTS=$BUDGET_PROJECTS"
```

### When monitoring takes effect

After connecting the budget, verify that `notificationsRule.pubsubTopic` points to the shared topic. With `DRY_RUN=false`, the next alert above the limit can unlink billing for the new project. With `DRY_RUN=true`, alerts remain in simulation mode. To enable unlinking for the full mapping, use the Cloud Run update command in step 1.4.

## 3. Remove a project from monitoring

You can remove a project from Billing Guard before deleting the project in Google Cloud. Load `.env` in Bash and pass the project ID to the removal script.

```bash
source ./.env
bash scripts/remove-project.sh project-id-to-remove
```

The script removes the project from the mapping, deletes its marked `billing-guard-managed-…` budget, and removes its marked IAM role after revoking the role binding. It keeps roles that still have other bindings. For older or reused resources, it disconnects the budget from the shared topic and revokes the Billing Guard role binding. You can delete those resources manually. Project billing and shared resources in `ADMIN_PROJECT` are unaffected. [Delete a budget](https://docs.cloud.google.com/sdk/gcloud/reference/billing/budgets/delete)

Running `add-project.sh add` again recreates missing resources. The new role uses a different ID because IAM can reserve a deleted role ID for up to 44 days. If removal fails partway through, fix the cause and rerun the same command. Add and remove projects one at a time. [Delete custom roles](https://docs.cloud.google.com/iam/docs/creating-custom-roles#deleting)

After the last project is removed, Cloud Run runs with an empty mapping and ignores incoming notifications. If your deployed version predates support for an empty mapping, deploy the current source with the existing service settings before removing the last project.

```bash
gcloud run deploy "$SERVICE" --source=. --project="$ADMIN_PROJECT" --region="$REGION"
```

## Pause unlinking and restore billing

Set `TARGET_PROJECT` to the ID of the project whose billing you want to restore. Dry-run mode pauses unlinking for all monitored projects.

```bash
gcloud run services update "$SERVICE" --project="$ADMIN_PROJECT" --region="$REGION" \
  --update-env-vars=DRY_RUN=true &&
  sleep 30 &&
  gcloud billing projects link "$TARGET_PROJECT" --billing-account="$BILLING_ACCOUNT_ID"
```

Run local tests with `python3 -B -m unittest -v`.
