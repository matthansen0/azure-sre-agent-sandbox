# Azure SRE Agent sandbox: live test playbook

Use this checklist when asked to verify the lab end to end. The [lab guide](docs/LAB-GUIDE.md),
[scenario guide](docs/BREAKABLE-SCENARIOS.md), and [setup guide](docs/SRE-AGENT-SETUP.md)
define what users are expected to try. Check them for new or changed workflows before each run.

## 1. Confirm the target and establish a baseline

- Verify the active Azure account, subscription, resource group, AKS cluster, and SRE Agent.
  Only deploy or inject faults in an explicitly authorized disposable lab. Use synthetic data:
  the default Store Admin is public and unauthenticated.
- For a new deployment, check [supported regions](https://learn.microsoft.com/azure/sre-agent/supported-regions)
  and quota. Use `-LabScopedRbac`; verify the agent and Grafana managed identities have no
  assignments outside the lab resource group and its resources. That switch does not remove
  existing grants. Don't expand RBAC or approve on-behalf-of access to make a test pass.
- Before deploying or running `kubectl`, set `KUBECONFIG` to a dedicated temporary file.
  Verify `kubectl config current-context` points to the intended AKS cluster. Restore the
  previous environment setting and remove the temporary kubeconfig when done.

Example for the default lab, from the repository root in PowerShell:

```powershell
$rg = 'rg-srelab-eastus2'
az account show --query '{subscription:name,id:id,tenant:tenantId}' -o table
$previousKubeconfig = $env:KUBECONFIG
$labKubeconfig = New-TemporaryFile
$env:KUBECONFIG = $labKubeconfig.FullName

# Only if a new deployment was authorized:
./scripts/deploy.ps1 -Location eastus2 -LabScopedRbac -WhatIf
./scripts/deploy.ps1 -Location eastus2 -LabScopedRbac -Yes

# On the deployed lab:
az aks get-credentials -g $rg -n aks-srelab --file $env:KUBECONFIG --overwrite-existing
kubectl config current-context
./scripts/validate-deployment.ps1 -ResourceGroupName $rg
./scripts/verify-telemetry.ps1 -ResourceGroupName $rg
./scripts/verify-sre-agent-configuration.ps1 -ResourceGroupName $rg -RequireMicrosoftLearnMcp
```

Confirm fresh `ContainerLogV2` and `KubePodInventory` data, indexed runbooks, both
standard custom agents, and Review mode for the response plan and schedules.
Get endpoints from deployment output or the live Services, not old test notes.
Open the storefront in a browser, add a product, and verify checkout returns
HTTP 201, shows confirmation, and clears the cart. Verify the catalog and Store
Admin order list also work. The automatic worker is scaled to zero by default.

## 2. Exercise every fault, one at a time

Use [the scenario runner](scripts/run-demo-scenario.ps1) for each manifest in
[`k8s/scenarios/`](k8s/scenarios/). Set the output directory outside the worktree:

```powershell
$evidence = Join-Path ([System.IO.Path]::GetTempPath()) "sre-lab-evidence-$([guid]::NewGuid())"
Get-ChildItem ./k8s/scenarios -Filter '*.yaml' | Sort-Object Name | ForEach-Object {
    pwsh -NoProfile -File ./scripts/run-demo-scenario.ps1 -ResourceGroupName $rg `
        -Scenario $_.BaseName -OutputDirectory $evidence
    if ($LASTEXITCODE -ne 0) { throw "Scenario $($_.BaseName) failed. Verify recovery before continuing." }
}
```

The runner verifies baseline, fault, restoration, and recovery. It marks
agent, approval, and alert stages as `not-observed` and does not cover all
customer checks below. Use matching alert investigations or replay the fault
manually and investigate while it is active. Ask an open-ended question
first; compare the agent's diagnosis with Kubernetes events, logs, metrics,
or actual requests.
Use bounded waits and a `finally` cleanup for manual runs. Reapply
[`k8s/base/application.yaml`](k8s/base/application.yaml) and remove only
scenario-created resources, such as `deny-order-service` and the extra test
deployments. `fix-all` alone does not remove them.

| Scenario | Expected evidence beyond a successful apply |
| --- | --- |
| `oom-killed` | `OOMKilled` at 16 MiB; valid checkout fails and returns to 201 after recovery. |
| `crash-loop` | Product-service startup exits with code 1; catalog fails and returns to 200. |
| `image-pull-backoff` | Kubelet cannot pull the invalid tag; Store Admin order list fails and recovers. |
| `high-cpu` | Measure at least 500m on an injected stress pod and tie it to the workload. Don't infer a customer slowdown without measuring it. |
| `pending-pods` | Five pods request 8 CPU and 32 GiB each and cannot schedule; compare with node allocatable capacity and Grafana's Pending count. |
| `probe-failure` | The liveness probe hits the wrong path and restarts the test container; don't claim a storefront outage. |
| `network-block` | The deny policy makes checkout time out while pod health and Service endpoints remain intact; checkout returns to 201. |
| `missing-config` | Test pods fail to start; Kubernetes events identify the missing ConfigMap. |
| `mongodb-down` | Catalog and checkout still work, but Store Admin fails or times out. Submit a valid order with a unique synthetic customer ID; verify it stays in RabbitMQ, appears in Store Admin after recovery, and persists after marking it complete. |
| `service-mismatch` | Order pods stay Ready but the selector matches no endpoints; checkout goes 201, then 502, then back to 201. |
| `bad-rollout` | Rollout completes and `/health` stays 200, but the public catalog returns 502. Verify the changed upstream and confirm a restored revision returns 200. |

For API checkout checks, `POST /api/orders` with a string `customerId` and a
non-empty `items` array. Each item needs a numeric `productId`, `quantity`, and
`price` from a valid catalog selection. HTTP 201 proves acceptance, not
persistence or fulfillment.

## 3. Verify alerts, approvals, and automation

- **Alerts:** Confirm each of the four Azure Monitor rules (restarts, crash/OOM,
  pod failures, HTTP 5xx) opens an incident and routes to `incident-handler`.
  Check the completed investigation against the matching fault and timestamp.
  Use the [alert-to-scenario mapping](docs/SRE-AGENT-SETUP.md#azure-monitor-automation-profile);
  not every fault should trigger an alert. Allow for ingestion and rule evaluation.
- **Review:** In a signed-in [SRE Agent portal](https://sre.azure.com) session,
  request a narrowly scoped repair, such as restoring the order Service selector.
  Verify a native pending action, the exact command and target, and no change
  before approval. Test Deny and Approve as separate attempts; independently
  verify no change after Deny and working checkout after Approve. Repeat the
  approval and verification for other documented remediation flows. An agent
  recommendation, a pending execution, or a manual recovery is not an approval
  pass. If the terminal API doesn't surface the action or accept a decision,
  record the decision step as blocked; don't try to bypass Review.
- **Schedules:** Require a completed report, not just a task object or start
  message. Verify hourly health, daily health with `cluster-health-monitor`,
  and the daily RBAC/cost/network audit. For daily tasks, use uniquely named,
  single-run test copies on a near-term UTC cron if needed; remove them and
  verify the originals are unchanged. Check that the audit reports unavailable
  data without escalating. Exercise `-Pause -WhatIf`, `-Pause`, and `-Resume`
  with live state checks, then restore the initial state. `-RunNow` is unsupported.
- **Other surfaces:** Exercise `menu` and the documented read-only `az sre`
  commands from the [README](README.md#inspect-sre-agent-from-the-terminal-preview).
  Prove the Microsoft Learn connector makes a live tool call. Compare the
  Grafana **Pods pending** panel to Kubernetes during and after the fault.
  The dashboard data path and the optional embedded agent pane are separate tests.

## 4. Close out and report

- Browser authentication is separate from terminal Azure authentication.
  Configure and test the embedded Grafana pane, GitHub, and Outlook only with
  approved scopes, test targets, and an authenticated session. Otherwise record
  each as blocked or skipped. Review mode alone does not gate connector sends.
- Run the deployment validator again. Confirm healthy public endpoints, no
  leftover faults or temporary schedules, and the original automation state.
  Use cleanup previews where supported. Test destructive cleanup only on a
  separately authorized disposable environment; do not destroy the lab as a
  side effect of testing.
- Restore `$env:KUBECONFIG = $previousKubeconfig` and remove the isolated file
  with `Remove-Item -LiteralPath $labKubeconfig.FullName`.
- Keep redacted evidence outside the repository. For each workflow capture UTC
  timestamps, expected and observed results, independent checks, thread IDs
  when appropriate, and recovery. Report **passed**, **failed**, **blocked**,
  and **skipped** separately. Don't publish live identifiers or raw traces in
  public issues. Tell the user whether the lab is still running and billable.
