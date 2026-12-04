<#
.SYNOPSIS
    Runs one breakable scenario and produces a verified evidence report.

.DESCRIPTION
    Captures a healthy baseline, applies one scenario, verifies the induced
    fault, restores the baseline, validates final health, and writes redacted
    JSON and Markdown reports. Alert, agent, and approval stages are reported
    as not-observed unless an external workflow supplies evidence.

.PARAMETER ResourceGroupName
    Resource group containing the AKS cluster.

.PARAMETER Scenario
    Scenario manifest name without the .yaml extension.

.PARAMETER OutputDirectory
    Directory for evidence reports.

.PARAMETER FaultTimeoutSeconds
    Maximum time to wait for the scenario fault to become observable.

.EXAMPLE
    .\run-demo-scenario.ps1 -ResourceGroupName rg-srelab-eastus2 -Scenario oom-killed
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string]$ResourceGroupName,

    [Parameter(Mandatory)]
    [ValidateSet('oom-killed', 'crash-loop', 'image-pull-backoff', 'high-cpu', 'pending-pods', 'probe-failure', 'network-block', 'missing-config', 'mongodb-down', 'service-mismatch', 'bad-rollout')]
    [string]$Scenario,

    [Parameter()]
    [string]$OutputDirectory = (Join-Path $PSScriptRoot '..\evidence'),

    [Parameter()]
    [ValidateRange(30, 1800)]
    [int]$FaultTimeoutSeconds = 180
)

$ErrorActionPreference = 'Stop'
$started = Get-Date
$scenarioPath = Join-Path $PSScriptRoot "..\k8s\scenarios\$Scenario.yaml"
$baselinePath = Join-Path $PSScriptRoot '..\k8s\base\application.yaml'
$validatePath = Join-Path $PSScriptRoot 'validate-deployment.ps1'
$events = [System.Collections.Generic.List[object]]::new()
$restoreRequired = $false
$scenarioOnlyResources = @()
$previousKubeconfig = $env:KUBECONFIG
$kubeconfig = $null
$faultApp = @{
    'oom-killed' = 'order-service'
    'crash-loop' = 'product-service'
    'image-pull-backoff' = 'makeline-service'
    'high-cpu' = 'cpu-stress-test'
    'pending-pods' = 'resource-hog'
    'probe-failure' = 'unhealthy-service'
    'missing-config' = 'misconfigured-service'
}[$Scenario]

function Add-Stage {
    param([string]$Name, [string]$Status, [string]$Detail = '')
    $entry = [pscustomobject]@{
        stage = $Name
        status = $Status
        detail = $Detail
        timestamp = (Get-Date).ToUniversalTime().ToString('o')
    }
    [void]$events.Add($entry)
    Write-Host "[$Status] $Name$(if ($Detail) { ": $Detail" })" -ForegroundColor $(if ($Status -eq 'passed') { 'Green' } elseif ($Status -eq 'failed') { 'Red' } else { 'Yellow' })
}

function Invoke-ScenarioKubectl {
    param([Parameter(Mandatory)][string[]]$Arguments)

    for ($attempt = 1; $attempt -le 3; $attempt++) {
        $raw = & kubectl @Arguments 2>&1 | Out-String
        if ($LASTEXITCODE -eq 0) { return $raw }
        if ($attempt -eq 3 -or $raw -notmatch 'no such host|connection.+refused|i/o timeout|TLS handshake timeout|context deadline exceeded') {
            throw "kubectl $($Arguments -join ' ') failed: $($raw.Trim())"
        }
        Write-Warning "Temporary Kubernetes API connection failure (attempt $attempt): $($Arguments -join ' ')"
        Start-Sleep -Seconds (5 * $attempt)
    }
}

function Invoke-KubectlJson {
    param([Parameter(Mandatory)][string[]]$Arguments)
    $raw = Invoke-ScenarioKubectl -Arguments ($Arguments + @('-o', 'json'))
    return $raw | ConvertFrom-Json
}

function Get-StoreFrontHttpStatus {
    param([Parameter(Mandatory)][string]$Url)

    $response = & kubectl exec -n pets deployment/store-front -- wget -S -T 5 -O /dev/null $Url 2>&1 | Out-String
    if ($response -match '(?m)^\s*(?:wget: server returned error: )?HTTP/1\.[01] (\d{3})\b') {
        $status = [int]$Matches[1]
        if ($LASTEXITCODE -eq 0 -or $status -ge 400) { return $status }
    }
    Write-Warning "Could not verify an HTTP response from $Url (exec exit code $LASTEXITCODE)."
    return $null
}

