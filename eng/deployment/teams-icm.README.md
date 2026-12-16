# Teams-to-IcM request intake

This deployment implements the production infrastructure for Engineering Services Request Intake
in the `.NET Core Eng Services Partners` Team. It creates disabled-by-default Consumption Logic
Apps, a Microsoft Teams connection placeholder, durable Azure Table state, managed identities,
Log Analytics diagnostics, and failed-run alerts.

The target channel is `Eng Services Requests`. New incidents are routed by the time the processor
first handles the root message:

- **ProdCon coverage hours** (Monday-Friday, 09:00 inclusive to 17:00 exclusive, `Europe/Prague`
  local time, following CET/CEST daylight-saving changes): the dedicated Prague connector routes
  to `FR DRI - Prague` in the `Helix` IcM service.
- **All other times**, including weekends: the dedicated `.NET Eng Services Platform` connector
  under `.NET Release Infrastructure`.

Holidays are not considered. The decision uses the workflow's first processing time, not the
Teams message's posted time, and is stored with the durable intake state so retries and
redeliveries keep the original destination even after a coverage boundary passes.

| Setting | Value |
| --- | --- |
| Team ID | `4d73664c-9f2f-450d-82a5-c2f02756606d` |
| Channel ID | `19:bfc7969db4c445e095a803be203569c1@thread.skype` |
| Default severity | Sev3 |
| IcM service | `.NET Release Infrastructure` (31498) |
| IcM team | `.NET Eng Services Platform` (159084) |
| IcM connector | `8cddb144-a70a-47a7-8e12-3f49ec0d525e` |
| IcM routing rule | `PlatformIcmFireForget` |
| ProdCon-hours IcM service | `Helix` (36438) |
| ProdCon-hours IcM team | `FR DRI - Prague` (152198) |
| ProdCon-hours IcM connector | `a1ffbc13-4cc4-4162-bd1e-185304529505` |
| ProdCon-hours IcM routing rule | `PragueIcmFireForget` |
| Teams identity | `dnceng-req-intake@microsoft.onmicrosoft.com` |
| Credential vault | `HelixKV` |

The connectors and routing rules are fixed deployment configuration. Teams content cannot select
an IcM destination, and the workflow accepts only Sev3 or Sev4. A free-form request defaults to
Sev3 unless its content explicitly selects Sev4. Customers can optionally provide every field:

```text
Title:
Who/customer affected:
Impact:
Affected service/infrastructure:
Evidence or build/job URL:
Requested action:
Reporter:
Severity: 3 or 4
```

Teams HTML is converted to plain text by the Microsoft Content Conversion managed connector
(Preview). The conversion retains link targets and wraps long lines at 80 characters; structured
fields are parsed by their labels rather than by individual lines. Brackets around HTTP(S) URLs in
converted HTML are removed so they are not included in IcM's auto-linked URLs. Ambiguous links
are retained unchanged, with a note to consult the original Teams message. Plain-text messages
bypass conversion. Line breaks in converted HTML are normalized for playbook and severity matching
while the description retains them. The connector does not require credentials, but incident
creation depends on its availability for HTML messages.

For a converted URL token with multiple closing brackets, normalization requires a unique URL
prefix in the original HTML and a quoted target that matches the converted text. Otherwise, the
converter output is left intact and the incident description directs readers to verify the link
in Teams.

## Architecture

```text
15-second recurrence
  -> dnceng-teams-icm-connector
       - reads up to 1,000 messages from Eng Services Requests
       - selects root threads newer than its durable watermark
       - advances the watermark only after selected messages succeed
  -> dnceng-teams-icm
       - reserves the message ID and its time-based route in Azure Table Storage
       - extracts structured or free-form intake
       - adds versioned Eng Services operational context
       - creates the IcM through the selected ProdCon-hours or Platform route
       - replies in the originating Teams thread
1-minute recurrence
  -> dnceng-teams-icm-latency-monitor
       - pages through all in-flight durable states
       - checks each state against the Teams message creation time
       - fails when a thread has not reached ReplyPosted within two minutes
       - triggers the dedicated latency-objective alert
```

The processor stores `Processing`, `Created`, `ReplyPosted`, and `Failed` states in the
`TeamsIcmIntake` table, including the root message creation time used by the latency monitor.
Duplicate deliveries are safe because the sanitized message ID, prefixed with `dnceng-teams-`, is
reserved before IcM creation and is also used as the provider's deterministic source ID. This
prefix changes both keys: a retry of a message processed with an older key may create a duplicate
incident.

