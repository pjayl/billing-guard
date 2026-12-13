# Working on Billing Guard

## Architecture

- `main.py` handles Cloud Billing notifications sent through Pub/Sub to `/pubsub`. One Cloud Run service in the administrative project monitors projects on a single Cloud Billing account.
- `BUDGET_PROJECTS` is a JSON mapping from `budgetId` to project ID. An empty object, `{}`, pauses monitoring for all projects. The legacy `BUDGET_ID` and `TARGET_PROJECT` settings apply when `BUDGET_PROJECTS` is unset.
- `scripts/add-project.sh` prepares a project and publishes a test notification. Its `connect` command connects the budget to the shared topic. `scripts/remove-project.sh` removes a project from the mapping and cleans up its marked resources. `scripts/common.sh` loads the shared configuration.
- Set up Cloud Run and Pub/Sub manually for the first deployment. See the [README](README.md) for deployment and `.env` instructions. [`.env.example`](.env.example) contains sample settings. Keep local values in `.env`, which Git ignores.

## Behavior to preserve

- Prevent billing from being unlinked for `ADMIN_PROJECT`. When `ADMIN_BUDGET_ID` is configured, ignore alerts from that budget.
- Validate the subscription, billing account, schema version, and `budgetId`. Before unlinking, verify the project's current billing account.
- Compare reported costs for the current month in `America/Los_Angeles`. Unlink billing only when costs strictly exceed the budget. Use `Decimal` for monetary amounts.
- `DRY_RUN=true` is the default and applies to all monitored projects. The `testOnly=true` attribute forces the `would_unlink` path for a single message. Use a mocked API and test notifications to verify both cases.
- Preserve other projects' entries when updating the mapping. The removal script deletes marked resources dedicated to the target project and detaches older or reused resources from Billing Guard. Shared infrastructure continues to serve the other projects.

## Local verification

```bash
python3 -B -m unittest -v
for script in scripts/*.sh; do bash -n "$script" || exit 1; done
```

When modifying scripts, verify their calls using a mocked `gcloud`. Use the cases in `test_main.py` for changes to configuration or unlinking behavior. Update the README when commands or required variables change.