function Get-Evidence {
    $pods = Invoke-KubectlJson -Arguments @('get', 'pods', '-n', 'pets')
    $eventsData = Invoke-KubectlJson -Arguments @('get', 'events', '-n', 'pets', '--sort-by=.lastTimestamp')
    $deployments = Invoke-KubectlJson -Arguments @('get', 'deployments', '-n', 'pets')
    $snapshot = [ordered]@{
        pods = @($pods.items | ForEach-Object {
            [pscustomobject]@{
                name = $_.metadata.name
                app = $_.metadata.labels.app
                uid = $_.metadata.uid
                phase = $_.status.phase
                terminating = [bool]$_.metadata.deletionTimestamp
                restarts = @($_.status.containerStatuses | ForEach-Object { $_.restartCount } | Measure-Object -Sum).Sum
                ready = @($_.status.containerStatuses | Where-Object ready).Count
                waitingReasons = @($_.status.containerStatuses | ForEach-Object { $_.state.waiting.reason })
                terminationReasons = @($_.status.containerStatuses | ForEach-Object { $_.state.terminated.reason; $_.lastState.terminated.reason })
                schedulingReason = ($_.status.conditions | Where-Object type -eq 'PodScheduled').reason
            }
        })
        deployments = @($deployments.items | ForEach-Object {
            [pscustomobject]@{ name = $_.metadata.name; ready = $_.status.readyReplicas; desired = $_.spec.replicas; replicas = [int]$_.status.replicas }
        })
        events = @($eventsData.items | Select-Object -Last 50 | ForEach-Object {
            [pscustomobject]@{ reason = $_.reason; type = $_.type; message = $_.message; involvedObject = $_.involvedObject.name; involvedUid = $_.involvedObject.uid }
        })
    }

    switch ($Scenario) {
        'high-cpu' {
            $metrics = @(& kubectl top pod -n pets -l app=cpu-stress-test --no-headers 2>&1)
            if ($LASTEXITCODE -eq 0) {
                $snapshot.cpuUsage = @($metrics | ForEach-Object {
                    if ("$_" -match '^(\S+)\s+(\d+)m\s+\S+') {
                        [pscustomobject]@{ pod = $Matches[1]; millicores = [int]$Matches[2] }
                    }
                })
            }
            else {
                # Metrics Server may not have a sample for a new pod yet.
                $snapshot.cpuMetricsError = $metrics -join ' '
            }
        }
        'service-mismatch' {
            $slices = Invoke-KubectlJson -Arguments @('get', 'endpointslices', '-n', 'pets', '-l', 'kubernetes.io/service-name=order-service')
            $snapshot.orderEndpoints = @($slices.items.endpoints | Where-Object { $_ -and $_.conditions.ready -ne $false }).Count
        }
        'network-block' {
            $result = & kubectl exec -n pets deployment/store-front -- wget -T 5 -O /dev/null http://order-service:3000/health 2>&1
            $snapshot.orderReachable = $LASTEXITCODE -eq 0
            $snapshot.orderProbeTimedOut = -not $snapshot.orderReachable -and ($result -join ' ') -match 'wget:.*timed out'
            if (-not $snapshot.orderReachable) { $snapshot.orderProbeError = $result -join ' ' }
        }
        'bad-rollout' {
            $front = $deployments.items | Where-Object { $_.metadata.name -eq 'store-front' }
            $desired = [int]$front.spec.replicas
            $storeFront = [ordered]@{
                revision = [int]$front.metadata.annotations.'deployment.kubernetes.io/revision'
                rolloutComplete = $desired -gt 0 -and
                    $front.status.observedGeneration -eq $front.metadata.generation -and
                    $front.status.updatedReplicas -eq $desired -and
                    $front.status.availableReplicas -eq $desired -and
                    $front.status.replicas -eq $desired
                healthStatus = $null
                catalogStatus = $null
                productServiceStatus = $null
            }
            if ($storeFront.rolloutComplete) {
                $storeFront.healthStatus = Get-StoreFrontHttpStatus 'http://store-front/health'
                $storeFront.catalogStatus = Get-StoreFrontHttpStatus 'http://store-front/api/products'
                $storeFront.productServiceStatus = Get-StoreFrontHttpStatus 'http://product-service:3002/'
            }
            $snapshot.storeFront = [pscustomobject]$storeFront
        }
    }

    return [pscustomobject]$snapshot
}