If 1,000 messages fall inside one polling window, the adapter fails without advancing its
watermark. This surfaces the backlog through failed-run monitoring instead of silently skipping
messages that were not returned by pagination.

The processor loads `teams-icm-operational-context.json`. A missing specific playbook uses the
documented DDFun fallback and does not prevent incident creation.

## Identity gate

The Microsoft Teams managed connector used by the pilot was authorized with an individual
operator. Production must not authorize `dnceng-teams-icm-teams` with a personal identity.

Before enabling the workflows:

1. Prove and approve a non-personal Teams identity that can read the selected channel and post a
   reply to the originating root thread.
2. Confirm the resulting Teams connection reports `Connected`.
3. Resolve the processor system-assigned identity's application ID and add only that application
   ID to the production ICM Provider `AddOrUpdateIcmIncident` allowlist.
4. Confirm the alert recipient and operational owner.
5. Complete the controlled disabled-to-enabled rollout described in AB#12465.

The workflows remain disabled while any gate is open. Creating the resource group and disabled
resources does not make the channel live.

### Non-person account credential

The Teams connection uses delegated OAuth, so neither Logic App reads the account password at
runtime. The password is retained only for accountable recovery, connector reauthorization, and
rotation through CoreIdentity.

The Secret Manager declaration is `.vault-config/helixkv.yaml`. It stores
`dnceng-req-intake-account-microsoft` in the existing `HelixKV` account-credential vault as a
`domain-account`. The manifest contains no credential value, and neither Logic App identity has
access to the vault.

Initialize or rotate the password interactively:

```powershell
dotnet secret-manager synchronize `
  --force-secret=dnceng-req-intake-account-microsoft `
  .vault-config/helixkv.yaml
```

Use the password produced by CoreIdentity. Never place it in source control, deployment
parameters, workflow configuration, or pipeline variables.

## Initial provisioning: validate and deploy disabled

Provision new infrastructure disabled until the identity and provider gates are complete.
The normal production rollout described below updates the existing service and enables the
workflows by default; do not use it to bypass initial enablement gates.

```powershell
az bicep build --file eng/deployment/teams-icm.bicep

$deploymentContentHash = & eng/deployment/Get-TeamsIcmDeploymentFingerprint.ps1
$sourceVersion = git rev-parse HEAD

az group create `
  --subscription a4fc5514-21a9-4296-bfaf-5c7ee7fa35d1 `
  --name dnceng-teams-icm-production `
  --location westus2

az deployment group what-if `
  --subscription a4fc5514-21a9-4296-bfaf-5c7ee7fa35d1 `
  --resource-group dnceng-teams-icm-production `
  --template-file eng/deployment/teams-icm.bicep `
  --parameters `
    alertEmail=<rollout-owner-email> `
    workflowEnabled=false `
    deploymentContentHash=$deploymentContentHash `
    sourceVersion=$sourceVersion

az deployment group create `
  --subscription a4fc5514-21a9-4296-bfaf-5c7ee7fa35d1 `
  --resource-group dnceng-teams-icm-production `
  --template-file eng/deployment/teams-icm.bicep `
  --parameters `
    alertEmail=<rollout-owner-email> `
    workflowEnabled=false `
    deploymentContentHash=$deploymentContentHash `
    sourceVersion=$sourceVersion
