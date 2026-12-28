# Azure SRE Agent Demo Lab 🔧

A fully automated Azure environment for demonstrating **Azure SRE Agent** capabilities. Deploy a breakable multi-service application on AKS and let SRE Agent diagnose and fix the issues!

## 🎯 What This Lab Provides

- **Azure Kubernetes Service (AKS)** with a multi-pod e-commerce demo application
- **11 breakable scenarios** for demonstrating SRE Agent diagnosis
- **Azure SRE Agent** deployed automatically via Bicep for AI-powered diagnostics
- **SRE Agent configuration layer**: Knowledge base runbooks, custom agents, connectors, and scheduled tasks
- **Full observability stack**: Log Analytics, Application Insights, Managed Grafana
- **Working observability views**: Container Insights ingestion verification and an AKS Grafana dashboard
- **Ready-to-use scripts** for deployment and teardown
- **Dev container** for consistent development experience

[![repologbook.com](https://repoanalyticsprod4rquhaw.z19.web.core.windows.net/badges/1MnY7iHYBSlfgcqUa-ct9w.svg)](https://repologbook.com/)

## 🚀 Quick Start

### Prerequisites

- Azure subscription with Owner/Contributor access
- Access to a [supported Azure SRE Agent region](https://learn.microsoft.com/azure/sre-agent/supported-regions)
- [Azure CLI](https://docs.microsoft.com/cli/azure/install-azure-cli) with Bicep CLI 0.32.4 or later
- `kubectl` and `kubelogin` (`az aks install-cli`)
- [VS Code](https://code.visualstudio.com/) with [Dev Containers extension](https://marketplace.visualstudio.com/items?itemName=ms-vscode-remote.remote-containers) (optional but recommended)

![Menu](media/menu.png)

### Deploy

```powershell
# 1. Login to Azure
az login --use-device-code

# 2. Deploy infrastructure (~15-25 minutes)
.\scripts\deploy.ps1 -Location eastus2 -Yes
```

The deployment preflight verifies required AKS provider and subscription feature
registration, regional VM size availability, and sufficient vCPU quota.

The standard deployment includes the Azure Monitor automation profile: four
one-minute log alerts, the default action group, and scheduled SRE Agent health
and audit tasks.

Inspect or explicitly remove the default profile with:

```powershell
.\scripts\manage-azure-monitor-profile.ps1 -ResourceGroupName "rg-srelab-eastus2"
.\scripts\manage-azure-monitor-profile.ps1 -ResourceGroupName "rg-srelab-eastus2" -Cleanup -ConfirmCleanup
```

> 💡 **Tip**: Type `menu` in the terminal to see all available commands including break scenarios, fix commands, and kubectl shortcuts.

## 💥 Breaking Things (The Fun Part!)

Once deployed, you can break the application using shortcut commands:

```bash
# Out of Memory scenario
break-oom

# CrashLoopBackOff
break-crash

# Image Pull failure
break-image

# See all scenarios
menu
```

To restore:
```bash
fix-all
```

## 🤖 Using SRE Agent

After deployment, `deploy.ps1` automatically configures the SRE Agent with:

- **Knowledge base** — Runbooks for each failure category (pod failures, networking, dependencies, resource exhaustion) plus app architecture and incident report templates
- **Custom agents** — `incident-handler` (alert investigation), `cluster-health-monitor` (proactive checks), and optionally `code-analyzer` (GitHub source code RCA)
- **Connectors** — Azure Monitor and Microsoft Learn MCP, with optional Outlook email and GitHub MCP source-code search
- **Scheduled tasks** — daily health, daily RBAC/cost/network audit, and hourly automation-health checks
- **Incident response** — Azure Monitor platform with an enabled Review-mode AKS response plan

### Getting Started

1. **Open the SRE Agent Portal** — the URL is displayed in deployment output, or visit [sre.azure.com](https://sre.azure.com)
2. **Verify configuration** — check Builder > Agent Canvas, Knowledge Files
3. **Break something** — `break-oom`, `break-crash`, etc.
4. **Ask the agent to investigate** — or let the default response plan handle a matching alert
5. **Ask it to diagnose**:
   - "Why are pods crashing in the pets namespace?"
   - "Run a health check on my cluster"
   - "Trace the dependency chain — what broke first?"

### Adding GitHub Integration

To enable source code analysis and automated issue creation:

```powershell
.\scripts\configure-sre-agent.ps1 `
    -ResourceGroupName "rg-srelab-eastus2" `
    -GitHubPat $env:GITHUB_PAT `
    -GitHubRepo "owner/repo" `
    -GitHubBranch "main"
```

This repository provides infrastructure, Kubernetes manifests, automation, and
runbook context. For application service-code RCA, connect the upstream
`Azure-Samples/aks-store-demo` repository or your fork; that source code is not
vendored here. GitHub issue creation remains reviewable and scoped to the
selected repository and branch, and pull-request writes are prohibited.

See [docs/SRE-AGENT-SETUP.md](docs/SRE-AGENT-SETUP.md) for detailed instructions, or [docs/PROMPTS-GUIDE.md](docs/PROMPTS-GUIDE.md) for a full catalog of prompts to try.

## 💰 Cost Estimate

| Configuration | Daily Cost | Monthly Cost |
|--------------|------------|--------------|
| Default deployment | ~$22-28 | ~$650-850 |
| + SRE Agent | ~$32-38 | ~$950-1,150 |

See [docs/COSTS.md](docs/COSTS.md) for detailed breakdown and optimization tips.

### Observability

The deployment verifies recent Container Insights records in Log Analytics and
provisions the `SRE Lab - AKS Overview` dashboard in Managed Grafana. The Grafana
URL is included in deployment output. To remove only the dashboard:

```powershell
.\scripts\configure-grafana.ps1 -ResourceGroupName "rg-srelab-eastus2" -Cleanup -ConfirmCleanup
```

Container Insights uses the current `ContainerLogV2` profile and verifies the
monitoring agent, DCR association, log records, and Kubernetes inventory before
deployment is considered ready.

For an optional dashboard-side investigation, see the
[Grafana integration demo](docs/LAB-GUIDE.md#bonus-investigate-pending-pods-from-grafana-preview).
The integration is in preview and requires separate connector, access, and
portal configuration; it is not enabled by the deployment.

For repeatable live validation of the lab, see the [end-to-end test playbook](AGENTS.md).

## 🔧 Available Scenarios

| Scenario | Description | SRE Agent Diagnoses |
|----------|-------------|---------------------|
| OOMKilled | Memory limit too low | Memory exhaustion, limit recommendations |
| CrashLoop | App exits immediately | Exit codes, log analysis |
| ImagePullBackOff | Invalid image reference | Registry/image troubleshooting |
| HighCPU | Resource exhaustion | Performance analysis |
| PendingPods | Insufficient cluster resources | Scheduling analysis |
| ProbeFailure | Failing health checks | Probe configuration |
| NetworkBlock | NetworkPolicy blocking traffic | Connectivity analysis |
| MissingConfig | Non-existent ConfigMap | Configuration troubleshooting |
| MongoDBDown | Database offline, cascading failure | Dependency tracing, root cause |
| ServiceMismatch | Wrong Service selector, silent failure | Endpoint/selector analysis |
| Bad Rollout | Catalog returns HTTP 502 although store-front is Ready | Rollout correlation, proxy diagnosis, rollback |

## 🛠️ Commands Reference

### Deployment Scripts (PowerShell)

> **Note**: These PowerShell scripts deploy to Azure and can be run from the dev container, locally on Windows, or on any system with PowerShell Core installed.

| Command | Description |
|---------|-------------|
| `.\scripts\deploy.ps1 -Location eastus2` | Deploy all infrastructure to Azure |
| `.\scripts\deploy.ps1 -WhatIf` | Preview what would be deployed |
| `.\scripts\configure-sre-agent.ps1 -ResourceGroupName <rg>` | Configure SRE Agent (KB, agents, connectors) |
| `.\scripts\validate-deployment.ps1 -ResourceGroupName <rg>` | Verify resources and app are healthy |
| `.\scripts\run-demo-scenario.ps1 -ResourceGroupName <rg> -Scenario oom-killed` | Run, restore, and report one scenario lifecycle |
| `.\scripts\run-demo-scenario.ps1 -ResourceGroupName <rg> -Scenario crash-loop` | Run, restore, and report another scenario lifecycle |
| `.\scripts\run-demo-scenario.ps1 -ResourceGroupName <rg> -Scenario image-pull-backoff` | Run, restore, and report yet another scenario lifecycle |
| `.\scripts\run-demo-scenario.ps1 -ResourceGroupName <rg> -Scenario bad-rollout` | Verify a catalog regression and recovery across store-front revisions |
| `.\scripts\destroy.ps1 -ResourceGroupName <rg>` | Tear down all infrastructure |

### Inspect SRE Agent from the Terminal (Preview)

Install the [official `az sre` extension](https://github.com/microsoft/sre-agent/tree/main/cli#install)
if you want to inspect the lab without opening the portal. These commands are
read-only and use your existing Azure CLI login:

```bash
az sre agent show -g rg-srelab-eastus2 -n sre-srelab --query properties.actionConfiguration.mode -o tsv
az sre automation scheduled-task list --name sre-srelab -g rg-srelab-eastus2 --query '[].{name:name,mode:properties.value.agentMode,state:properties.value.status}' -o table
az sre response-plan list --agent-name sre-srelab -g rg-srelab-eastus2 --query '[].name' -o tsv
```

Use the [SRE Agent portal](https://sre.azure.com) for investigations and
approval decisions. The CLI extension isn't required to deploy the lab.

### Deployment Parameters

**Deploy script parameters:**
- `-Location`: [Supported Azure SRE Agent regions](https://learn.microsoft.com/azure/sre-agent/supported-regions) - Default: `eastus2`
- `-WorkloadName`: Resource prefix - Default: `srelab`
- `-SystemNodeVmSize` / `-UserNodeVmSize`: AKS node VM sizes - Default: `Standard_D2s_v5`
- `-SystemNodeCount` / `-UserNodeCount`: Initial AKS node counts - Defaults: `2` / `3`
- `-SkipRbac`: Skip RBAC assignments if subscription policies block them
- `-LabScopedRbac`: Limit additional agent and Grafana RBAC assignments to the
  lab resource group instead of granting subscription-wide Reader roles
- `-WhatIf`: Preview deployment without making changes
- `-VerboseLogging`: Stream Azure CLI debug output during deployment
- `-Yes`: Skip confirmation prompts (non-interactive mode)

The credential-free Microsoft Learn MCP connector is enabled automatically.

### Kubernetes Commands (kubectl)

| Command | Description |
|---------|-------------|
| `kubectl apply -f k8s/base/application.yaml` | Deploy healthy application |
| `kubectl apply -f k8s/scenarios/<scenario>.yaml` | Apply a break scenario |
| `kubectl get pods -n pets` | Check pod status |
| `kubectl get events -n pets --sort-by='.lastTimestamp'` | View recent events |

## � SRE Agent Configuration

The `sre-config/` directory contains the SRE Agent configuration layer:

```
sre-config/
├── knowledge-base/              # Runbooks uploaded to agent memory
│   ├── aks-pod-failures.md       # OOM, CrashLoop, ImagePull, Pending, Probe, Config
│   ├── network-connectivity.md   # Network policies, selector mismatches, DNS
│   ├── dependency-failures.md    # MongoDB/RabbitMQ outages, cascading analysis
│   ├── resource-exhaustion.md    # CPU, memory, scheduling, node health
│   ├── app-architecture.md       # Service map, dependencies, monitoring queries
│   └── incident-report-template.md # Structured GitHub issue template
├── agents/                       # Custom agent YAML specifications
│   ├── incident-handler-core.yaml  # Log/metric investigation (no GitHub)
│   ├── incident-handler-full.yaml  # Full investigation + GitHub issues
│   ├── cluster-health-monitor.yaml # Proactive health checks
│   └── code-analyzer.yaml          # Source code RCA (requires GitHub)
└── connectors/
    ├── azure-monitor.yaml         # Azure Monitor incident connector
    └── github-mcp.yaml           # GitHub MCP connector template
```

The `sre-config/grafana/` directory holds the Managed Grafana dashboard that
`scripts/configure-grafana.ps1` provisions after deployment:

```
sre-config/
└── grafana/
    └── aks-overview.json          # SRE Lab AKS overview dashboard
```

## 📚 Documentation

- [SRE Agent Setup Guide](docs/SRE-AGENT-SETUP.md) — deployment, RBAC, and configuration
- [Prompts Guide](docs/PROMPTS-GUIDE.md) — prompts, agents, knowledge base, GitHub integration
- [Breakable Scenarios Guide](docs/BREAKABLE-SCENARIOS.md)
- [Cost Estimation](docs/COSTS.md)

## 🤝 Contributing

Contributions welcome! Feel free to open issues or submit PRs.

## 📄 License

MIT License - see [LICENSE](LICENSE) for details.

---

**⚠️ Important Notes:**

- Azure SRE Agent is generally available; individual capabilities and the
  resource API used by this lab may be in preview
- Deploy in a [supported Azure SRE Agent region](https://learn.microsoft.com/azure/sre-agent/supported-regions) available to your subscription
- AKS cluster must **NOT** be a private cluster for SRE Agent to access
- Firewall must allow `*.azuresre.ai`