function Test-StoreFrontStatus {
    param([Parameter(Mandatory)]$Evidence, [Parameter(Mandatory)][int]$CatalogStatus)

    $front = $Evidence.storeFront
    return $front.rolloutComplete -and $front.revision -gt 0 -and
        $front.healthStatus -eq 200 -and $front.productServiceStatus -eq 200 -and
        $front.catalogStatus -eq $CatalogStatus
}

function Test-FaultObserved {
    param([Parameter(Mandatory)]$Evidence)
    $baselineUids = @($report.baseline.pods.uid)
    $pods = @($Evidence.pods | Where-Object { $_.app -eq $faultApp -and -not $_.terminating -and $_.uid -notin $baselineUids })
    $podEvents = @($Evidence.events | Where-Object { $_.involvedUid -in $pods.uid })
    switch ($Scenario) {
        'oom-killed' { return 'OOMKilled' -in $pods.terminationReasons }
        'crash-loop' { return 'CrashLoopBackOff' -in $pods.waitingReasons -or @($podEvents | Where-Object { $_.reason -eq 'BackOff' -and $_.message -match 'restarting failed container' }).Count -gt 0 }
        'image-pull-backoff' { return 'ErrImagePull' -in $pods.waitingReasons -or 'ImagePullBackOff' -in $pods.waitingReasons }
        'high-cpu' { return @($Evidence.cpuUsage | Where-Object { $_.pod -in $pods.name -and $_.millicores -ge 500 }).Count -gt 0 }
        'pending-pods' { return 'Unschedulable' -in $pods.schedulingReason }
        'probe-failure' { return @($podEvents | Where-Object { $_.reason -eq 'Killing' -and $_.message -match 'failed liveness probe' }).Count -gt 0 }
        'missing-config' { return @($podEvents | Where-Object { $_.reason -in @('FailedMount', 'Failed') -and $_.message -match 'configmap.*nonexistent-configmap.*not found' }).Count -gt 0 }
        'network-block' { return $Evidence.orderProbeTimedOut }
        'mongodb-down' { return @($Evidence.deployments | Where-Object { $_.name -eq 'mongodb' -and $_.desired -eq 0 -and $_.replicas -eq 0 }).Count -eq 1 }
        'service-mismatch' { return $Evidence.orderEndpoints -eq 0 }
        'bad-rollout' {
            return $Evidence.storeFront.revision -gt $report.baseline.storeFront.revision -and
                (Test-StoreFrontStatus -Evidence $Evidence -CatalogStatus 502)
        }
    }
}

New-Item -ItemType Directory -Force -Path $OutputDirectory | Out-Null
$reportBase = Join-Path $OutputDirectory "scenario-$Scenario-$(Get-Date -Format yyyyMMdd-HHmmss)"
$report = [ordered]@{
    scenario = $Scenario
    resourceGroup = $ResourceGroupName
    startedAt = $started.ToUniversalTime().ToString('o')
    stages = $events
    baseline = $null
    fault = $null
    restored = $null
}

