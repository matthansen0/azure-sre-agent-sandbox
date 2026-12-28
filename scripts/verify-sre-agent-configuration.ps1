<#
.SYNOPSIS
    Verifies the expected SRE Agent configuration state.

.PARAMETER ResourceGroupName
    Name of the resource group containing the SRE Agent.

.PARAMETER WorkloadName
    Workload name used when the lab was deployed.

.EXAMPLE
    .\verify-sre-agent-configuration.ps1 -ResourceGroupName "rg-srelab-eastus2"
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string]$ResourceGroupName,

    [Parameter()]
    [ValidateLength(3, 10)]
    [string]$WorkloadName = 'srelab',

    [Parameter()]
    [switch]$RequireMicrosoftLearnMcp
)

$ErrorActionPreference = 'Stop'
$failures = [System.Collections.Generic.List[string]]::new()

function Add-Failure {
    param([Parameter(Mandatory)][string]$Component, [Parameter(Mandatory)][string]$Reason)
    [void]$failures.Add("${Component}: $Reason")
    Write-Host "  ❌ ${Component}: $Reason" -ForegroundColor Red
}

function Invoke-DataplaneApi {
    param(
        [Parameter(Mandatory)][string]$Url,
        [Parameter(Mandatory)][string]$Token
    )

    $output = & curl -sS --max-time 25 -w "`n%{http_code}" -H "Authorization: Bearer $Token" $Url 2>&1
    $lines = ($output -join "`n") -split "`n"
    $statusCode = 0
    [void][int]::TryParse($lines[-1].Trim(), [ref]$statusCode)
    $body = if ($lines.Count -gt 1) { ($lines[0..($lines.Count - 2)]) -join "`n" } else { '' }
    return @{ StatusCode = $statusCode; Body = $body }
}

Write-Host "Verifying SRE Agent configuration in $ResourceGroupName..." -ForegroundColor Cyan

$agentListRaw = az resource list --resource-group $ResourceGroupName --resource-type "Microsoft.App/agents" --output json 2>$null | Out-String
if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($agentListRaw)) {
    throw "Could not list SRE Agent resources in $ResourceGroupName."
}

$agents = @($agentListRaw | ConvertFrom-Json)
if ($agents.Count -ne 1) {
    throw "Expected exactly one SRE Agent in $ResourceGroupName; found $($agents.Count)."
}

$agentId = $agents[0].id
$agentDetailRaw = az resource show --ids $agentId --api-version 2025-05-01-preview --output json 2>$null | Out-String
$agentDetail = $agentDetailRaw | ConvertFrom-Json
$agentEndpoint = $agentDetail.properties.agentEndpoint
if ([string]::IsNullOrWhiteSpace($agentEndpoint)) {
    throw 'SRE Agent endpoint is missing.'
}

if ($agentDetail.properties.incidentManagementConfiguration.type -eq 'AzMonitor') {
    Write-Host '  ✅ Azure Monitor incident platform' -ForegroundColor Green
}
else {
    Add-Failure -Component 'Azure Monitor incident platform' -Reason 'Expected incidentManagementConfiguration.type=AzMonitor'
}

$connectorUrl = "https://management.azure.com${agentId}/connectors/azure-monitor?api-version=2025-05-01-preview"
$connectorRaw = az rest --method get --url $connectorUrl --only-show-errors --output json 2>$null | Out-String
if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($connectorRaw)) {
    Add-Failure -Component 'Portal connector/azure-monitor' -Reason 'ARM connector could not be read'
}
else {
    try {
        $connectorState = $connectorRaw | ConvertFrom-Json
        if ($connectorState.properties.dataConnectorType -eq 'AzureMonitor' -and
            $connectorState.properties.provisioningState -eq 'Succeeded') {
            Write-Host '  ✅ Portal connector/azure-monitor' -ForegroundColor Green
        }
        else {
            Add-Failure -Component 'Portal connector/azure-monitor' -Reason 'Connector type or provisioning state did not match'
        }
    }
    catch {
        Add-Failure -Component 'Portal connector/azure-monitor' -Reason 'ARM response was not valid JSON'
    }
}
Write-Host '  ℹ️  Outlook email is optional and requires interactive portal setup.' -ForegroundColor Gray

$token = az account get-access-token --resource https://azuresre.dev --query accessToken -o tsv 2>$null
if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($token)) {
    throw 'Could not acquire an SRE Agent dataplane access token.'
}

$monitorResources = @(az resource list --resource-group $ResourceGroupName --output json 2>$null | ConvertFrom-Json)
$requiredAlertNames = @(
    "alert-$WorkloadName-pod-restarts",
    "alert-$WorkloadName-http-5xx",
    "alert-$WorkloadName-pod-failures",
    "alert-$WorkloadName-crashloop-oom"
)
foreach ($alertName in $requiredAlertNames) {
    if (@($monitorResources | Where-Object { $_.type -eq 'Microsoft.Insights/scheduledQueryRules' -and $_.name -eq $alertName }).Count -eq 1) {
        Write-Host "  ✅ Azure Monitor alert/$alertName" -ForegroundColor Green
    }
    else {
        Add-Failure -Component "Azure Monitor alert/$alertName" -Reason 'Expected alert resource was not found'
    }
}