```

## Normal production rollouts

Teams-to-IcM updates, including the operational-context catalog, are part of the normal
production rollout and its existing approval. No Teams-to-IcM parameter overrides or separately
queued run are required. The pipeline computes the same fingerprint and compares it with the
`DeploymentContentHash` tag on all three workflows. It deploys when the fingerprint or expected
workflow state differs and skips the deployment when both already match. These stages are
included only for the production branch, not the main-branch staging deployment.

`deployTeamsIcm` and `teamsIcmWorkflowEnabledAfterDeployment` both default to `true`: routine
rollouts apply changes and re-enable the workflows after disabled-state validation. For an
exceptional rollout, explicitly set `deployTeamsIcm=false` to skip Teams-to-IcM deployment, or
`teamsIcmWorkflowEnabledAfterDeployment=false` to target disabled workflows. The pipeline
preserves the existing Azure Monitor alert recipient unless `teamsIcmAlertEmail` is provided.
`forceTeamsIcmDeploy` remains `false` by default; set it to `true` only when the same content and
workflow state must be redeployed.

The rollout stage runs after the standard service and Grafana deployments. It runs a production
`what-if`, rejects changes outside the Teams-to-IcM resource allow-list, deploys all workflows
disabled, and verifies the deployment fingerprint, managed identities, Teams connection, storage
account, and table before optionally enabling the workflows. This creates an intentional processing
pause during a content rollout. When enablement is requested, the pipeline waits for a successful
post-enable run from both scheduled workflows. The request-triggered processor and durable
watermark require a controlled root-thread request plus Azure Table data-plane access for
end-to-end acceptance; routine rollouts do not generate a production request or test incident.
The release job consumes the
`TeamsIcmDeployment` artifact produced by the build, so the deployed files are the exact files
validated and built from that source revision.

### Validate the health check without deploying

Run the focused Pester 5 regression tests on Windows:

```powershell
Invoke-Pester eng/deployment/tests/TeamsIcmHealthCheck.Tests.ps1 -Output Detailed
```

The tests execute the health-check code extracted from the deployment template, exercise the
Windows `.cmd` argument boundary, and cover fresh successful runs, stale or failed runs, request
errors, and timeouts. They do not require Azure access or change any resources.

To check the live run-history request using an existing Azure CLI login, run this read-only
command for each scheduled workflow:

```powershell
$workflowResourceId = '/subscriptions/a4fc5514-21a9-4296-bfaf-5c7ee7fa35d1' +
  '/resourceGroups/dnceng-teams-icm-production/providers/Microsoft.Logic/workflows/' +
  'dnceng-teams-icm-connector' # Also check dnceng-teams-icm-latency-monitor.
az rest --method get `
  --url "https://management.azure.com$workflowResourceId/runs?api-version=2016-06-01" `
  --url-parameters '$top=20' `
  --output json
```

Keep `$top` in `--url-parameters`: an ampersand in an unquoted URL can be interpreted by
Windows `az.cmd` as a command separator. These checks do not enable workflows or submit an
intake request and do not replace end-to-end acceptance.

The `Dotnet Engineering services` WIF service connection uses application
`fc1eb341-aea4-4a11-8f80-d14b8775b2ba`. Its inherited assignment on the target subscription
resolves to `Owner`, which supplies both resource deployment and role-assignment permissions. The
pipeline verifies that effective permission before changing production.

Production Grafana rules for the connector, processor, and latency monitor route through the
existing `amg-icm-ddfun-customer-requests` contact point. The Azure Monitor alerts continue to
provide direct email notification as an independent fallback if Grafana cannot deliver an IcM
notification.

Resolve the processor identity's application ID from the deployment output:

```powershell
$principalId = az deployment group show `
  --subscription a4fc5514-21a9-4296-bfaf-5c7ee7fa35d1 `
  --resource-group dnceng-teams-icm-production `
  --name <deployment-name> `
  --query properties.outputs.logicAppPrincipalId.value `
  --output tsv

az ad sp show --id $principalId --query appId --output tsv
```

The ICM Provider authorizes the token's `appid` or `azp` claim, not the service principal object ID.

## Controlled enablement

Do not enable the workflows until the architecture, identity, routing, alerting, and DDFun
readiness gates are recorded as complete on AB#12465.

During the attended rollout:

1. Enable the connector, processor, and latency-monitor workflows through a Bicep deployment with
   `workflowEnabled=true`.
2. Post one clearly labeled controlled root-thread request.
3. Confirm one IcM routed to the destination for the current time (FR DRI - Prague during ProdCon
   coverage hours, otherwise .NET Eng Services Platform), one thread reply, and `ReplyPosted` state.
4. Confirm a reply does not create an IcM and replaying the root does not create another IcM.
5. Confirm the two-minute incomplete-thread alert objective and failed-run alert delivery.
6. Resolve the controlled incident and keep the channel marked pre-launch until every Phase 2 gate
   passes.

If short-interval polling is not reliable, restore the Teams connector's fixed three-minute
`When a new channel message is added` trigger while preserving the processor and idempotency table.

## Pilot cleanup

After production acceptance, remove the `dnceng-teams-icm-pilot` resource group, its authorized
Teams connection, provider allowlist entry, test channel resources, role assignments, alerts, and
remaining pilot artifacts. Do not remove pilot resources before the production rollback window
ends.