try {
    if (-not (Test-Path $scenarioPath) -or -not (Test-Path $baselinePath)) { throw 'Scenario or baseline manifest is missing.' }
    Add-Stage -Name 'baseline' -Status 'running'
    $clusters = @(az aks list --resource-group $ResourceGroupName --query '[].name' --output tsv --only-show-errors)
    if ($LASTEXITCODE -ne 0 -or $clusters.Count -ne 1) { throw "Expected one AKS cluster in $ResourceGroupName; found $($clusters.Count)." }
    $kubeconfig = New-TemporaryFile
    az aks get-credentials --resource-group $ResourceGroupName --name $clusters[0] --file $kubeconfig.FullName --overwrite-existing | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Could not get AKS credentials for $($clusters[0]) in $ResourceGroupName." }
    $env:KUBECONFIG = $kubeconfig.FullName
    $report.baseline = Get-Evidence
    if ($Scenario -eq 'network-block' -and -not $report.baseline.orderReachable) { throw 'The order service must be reachable before applying the network policy.' }
    if ($Scenario -eq 'service-mismatch' -and $report.baseline.orderEndpoints -eq 0) { throw 'The order service must have ready endpoints before applying the selector mismatch.' }
    if ($Scenario -eq 'bad-rollout' -and -not (Test-StoreFrontStatus -Evidence $report.baseline -CatalogStatus 200)) {
        throw 'Store-front must have a completed rollout and serve a healthy catalog before injecting the fault.'
    }
    $baselineResources = @(kubectl create --dry-run=client --validate=false -n pets -f $baselinePath -o name)
    if ($LASTEXITCODE -ne 0) { throw 'Could not enumerate baseline manifest resources.' }
    $scenarioResources = @(kubectl create --dry-run=client --validate=false -n pets -f $scenarioPath -o name)
    if ($LASTEXITCODE -ne 0 -or $scenarioResources.Count -eq 0) { throw 'Could not enumerate scenario manifest resources.' }
    $scenarioOnlyResources = @($scenarioResources | Where-Object { $_ -notin $baselineResources })
    if ($scenarioOnlyResources.Count -gt 0) {
        $unsupported = @($scenarioOnlyResources | Where-Object { $_ -notmatch '^(deployment\.apps|networkpolicy\.networking\.k8s\.io)/' })
        if ($unsupported.Count -gt 0) { throw "Scenario contains resources that cannot be safely cleaned up: $($unsupported -join ', ')." }
        $existing = @(kubectl get -n pets --ignore-not-found -o name @scenarioOnlyResources)
        if ($LASTEXITCODE -ne 0) { throw 'Could not check for existing scenario-only resources.' }
        if ($existing.Count -gt 0) { throw "Remove existing scenario-only resources before running this scenario: $($existing -join ', ')." }
    }
    Add-Stage -Name 'baseline' -Status 'passed'

    Add-Stage -Name 'fault-injection' -Status 'running'
    $restoreRequired = $true
    Invoke-ScenarioKubectl -Arguments @('apply', '-f', $scenarioPath) | Out-Null
    Add-Stage -Name 'fault-injection' -Status 'passed'

    Add-Stage -Name 'fault-observation' -Status 'running'
    $deadline = (Get-Date).AddSeconds($FaultTimeoutSeconds)
    do {
        Start-Sleep -Seconds 5
        $report.fault = Get-Evidence
        $observed = Test-FaultObserved -Evidence $report.fault
    } while (-not $observed -and (Get-Date) -lt $deadline)
    if (-not $observed) { throw "Scenario fault was not observed within $FaultTimeoutSeconds seconds." }
    Add-Stage -Name 'fault-observation' -Status 'passed'
    Add-Stage -Name 'alert' -Status 'not-observed' -Detail 'External Azure Monitor/SRE Agent trigger evidence was not supplied.'
    Add-Stage -Name 'investigation' -Status 'not-observed' -Detail 'Run the SRE Agent prompt separately and attach evidence if available.'
    Add-Stage -Name 'approval' -Status 'not-observed' -Detail 'No remediation approval event was supplied.'
}
catch {
    Add-Stage -Name 'workflow' -Status 'failed' -Detail $_.Exception.Message
}
finally {
    if ($restoreRequired) {
        $activeCleanupStage = $null
        try {
            $activeCleanupStage = 'restore'
            Add-Stage -Name 'restore' -Status 'running'
            $deleteError = $null
            if ($scenarioOnlyResources.Count -gt 0) {
                try {
                    Invoke-ScenarioKubectl -Arguments (@('delete', '-n', 'pets', '--ignore-not-found', '--timeout=120s') + $scenarioOnlyResources) | Out-Null
                }
                catch {
                    $deleteError = $_
                    Write-Warning $deleteError.Exception.Message
                }
            }
            Invoke-ScenarioKubectl -Arguments @('apply', '-f', $baselinePath) | Out-Null
            if ($deleteError) { throw $deleteError }
            Add-Stage -Name 'restore' -Status 'passed'

            $activeCleanupStage = 'recovery'
            Add-Stage -Name 'recovery' -Status 'running'
            $deploymentNamesRaw = & kubectl get deployment -n pets -o jsonpath='{.items[*].metadata.name}' 2>&1
            if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($deploymentNamesRaw)) {
                throw 'Could not enumerate deployments while waiting for recovery.'
            }
            foreach ($deploymentName in ($deploymentNamesRaw -split '\s+' | Where-Object { $_ })) {
                kubectl rollout status "deployment/$deploymentName" -n pets --timeout=300s | Out-Null
                if ($LASTEXITCODE -ne 0) { throw "Deployment $deploymentName did not recover before timeout." }
            }
            $pods = Invoke-KubectlJson -Arguments @('get', 'pods', '-n', 'pets')
            $terminatingPods = @($pods.items | Where-Object { $_.metadata.deletionTimestamp } | ForEach-Object { "pod/$($_.metadata.name)" })
            if ($terminatingPods.Count -gt 0) {
                kubectl wait --for=delete -n pets --timeout=120s @terminatingPods | Out-Null
                if ($LASTEXITCODE -ne 0) { throw "Old pods did not terminate after rollout: $($terminatingPods -join ', ')." }
            }
            & pwsh -NoLogo -NoProfile -File $validatePath -ResourceGroupName $ResourceGroupName
            $validationExitCode = $LASTEXITCODE
            $report.restored = Get-Evidence
            if ($validationExitCode -ne 0) { throw "Final validation failed with exit code $validationExitCode." }
            if ($Scenario -in @('network-block', 'service-mismatch')) {
                $recoveryDeadline = (Get-Date).AddSeconds(60)
                while ((($Scenario -eq 'network-block' -and -not $report.restored.orderReachable) -or
                        ($Scenario -eq 'service-mismatch' -and $report.restored.orderEndpoints -eq 0)) -and
                    (Get-Date) -lt $recoveryDeadline) {
                    Start-Sleep -Seconds 5
                    $report.restored = Get-Evidence
                }
                if ($Scenario -eq 'network-block' -and -not $report.restored.orderReachable) { throw 'Order service did not become reachable after network policy cleanup.' }
                if ($Scenario -eq 'service-mismatch' -and $report.restored.orderEndpoints -eq 0) { throw 'Order service endpoints were not restored.' }
            }
            elseif ($Scenario -eq 'bad-rollout') {
                $recoveryDeadline = (Get-Date).AddSeconds(60)
                while (-not (Test-StoreFrontStatus -Evidence $report.restored -CatalogStatus 200) -and (Get-Date) -lt $recoveryDeadline) {
                    Start-Sleep -Seconds 5
                    $report.restored = Get-Evidence
                }
                if (-not (Test-StoreFrontStatus -Evidence $report.restored -CatalogStatus 200)) {
                    throw 'Store-front catalog did not recover after restoring the baseline.'
                }
            }
            Add-Stage -Name 'recovery' -Status 'passed'
            $activeCleanupStage = $null
        }
        catch {
            if ($activeCleanupStage) {
                Add-Stage -Name $activeCleanupStage -Status 'failed' -Detail $_.Exception.Message
            }
            Add-Stage -Name 'cleanup' -Status 'failed' -Detail $_.Exception.Message
        }
    }
    $env:KUBECONFIG = $previousKubeconfig
    if ($kubeconfig) {
        Remove-Item -LiteralPath $kubeconfig.FullName -Force
    }
}