$actionGroupName = "ag-$WorkloadName"
if (@($monitorResources | Where-Object { $_.type -eq 'Microsoft.Insights/actionGroups' -and $_.name -eq $actionGroupName }).Count -eq 1) {
    Write-Host "  ✅ Azure Monitor action group/$actionGroupName" -ForegroundColor Green
}
else {
    Add-Failure -Component "Azure Monitor action group/$actionGroupName" -Reason 'Expected action group resource was not found'
}
if ($RequireMicrosoftLearnMcp) {
    $checks = @(
        @{ Name = 'Microsoft Learn MCP connector'; Path = '/api/v2/extendedAgent/connectors/microsoft-learn'; Test = {
                param($data)
                $data.name -eq 'microsoft-learn' -and
                $data.properties.dataConnectorType -eq 'Mcp' -and
                $data.properties.endpoint -eq 'https://learn.microsoft.com/api/mcp' -and
                'microsoft-learn_microsoft_docs_search' -in $data.properties.extendedProperties.toolsVisibleToMetaAgent
            } }
    )
}
else {
    $checks = @()
    Write-Host '  ℹ️  Microsoft Learn MCP connector verification not requested.' -ForegroundColor Gray
}

$checks += @(
    @{ Name = 'Knowledge base'; Path = '/api/v1/AgentMemory/files'; Test = { param($data) @($data.files | Where-Object { $_.isIndexed }).Count -gt 0 } },
    @{ Name = 'Custom agents'; Path = '/api/v2/extendedAgent/agents'; Test = {
            param($data)
            $actualNames = @($data.value | ForEach-Object { $_.name })
            $expectedNames = @('incident-handler', 'cluster-health-monitor')
            return @($expectedNames | Where-Object { $_ -in $actualNames }).Count -eq $expectedNames.Count
        } },
    @{ Name = 'Azure Monitor connector'; Path = '/api/v2/extendedAgent/connectors/azure-monitor'; Test = { param($data) $null -ne $data } },
    @{ Name = 'Daily health task in Review mode'; Path = '/api/v2/extendedAgent/scheduledTasks/daily-health-check'; Test = {
            param($data) $data.properties.agentMode -eq 'review' -and $data.properties.agent -eq 'cluster-health-monitor'
        } },
    @{ Name = 'Daily RBAC/cost/network audit task in Review mode'; Path = '/api/v2/extendedAgent/scheduledTasks/daily-rbac-cost-network-audit'; Test = {
            param($data) $data.properties.agentMode -eq 'review'
        } },
    @{ Name = 'Hourly automation health task in Review mode'; Path = '/api/v2/extendedAgent/scheduledTasks/hourly-automation-health'; Test = {
            param($data) $data.properties.agentMode -eq 'review'
        } },
    @{ Name = 'AKS incident response filter'; Path = '/api/v1/incidentplayground/filters/aks-pod-failure-handler'; Test = {
            param($data)
            $data.id -eq 'aks-pod-failure-handler' -and
            $data.isEnabled -eq $true -and
            $data.isDeleted -ne $true -and
            $data.handlingAgent -eq 'incident-handler' -and
            $data.agentMode -eq 'review' -and
            [string]::IsNullOrEmpty($data.impactedService) -and
            (@($data.priorities | Sort-Object) -join ',') -eq 'Sev1,Sev2' -and
            $data.titleContains -eq "alert-$WorkloadName-"
        } },
    @{ Name = 'AKS incident response handler'; Path = '/api/v2/extendedAgent/agents/incident-handler'; Test = { param($data) $data.name -eq 'incident-handler' } }
)

foreach ($check in $checks) {
    $response = Invoke-DataplaneApi -Url "$agentEndpoint$($check.Path)" -Token $token
    if ($response.StatusCode -ne 200) {
        Add-Failure -Component $check.Name -Reason "HTTP $($response.StatusCode)"
        continue
    }

    try {
        $data = $response.Body | ConvertFrom-Json
        if (& $check.Test $data) {
            Write-Host "  ✅ $($check.Name)" -ForegroundColor Green
        }
        else {
            Add-Failure -Component $check.Name -Reason 'Expected state was not found'
        }
    }
    catch {
        Add-Failure -Component $check.Name -Reason 'Response was not valid JSON'
    }
}

if ($RequireMicrosoftLearnMcp -and -not @($failures | Where-Object { $_ -like 'Microsoft Learn MCP connector:*' })) {
    $deadline = (Get-Date).AddSeconds(90)
    do {
        $statusResponse = Invoke-DataplaneApi -Url "$agentEndpoint/api/v2/extendedAgent/connectors/microsoft-learn/status" -Token $token
        $statusDetail = "HTTP $($statusResponse.StatusCode)"
        if ($statusResponse.StatusCode -eq 200) {
            try {
                $status = ConvertFrom-Json -InputObject $statusResponse.Body -ErrorAction Stop
            }
            catch {
                $statusDetail = 'Status response was not valid JSON'
                break
            }
            if ($status.healthy -eq $true -and $status.status -eq 'Connected' -and $status.details.tools -gt 0) {
                Write-Host "  ✅ Microsoft Learn MCP connected ($($status.details.tools) tools)" -ForegroundColor Green
                $statusDetail = $null
                break
            }
            $statusDetail = "Status '$($status.status)', healthy=$($status.healthy), tools=$($status.details.tools)"
        }
        Start-Sleep -Seconds 5
    } while ((Get-Date) -lt $deadline)
    if ($statusDetail) {
        Add-Failure -Component 'Microsoft Learn MCP connection' -Reason $statusDetail
    }
}

if ($failures.Count -gt 0) {
    Write-Host "`nSRE Agent verification failed with $($failures.Count) failure(s)." -ForegroundColor Red
    $failures | ForEach-Object { Write-Host "  - $_" -ForegroundColor Red }
    exit 1
}

Write-Host "`nSRE Agent expected state verified." -ForegroundColor Green
