<#
.SYNOPSIS
    Reports or manages the Azure Monitor automation profile.

.PARAMETER ResourceGroupName
    Resource group containing the lab.

.PARAMETER WorkloadName
    Workload name used when the lab was deployed.

.PARAMETER Cleanup
    Remove the profile's action group and scheduled-query alerts.

.PARAMETER ConfirmCleanup
    Required with -Cleanup to perform deletion.

.PARAMETER Pause
    Disable the profile's scheduled audit tasks.

.PARAMETER Resume
    Enable the profile's scheduled audit tasks.

.PARAMETER RunNow
    Compatibility option. Immediate scheduled-task runs are not supported.

.PARAMETER TaskName
    Scheduled task named in the -RunNow message.
#>

[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)]
    [string]$ResourceGroupName,

    [Parameter()]
    [ValidateLength(3, 10)]
    [string]$WorkloadName = 'srelab',

    [Parameter()]
    [switch]$Cleanup,

    [Parameter()]
    [switch]$ConfirmCleanup,

    [Parameter()]
    [switch]$Pause,

    [Parameter()]
    [switch]$Resume,

    [Parameter()]
    [switch]$RunNow,

    [Parameter()]
    [ValidateSet('daily-rbac-cost-network-audit', 'hourly-automation-health')]
    [string]$TaskName = 'hourly-automation-health'
)

$ErrorActionPreference = 'Stop'
$profileResources = @(
    @{ Type = 'Microsoft.Insights/scheduledQueryRules'; Name = "alert-$WorkloadName-pod-restarts" },
    @{ Type = 'Microsoft.Insights/scheduledQueryRules'; Name = "alert-$WorkloadName-http-5xx" },
    @{ Type = 'Microsoft.Insights/scheduledQueryRules'; Name = "alert-$WorkloadName-pod-failures" },
    @{ Type = 'Microsoft.Insights/scheduledQueryRules'; Name = "alert-$WorkloadName-crashloop-oom" },
    @{ Type = 'Microsoft.Insights/actionGroups'; Name = "ag-$WorkloadName" }
)

if ($Cleanup -and -not $ConfirmCleanup) {
    throw 'Cleanup requires both -Cleanup and -ConfirmCleanup.'
}

if (@($Pause, $Resume, $RunNow, $Cleanup | Where-Object { $_ }).Count -gt 1) {
    throw 'Choose only one of -Pause, -Resume, -RunNow, or -Cleanup.'
}

if ($RunNow) {
    Write-Warning "Immediate execution of '$TaskName' is not supported. Use the scheduled run in SRE Agent > Automation."
    exit 2
}

if ($Pause -or $Resume) {
    $agent = az resource list --resource-group $ResourceGroupName --resource-type Microsoft.App/agents --query '[0]' -o json 2>$null | ConvertFrom-Json
    if ($LASTEXITCODE -ne 0 -or $null -eq $agent) { throw "No SRE Agent found in $ResourceGroupName." }
    $detail = az resource show --ids $agent.id --api-version 2025-05-01-preview -o json 2>$null | ConvertFrom-Json
    $endpoint = $detail.properties.agentEndpoint
    $token = az account get-access-token --resource https://azuresre.dev --query accessToken -o tsv 2>$null
    if ([string]::IsNullOrWhiteSpace($endpoint) -or [string]::IsNullOrWhiteSpace($token)) { throw 'Could not resolve SRE Agent endpoint or token.' }

    function Invoke-TaskApi {
        param([ValidateSet('GET', 'PUT')][string]$Method, [string]$Path, [string]$Body)
        $curlArgs = @('-sS', '--max-time', '30', '-w', "`n%{http_code}", '-X', $Method, "$endpoint$Path", '-H', "Authorization: Bearer $token")
        if ($Body) {
            $curlArgs += @('-H', 'Content-Type: application/json', '--data-binary', '@-')
            $output = $Body | & curl @curlArgs
        }
        else {
            $output = & curl @curlArgs
        }
        if ($LASTEXITCODE -ne 0) { throw "Scheduled task API request failed: $Method $Path (curl exit $LASTEXITCODE)." }
        $lines = ($output -join "`n") -split "`n"
        $code = 0
        [void][int]::TryParse($lines[-1].Trim(), [ref]$code)
        return @{ StatusCode = $code; Body = if ($lines.Count -gt 1) { ($lines[0..($lines.Count - 2)]) -join "`n" } else { '' } }
    }

    $desiredStatus = if ($Resume) { 'Active' } else { 'Paused' }
    foreach ($auditTask in @('daily-rbac-cost-network-audit', 'hourly-automation-health')) {
        $path = "/api/v2/extendedAgent/scheduledTasks/$auditTask"
        $current = Invoke-TaskApi -Method GET -Path $path
        if ($current.StatusCode -ne 200) { throw "Could not read $auditTask (HTTP $($current.StatusCode))." }
        $task = $current.Body | ConvertFrom-Json
        if ($task.properties.status -eq $desiredStatus) {
            Write-Host "  ✅ $auditTask is already $desiredStatus" -ForegroundColor Green
            continue
        }
        if ($task.properties.status -notin 'Active', 'Paused') {
            throw "Cannot change $auditTask from status '$($task.properties.status)' to $desiredStatus."
        }
        if (-not $PSCmdlet.ShouldProcess("$ResourceGroupName/$auditTask", "Set scheduled task status to $desiredStatus")) { continue }

        $task.properties.status = $desiredStatus
        $body = $task | ConvertTo-Json -Depth 20 -Compress
        $updated = Invoke-TaskApi -Method PUT -Path $path -Body $body
        if ($updated.StatusCode -lt 200 -or $updated.StatusCode -ge 300) { throw "Could not update $auditTask (HTTP $($updated.StatusCode))." }
        $verified = Invoke-TaskApi -Method GET -Path $path
        if ($verified.StatusCode -ne 200) { throw "Could not verify $auditTask (HTTP $($verified.StatusCode))." }
        $actualStatus = ($verified.Body | ConvertFrom-Json).properties.status
        if ($actualStatus -ne $desiredStatus) { throw "Expected $auditTask to be $desiredStatus, got '$actualStatus'." }
        Write-Host "  ✅ $auditTask is $actualStatus" -ForegroundColor Green
    }
    exit 0
}

foreach ($resource in $profileResources) {
    $id = az resource show --resource-group $ResourceGroupName --resource-type $resource.Type --name $resource.Name --query id -o tsv 2>$null
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($id)) {
        Write-Host "  - $($resource.Type)/$($resource.Name): not configured" -ForegroundColor Gray
        continue
    }

    if ($Cleanup) {
        if ($PSCmdlet.ShouldProcess($id, 'Delete Azure Monitor profile resource')) {
            az resource delete --ids $id --only-show-errors
            if ($LASTEXITCODE -ne 0) { throw "Failed to delete $id" }
            Write-Host "  ✅ Removed $($resource.Type)/$($resource.Name)" -ForegroundColor Green
        }
    }
    else {
        $state = az resource show --ids $id --query properties.enabled -o tsv 2>$null
        Write-Host "  ✅ $($resource.Type)/$($resource.Name): enabled=$state" -ForegroundColor Green
    }
}

if (-not $Cleanup) {
    Write-Host 'Profile is read-only inspected. Use -Cleanup -ConfirmCleanup to remove it.' -ForegroundColor Cyan
}