$report.stages = @($events)
$report.finishedAt = (Get-Date).ToUniversalTime().ToString('o')
$report.status = if (@($events | Where-Object status -eq 'failed').Count -eq 0 -and @($events | Where-Object { $_.stage -eq 'recovery' -and $_.status -eq 'passed' }).Count -eq 1) { 'passed' } else { 'failed' }
$report | ConvertTo-Json -Depth 12 | Set-Content -Path "$reportBase.json" -Encoding utf8

$markdown = @(
    ('# Scenario Report: ' + $Scenario),
    '',
    ('- Status: **' + $report.status + '**'),
    ('- Resource group: `' + $ResourceGroupName + '`'),
    ('- Started: ' + $report.startedAt),
    ('- Finished: ' + $report.finishedAt),
    "",
    '## Lifecycle',
    '',
    '| Stage | Status | Detail |',
    '| --- | --- | --- |'
)
$markdown += @($events | ForEach-Object { '| ' + $_.stage + ' | ' + $_.status + ' | ' + $_.detail + ' |' })
$markdown += @('', 'Alert, investigation, and approval are marked not-observed unless external evidence is supplied.', '')
$markdown | Set-Content -Path "$reportBase.md" -Encoding utf8

Write-Host "Evidence written to $reportBase.json and $reportBase.md" -ForegroundColor Cyan
if ($report.status -ne 'passed') { exit 1 }
