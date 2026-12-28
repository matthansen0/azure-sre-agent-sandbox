<#
.SYNOPSIS
    Deploys the Azure SRE Agent Demo Lab infrastructure using Bicep.

.DESCRIPTION
    This script deploys all Azure infrastructure needed for the SRE Agent demo,
    including AKS, Container Registry, Key Vault, observability tools, and
    Azure SRE Agent (Microsoft.App/agents@2025-05-01-preview).
    It uses device code authentication by default for dev container support.

.PARAMETER Location
    Azure region for deployment. Must be an SRE Agent supported region.
    See https://learn.microsoft.com/azure/sre-agent/supported-regions

.PARAMETER WorkloadName
    Name prefix for resources. Default: srelab

.PARAMETER SystemNodeVmSize
    VM size for the AKS system node pool. Default: Standard_D2s_v5

.PARAMETER UserNodeVmSize
    VM size for the AKS workload node pool. Default: Standard_D2s_v5

.PARAMETER SystemNodeCount
    Initial AKS system node count. Default: 2

.PARAMETER UserNodeCount
    Initial AKS workload node count. Default: 3

.PARAMETER SkipRbac
    Skip RBAC role assignments (useful if subscription policies block them)

.PARAMETER LabScopedRbac
    Limit RBAC assignments made by the configuration script to the lab resource group

.PARAMETER SkipSreAgent
    Skip Azure SRE Agent deployment and deploy only the core lab infrastructure

.PARAMETER WhatIf
    Show what would be deployed without making changes

.PARAMETER VerboseLogging
    Stream Azure CLI debug output during the infrastructure deployment

.EXAMPLE
    .\deploy.ps1 -Location eastus2

.EXAMPLE
    .\deploy.ps1 -Location eastus2 -WhatIf

.EXAMPLE
    .\deploy.ps1 -Location eastus2 -VerboseLogging

.NOTES
    Author: Azure SRE Agent Demo Lab
    Prerequisites: Azure CLI, Bicep CLI, kubectl, kubelogin
#>

[CmdletBinding()]
param(
    [Parameter()]
    [ValidateSet(
        'australiaeast',
        'brazilsouth',
        'canadacentral',
        'centralindia',
        'centralus',
        'eastasia',
        'eastus2',
        'francecentral',
        'italynorth',
        'japaneast',
        'japanwest',
        'koreacentral',
        'northcentralus',
        'southafricanorth',
        'southindia',
        'southeastasia',
        'spaincentral',
        'swedencentral',
        'uksouth',
        'westcentralus',
        'westus2',
        'westus3'
    )]
    [string]$Location = 'eastus2',

    [Parameter()]
    [ValidateLength(3, 10)]
    [string]$WorkloadName = 'srelab',

    [Parameter()]
    [ValidateSet('Standard_D2s_v5', 'Standard_D4s_v5', 'Standard_D2as_v5', 'Standard_D4as_v5')]
    [string]$SystemNodeVmSize = 'Standard_D2s_v5',

    [Parameter()]
    [ValidateSet('Standard_D2s_v5', 'Standard_D4s_v5', 'Standard_D2as_v5', 'Standard_D4as_v5')]
    [string]$UserNodeVmSize = 'Standard_D2s_v5',

    [Parameter()]
    [ValidateRange(1, 5)]
    [int]$SystemNodeCount = 2,

    [Parameter()]
    [ValidateRange(1, 10)]
    [int]$UserNodeCount = 3,

    [Parameter()]
    [switch]$SkipRbac,

    [Parameter()]
    [switch]$LabScopedRbac,

    [Parameter()]
    [switch]$SkipSreAgent,

    [Parameter()]
    [switch]$WhatIf,

    [Parameter()]
    [switch]$VerboseLogging,

    [Parameter()]
    [switch]$Yes
)

$ErrorActionPreference = 'Stop'

# Renders a single banner row padded (or truncated) to the fixed box width so
# the border stays aligned regardless of how long the interpolated values are.
function Format-BoxRow {
    [CmdletBinding()]
    param(
        [Parameter()]
        [AllowEmptyString()]
        [string]$Text = '',

        [Parameter()]
        [int]$InnerWidth = 78
    )

    if ($Text.Length -gt $InnerWidth) {
        $Text = $Text.Substring(0, $InnerWidth - 3) + '...'
    }

    return "$([char]0x2551)$($Text.PadRight($InnerWidth))$([char]0x2551)"
}

function Invoke-AzCliJson {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string[]]$Arguments,

        [Parameter()]
        [switch]$StreamOutput
    )

    # Run command and capture all output
    $output = & az @Arguments 2>&1 | ForEach-Object {
        if ($StreamOutput) {
            Write-Host $_
        }
        $_
    }
    $raw = $output | Out-String
    $exitCode = $LASTEXITCODE

    if ($exitCode -ne 0) {
        return [pscustomobject]@{
            ExitCode = $exitCode
            Raw      = $raw
            Json     = $null
        }
    }

    # Extract JSON from output (skip any warning lines before the JSON)
    $jsonObjectStart = $raw.IndexOf('{')
    $jsonArrayStart = $raw.IndexOf('[')

    if ($jsonObjectStart -ge 0 -and $jsonArrayStart -ge 0) {
        $jsonStart = [Math]::Min($jsonObjectStart, $jsonArrayStart)
    }
    elseif ($jsonObjectStart -ge 0) {
        $jsonStart = $jsonObjectStart
    }
    elseif ($jsonArrayStart -ge 0) {
        $jsonStart = $jsonArrayStart
    }
    else {
        $jsonStart = -1
    }

    if ($jsonStart -ge 0) {
        $jsonContent = $raw.Substring($jsonStart)
    }
    else {
        $jsonContent = $raw
    }

    try {
        $json = $jsonContent | ConvertFrom-Json
    }
    catch {
        return [pscustomobject]@{
            ExitCode = $exitCode
            Raw      = $raw
            Json     = $null
        }
    }

    return [pscustomobject]@{
        ExitCode = $exitCode
        Raw      = $raw
        Json     = $json
    }
}

function Get-ArmErrorMessages {
    [CmdletBinding()]
    param(
        [Parameter()]
        $ErrorObject
    )

    $messages = [System.Collections.Generic.List[string]]::new()

    function Add-ArmErrorMessage {
        param(
            [Parameter()]
            $Node
        )

        if ($null -eq $Node) {
            return
        }

        if ($Node -is [string]) {
            if (-not [string]::IsNullOrWhiteSpace($Node)) {
                [void]$messages.Add($Node.Trim())
            }
            return
        }

        if ($Node -is [System.Collections.IEnumerable] -and -not ($Node -is [string])) {
            foreach ($Item in $Node) {
                Add-ArmErrorMessage -Node $Item
            }
            return
        }

        $propertyNames = @($Node.PSObject.Properties.Name)
        if ($propertyNames -contains 'message' -and -not [string]::IsNullOrWhiteSpace($Node.message)) {
            $message = if ($propertyNames -contains 'code' -and -not [string]::IsNullOrWhiteSpace($Node.code)) {
                "[$($Node.code)] $($Node.message)"
            }
            else {
                [string]$Node.message
            }

            [void]$messages.Add($message.Trim())
        }

        if ($propertyNames -contains 'error' -and $null -ne $Node.error) {
            Add-ArmErrorMessage -Node $Node.error
        }

        if ($propertyNames -contains 'details' -and $null -ne $Node.details) {
            Add-ArmErrorMessage -Node $Node.details
        }
    }

    Add-ArmErrorMessage -Node $ErrorObject

    return @($messages | Select-Object -Unique)
}

function Write-ResourceGroupDeploymentFailureSummary {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$ResourceGroupName,

        [Parameter(Mandatory)]
        [string]$DeploymentName,

        [Parameter()]
        [string]$Indent = '    '
    )

    $operations = Invoke-AzCliJson -Arguments @('deployment', 'operation', 'group', 'list', '--resource-group', $ResourceGroupName, '--name', $DeploymentName, '--output', 'json')
    if ($operations.ExitCode -ne 0 -or -not $operations.Json) {
        return
    }

    $failedOperations = @($operations.Json | Where-Object { $_.properties.provisioningState -eq 'Failed' })
    if ($failedOperations.Count -eq 0) {
        $deployment = Invoke-AzCliJson -Arguments @('deployment', 'group', 'show', '--resource-group', $ResourceGroupName, '--name', $DeploymentName, '--output', 'json')
        if ($deployment.ExitCode -ne 0 -or -not $deployment.Json -or -not $deployment.Json.properties.error) {
            return
        }

        $messages = @(Get-ArmErrorMessages -ErrorObject $deployment.Json.properties.error)
        if ($messages.Count -eq 0) {
            return
        }

        Write-Host "$Indent Nested deployment details for ${DeploymentName}:" -ForegroundColor Yellow
        foreach ($message in $messages) {
            Write-Host "$Indent   - $message" -ForegroundColor Yellow
        }
        return
    }

    Write-Host "$Indent Nested deployment failures for ${DeploymentName}:" -ForegroundColor Yellow
    foreach ($failedOperation in $failedOperations) {
        $targetResource = $failedOperation.properties.targetResource
        $targetType = if ($targetResource.resourceType) { $targetResource.resourceType } else { '<unknown-type>' }
        $targetName = if ($targetResource.resourceName) { $targetResource.resourceName } else { '<unknown-name>' }
        Write-Host "$Indent   - $targetType/$targetName" -ForegroundColor Yellow

        $messages = @(Get-ArmErrorMessages -ErrorObject $failedOperation.properties.statusMessage)
        foreach ($message in $messages) {
            Write-Host "$Indent     $message" -ForegroundColor Yellow
        }
    }
}

function Write-SubscriptionDeploymentFailureSummary {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$DeploymentName,

        [Parameter()]
        [string]$ResourceGroupName
    )

    $operations = Invoke-AzCliJson -Arguments @('deployment', 'operation', 'sub', 'list', '--name', $DeploymentName, '--output', 'json')
    if ($operations.ExitCode -ne 0 -or -not $operations.Json) {
        return
    }

    $failedOperations = @($operations.Json | Where-Object { $_.properties.provisioningState -eq 'Failed' })
    if ($failedOperations.Count -eq 0) {
        return
    }

    Write-Host "`nFailed deployment operations:" -ForegroundColor Yellow
    foreach ($failedOperation in $failedOperations) {
        $targetResource = $failedOperation.properties.targetResource
        $targetType = if ($targetResource.resourceType) { $targetResource.resourceType } else { '<unknown-type>' }
        $targetName = if ($targetResource.resourceName) { $targetResource.resourceName } else { '<unknown-name>' }
        Write-Host "  • $targetType/$targetName" -ForegroundColor Yellow

        $messages = @(Get-ArmErrorMessages -ErrorObject $failedOperation.properties.statusMessage)
        foreach ($message in $messages) {
            Write-Host "    $message" -ForegroundColor Yellow
        }

        if ($ResourceGroupName -and $targetType -eq 'Microsoft.Resources/deployments' -and $targetName) {
            Write-ResourceGroupDeploymentFailureSummary -ResourceGroupName $ResourceGroupName -DeploymentName $targetName
        }
    }
}

function Test-AlertWorkspacePropagationFailure {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$ResourceGroupName
    )

    $deployment = Invoke-AzCliJson -Arguments @('deployment', 'group', 'show', '--resource-group', $ResourceGroupName, '--name', 'deploy-alerts', '--output', 'json')
    if ($deployment.ExitCode -ne 0 -or -not $deployment.Json -or -not $deployment.Json.properties.error) {
        return $false
    }

    $errorJson = $deployment.Json.properties.error | ConvertTo-Json -Depth 20
    return $errorJson -match 'workspace could not be found'
}

function Wait-LogAnalyticsWorkspaceReady {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$ResourceGroupName,

        [Parameter(Mandatory)]
        [string]$WorkspaceName
    )

    Write-Host "`n⏳ Azure Monitor has not discovered the new Log Analytics workspace yet." -ForegroundColor Yellow
    Write-Host "  Waiting for workspace propagation before retrying the deployment..." -ForegroundColor Gray

    $deadline = (Get-Date).AddMinutes(2)
    do {
        $state = az monitor log-analytics workspace show `
            --resource-group $ResourceGroupName `
            --workspace-name $WorkspaceName `
            --query provisioningState `
            --output tsv `
            --only-show-errors 2>$null

        if ($LASTEXITCODE -eq 0 -and $state -eq 'Succeeded') {
            Start-Sleep -Seconds 30
            return $true
        }

        Start-Sleep -Seconds 10
    } while ((Get-Date) -lt $deadline)

    return $false
}

function Get-DeletedKeyVaultConflict {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$ResourceGroupName
    )

    $deployment = Invoke-AzCliJson -Arguments @('deployment', 'group', 'show', '--resource-group', $ResourceGroupName, '--name', 'deploy-keyvault', '--output', 'json')
    if ($deployment.ExitCode -ne 0 -or -not $deployment.Json -or -not $deployment.Json.properties.error) {
        return $null
    }

    $errorJson = $deployment.Json.properties.error | ConvertTo-Json -Depth 20
    if ($errorJson -notmatch 'already exists in deleted state') {
        return $null
    }

    $operations = Invoke-AzCliJson -Arguments @('deployment', 'operation', 'group', 'list', '--resource-group', $ResourceGroupName, '--name', 'deploy-keyvault', '--output', 'json')
    if ($operations.ExitCode -ne 0 -or -not $operations.Json) {
        return $null
    }

    $vaultOperation = @($operations.Json | Where-Object {
            $_.properties.targetResource.resourceType -eq 'Microsoft.KeyVault/vaults'
        } | Select-Object -First 1)

    if (-not $vaultOperation) {
        return $null
    }

    $vaultName = $vaultOperation.properties.targetResource.resourceName
    if ([string]::IsNullOrWhiteSpace($vaultName)) {
        return $null
    }

    return [pscustomobject]@{
        VaultName = $vaultName
    }
}

function Resolve-DeletedKeyVaultConflict {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$VaultName,

        [Parameter(Mandatory)]
        [string]$Location
    )

    Write-Host "`n🧹 Found soft-deleted Key Vault blocking redeploy: $VaultName" -ForegroundColor Yellow
    Write-Host "  Purging deleted Key Vault entry so the deployment can continue..." -ForegroundColor Gray

    $purgeOutput = az keyvault purge --name $VaultName --location $Location 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) {
        $deletedVaultCount = az keyvault list-deleted --query "[?name=='$VaultName'] | length(@)" --output tsv 2>$null
        if ($purgeOutput -match 'DeletedVaultNotFound' -and $LASTEXITCODE -eq 0 -and $deletedVaultCount -eq '0') {
            Write-Host "  ℹ️  Deleted Key Vault entry is already gone. Waiting for Azure to release the name..." -ForegroundColor Yellow
            Start-Sleep -Seconds 20
            return $true
        }

        if (-not [string]::IsNullOrWhiteSpace($purgeOutput)) {
            Write-Host $purgeOutput.Trim() -ForegroundColor Red
        }
        return $false
    }

    $deadline = (Get-Date).AddMinutes(2)
    do {
        Start-Sleep -Seconds 5
        $deletedVaultCount = az keyvault list-deleted --query "[?name=='$VaultName'] | length(@)" --output tsv 2>$null
        if ($LASTEXITCODE -eq 0 -and $deletedVaultCount -eq '0') {
            Write-Host "  ✅ Deleted Key Vault entry purged" -ForegroundColor Green
            Start-Sleep -Seconds 20
            return $true
        }
    } while ((Get-Date) -lt $deadline)

    Write-Host "  ⚠️  Purge request completed, but Azure has not removed the deleted vault entry yet." -ForegroundColor Yellow
    return $false
}

function Get-SreAgentProviderStatus {
    [CmdletBinding()]
    param()

    $providerRaw = az provider show --namespace Microsoft.App --output json 2>$null | Out-String
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($providerRaw)) {
        return [pscustomobject]@{
            RegistrationState  = 'Unknown'
            HasAgentsResource  = $false
            SupportsPreviewApi = $false
            DefaultApiVersion  = ''
        }
    }

    try {
        $provider = $providerRaw | ConvertFrom-Json
    }
    catch {
        return [pscustomobject]@{
            RegistrationState  = 'Unknown'
            HasAgentsResource  = $false
            SupportsPreviewApi = $false
            DefaultApiVersion  = ''
        }
    }

    $agentsResource = $provider.resourceTypes | Where-Object { $_.resourceType -eq 'agents' } | Select-Object -First 1
    $apiVersions = @()
    if ($agentsResource -and $agentsResource.apiVersions) {
        $apiVersions = @($agentsResource.apiVersions)
    }

    return [pscustomobject]@{
        RegistrationState  = $provider.registrationState
        HasAgentsResource  = $null -ne $agentsResource
        SupportsPreviewApi = $apiVersions -contains '2025-05-01-preview'
        DefaultApiVersion  = if ($agentsResource -and $agentsResource.PSObject.Properties.Name -contains 'defaultApiVersion') { $agentsResource.defaultApiVersion } else { '' }
    }
}

function Assert-AksComputeCapacity {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$SubscriptionId,

        [Parameter(Mandatory)]
        [string]$Location,

        [Parameter(Mandatory)]
        [hashtable]$NodeCounts
    )

    $usageOutput = az vm list-usage --location $Location --subscription $SubscriptionId --output json 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw "Unable to check compute quota in '$Location': $($usageOutput | Out-String)"
    }

    $usage = $usageOutput | ConvertFrom-Json
    $requiredByFamily = @{}
    $requiredRegionalCores = 0

    $accessToken = az account get-access-token `
        --resource https://management.azure.com/ `
        --subscription $SubscriptionId `
        --query accessToken `
        --output tsv 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw "Unable to acquire an Azure Resource Manager token: $($accessToken | Out-String)"
    }

    $filter = "location eq '$Location'"
    $skuUri = "https://management.azure.com/subscriptions/$SubscriptionId/providers/Microsoft.Compute/skus?api-version=2021-07-01&`$filter=$([Uri]::EscapeDataString($filter))"
    $skuItems = [System.Collections.Generic.List[object]]::new()
    $headers = @{ Authorization = "Bearer $accessToken" }
    do {
        try {
            $response = Invoke-RestMethod -Uri $skuUri -Headers $headers -Method Get -ErrorAction Stop
        }
        catch {
            throw "Unable to check VM size availability in '$Location': $($_.Exception.Message)"
        }
        if ($response.value) {
            $skuItems.AddRange([object[]]$response.value)
        }
        $skuUri = if ($response.PSObject.Properties['nextLink'] -and $response.nextLink) { $response.nextLink } else { $null }
    } while ($skuUri)

    foreach ($vmSize in $NodeCounts.Keys) {
        $sku = @($skuItems | Where-Object {
                $_.resourceType -eq 'virtualMachines' -and $_.name -eq $vmSize
            } | Select-Object -First 1)
        if (-not $sku) {
            throw "VM size '$vmSize' is not offered in region '$Location'."
        }

        $regionalRestriction = @($sku.restrictions | Where-Object {
                if ($_.type -ne 'Location') { return $false }
                $restrictedLocations = if ($_.restrictionInfo.locations) {
                    @($_.restrictionInfo.locations)
                }
                elseif ($_.values) {
                    @($_.values)
                }
                else {
                    @()
                }
                return $restrictedLocations.Count -eq 0 -or $restrictedLocations -contains $Location
            } | Select-Object -First 1)
        if ($regionalRestriction) {
            throw "VM size '$vmSize' is restricted for this subscription in region '$Location' ($($regionalRestriction.reasonCode))."
        }

        $vCpuCapability = $sku.capabilities | Where-Object name -in @('vCPUsAvailable', 'vCPUs') | Select-Object -First 1
        if (-not $sku.family -or -not $vCpuCapability) {
            throw "Azure did not return quota metadata for VM size '$vmSize' in region '$Location'."
        }

        $requiredCores = [int]$vCpuCapability.value * [int]$NodeCounts[$vmSize]
        $requiredRegionalCores += $requiredCores
        if (-not $requiredByFamily.ContainsKey($sku.family)) {
            $requiredByFamily[$sku.family] = 0
        }
        $requiredByFamily[$sku.family] += $requiredCores

        Write-Host "  ✅ $vmSize is enabled in $Location ($requiredCores initial vCPUs)" -ForegroundColor Green
    }

    $regionalUsage = $usage | Where-Object { $_.name.value -eq 'cores' } | Select-Object -First 1
    if (-not $regionalUsage -or ($regionalUsage.limit - $regionalUsage.currentValue) -lt $requiredRegionalCores) {
        $remaining = if ($regionalUsage) { $regionalUsage.limit - $regionalUsage.currentValue } else { 'unknown' }
        throw "Insufficient total regional vCPU quota in '$Location': $requiredRegionalCores required, $remaining available."
    }

    foreach ($family in $requiredByFamily.Keys) {
        $familyUsage = $usage | Where-Object { $_.name.value -eq $family } | Select-Object -First 1
        $required = $requiredByFamily[$family]
        if (-not $familyUsage -or ($familyUsage.limit - $familyUsage.currentValue) -lt $required) {
            $remaining = if ($familyUsage) { $familyUsage.limit - $familyUsage.currentValue } else { 'unknown' }
            throw "Insufficient '$family' vCPU quota in '$Location': $required required, $remaining available."
        }
    }

    Write-Host "  ✅ Compute quota is sufficient for $requiredRegionalCores initial AKS vCPUs" -ForegroundColor Green
}

# Banner
Write-Host @"

╔══════════════════════════════════════════════════════════════════════════════╗
║                    Azure SRE Agent Demo Lab Deployment                       ║
╠══════════════════════════════════════════════════════════════════════════════╣
║  This script deploys:                                                        ║
║  • Azure Kubernetes Service (AKS) with multi-service demo app                ║
║  • Azure Container Registry                                                  ║
║  • Observability stack (Log Analytics, App Insights, Grafana)                ║
║  • Key Vault for secrets management                                          ║
║  • Azure SRE Agent for AI-powered diagnostics                                ║
╚══════════════════════════════════════════════════════════════════════════════╝

"@ -ForegroundColor Cyan

# Verify prerequisites
Write-Host "🔍 Checking prerequisites..." -ForegroundColor Yellow

# Check Azure CLI
try {
    $azVersion = az version --output json | ConvertFrom-Json
    Write-Host "  ✅ Azure CLI version: $($azVersion.'azure-cli')" -ForegroundColor Green
}
catch {
    Write-Error "Azure CLI is not installed. Please install it from https://aka.ms/installazurecli"
    exit 1
}

# Check Bicep
$bicepVersionOutput = az bicep version 2>&1 | Out-String
if ($LASTEXITCODE -ne 0) {
    Write-Host "  ⚠️  Bicep not found, installing..." -ForegroundColor Yellow
    az bicep install
    if ($LASTEXITCODE -ne 0) {
        Write-Error "Failed to install Bicep CLI. Run 'az bicep install' and retry."
        exit 1
    }
    $bicepVersionOutput = az bicep version 2>&1 | Out-String
}

# deployer() support is required by the SRE Agent module.
$minimumBicepVersion = [version]'0.32.4'
$bicepVersionMatch = [regex]::Match($bicepVersionOutput, 'Bicep CLI version (?<version>\d+\.\d+\.\d+)')
if (-not $bicepVersionMatch.Success) {
    Write-Error "Unable to determine the Bicep CLI version. Run 'az bicep upgrade' and retry."
    exit 1
}

$bicepVersion = [version]$bicepVersionMatch.Groups['version'].Value
if ($bicepVersion -lt $minimumBicepVersion) {
    Write-Error "Bicep CLI $minimumBicepVersion or later is required (installed: $bicepVersion). Run 'az bicep upgrade' and retry."
    exit 1
}

Write-Host "  ✅ Bicep CLI version: $bicepVersion" -ForegroundColor Green

# Check Kubernetes client tools
$missingKubernetesTools = @('kubectl', 'kubelogin') | Where-Object {
    -not (Get-Command $_ -ErrorAction SilentlyContinue)
}
if ($missingKubernetesTools.Count -gt 0) {
    Write-Error "Missing Kubernetes tools: $($missingKubernetesTools -join ', '). Run 'az aks install-cli', ensure the installed tools are on PATH, then retry."
    exit 1
}

Write-Host "  ✅ Kubernetes tools: kubectl, kubelogin" -ForegroundColor Green

# Check login status
Write-Host "`n🔐 Checking Azure authentication..." -ForegroundColor Yellow
$account = az account show --output json 2>$null | ConvertFrom-Json

if (-not $account) {
    Write-Host "  Not logged in. Initiating device code authentication..." -ForegroundColor Yellow
    Write-Host "  This method works well in dev containers and codespaces." -ForegroundColor Gray
    az login --use-device-code
    $account = az account show --output json | ConvertFrom-Json
}

Write-Host "  ✅ Logged in as: $($account.user.name)" -ForegroundColor Green

Write-Host "`n🔎 Validating Azure subscription context..." -ForegroundColor Yellow
$null = az group list --subscription $account.id --query "[0].id" --output tsv 2>$null
if ($LASTEXITCODE -ne 0) {
    Write-Error "The current Azure context is not a usable subscription. Run 'az account set --subscription <subscription-id>' and retry."
    exit 1
}

Write-Host "  ✅ Subscription context is valid for ARM deployments" -ForegroundColor Green

Write-Host "  📋 Subscription: $($account.name) ($($account.id))" -ForegroundColor Green

$currentUserPrincipalId = ''
if (-not $SkipRbac -and $account.user.type -ieq 'user') {
    Write-Host "`n👤 Validating Microsoft Graph user access..." -ForegroundColor Yellow
    $signedInUserOutput = az ad signed-in-user show --output json 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) {
        Write-Error @"
Unable to resolve the signed-in user through Microsoft Graph.

Refresh authentication and retry:
  az account clear
  az login --use-device-code
"@
        exit 1
    }

    $signedInUser = $signedInUserOutput | ConvertFrom-Json
    $currentUserPrincipalId = $signedInUser.id
    if ([string]::IsNullOrWhiteSpace($currentUserPrincipalId)) {
        Write-Error 'Microsoft Graph returned no object ID for the signed-in user.'
        exit 1
    }

    Write-Host "  ✅ Microsoft Graph user: $($signedInUser.displayName) ($currentUserPrincipalId)" -ForegroundColor Green
}

Write-Host "`n🧩 Checking provider registration..." -ForegroundColor Yellow
$networkFeature = 'AllowBringYourOwnPublicIpAddress'
$networkFeatureState = ''
for ($attempt = 1; $attempt -le 3 -and $networkFeatureState -ne 'Registered'; $attempt++) {
    $networkFeatureState = az feature show `
        --namespace Microsoft.Network `
        --name $networkFeature `
        --query properties.state `
        --output tsv 2>$null
    if ($networkFeatureState -ne 'Registered' -and $attempt -lt 3) {
        Start-Sleep -Seconds 2
    }
}
if ($networkFeatureState -ne 'Registered') {
    Write-Host "  Registering Microsoft.Network/$networkFeature..." -ForegroundColor Yellow
    $registrationOutput = az feature register `
        --namespace Microsoft.Network `
        --name $networkFeature `
        --query properties.state `
        --output tsv `
        --only-show-errors 2>&1
    if ($LASTEXITCODE -eq 0) {
        $networkFeatureState = ($registrationOutput | Out-String).Trim()
    }
    else {
        # The feature API can briefly return FeatureNotFound after registration.
        $networkFeatureState = az feature show `
            --namespace Microsoft.Network `
            --name $networkFeature `
            --query properties.state `
            --output tsv 2>$null
    }
    if ($networkFeatureState -ne 'Registered') {
        throw "Failed to register subscription feature 'Microsoft.Network/$networkFeature'. Run 'az feature register --namespace Microsoft.Network --name $networkFeature', then retry."
    }

    az provider register --namespace Microsoft.Network --wait --only-show-errors | Out-Null
    if ($LASTEXITCODE -ne 0) {
        throw 'Failed to propagate Microsoft.Network feature registration.'
    }
}
Write-Host "  ✅ Microsoft.Network/$networkFeature is registered" -ForegroundColor Green

foreach ($providerNamespace in @('Microsoft.Network', 'Microsoft.Compute', 'Microsoft.ContainerService')) {
    $registrationState = az provider show `
        --namespace $providerNamespace `
        --subscription $account.id `
        --query registrationState `
        --output tsv 2>$null
    if ($registrationState -ne 'Registered') {
        Write-Host "  Registering $providerNamespace..." -ForegroundColor Yellow
        az provider register `
            --namespace $providerNamespace `
            --subscription $account.id `
            --wait `
            --only-show-errors | Out-Null
        if ($LASTEXITCODE -ne 0) {
            throw "Failed to register resource provider '$providerNamespace'."
        }
    }
    Write-Host "  ✅ $providerNamespace is registered" -ForegroundColor Green
}

Write-Host "`n🧮 Checking AKS compute availability and quota..." -ForegroundColor Yellow
$nodeCounts = @{}
$nodeCounts[$SystemNodeVmSize] = $SystemNodeCount
if ($nodeCounts.ContainsKey($UserNodeVmSize)) {
    $nodeCounts[$UserNodeVmSize] += $UserNodeCount
}
else {
    $nodeCounts[$UserNodeVmSize] = $UserNodeCount
}
Assert-AksComputeCapacity -SubscriptionId $account.id -Location $Location -NodeCounts $nodeCounts

$deploySreAgent = -not $SkipSreAgent
$sreAgentSkipReason = ''

if ($deploySreAgent) {
    Write-Host "`n🤖 Checking Azure SRE Agent availability..." -ForegroundColor Yellow
    $sreAgentProvider = Get-SreAgentProviderStatus

    if ($sreAgentProvider.RegistrationState -ne 'Registered') {
        Write-Host "  Microsoft.App provider is not registered. Attempting registration..." -ForegroundColor Yellow
        az provider register --namespace Microsoft.App --wait --only-show-errors | Out-Null
        $sreAgentProvider = Get-SreAgentProviderStatus
    }

    if (-not $sreAgentProvider.HasAgentsResource -or -not $sreAgentProvider.SupportsPreviewApi) {
        $deploySreAgent = $false
        $sreAgentSkipReason = 'Microsoft.App/agents@2025-05-01-preview is not available for this subscription.'
        Write-Host "  ⚠️  $sreAgentSkipReason" -ForegroundColor Yellow
        Write-Host "      Continuing with core infrastructure deployment." -ForegroundColor Gray
    }
    else {
        $apiVersion = if ($sreAgentProvider.DefaultApiVersion) { $sreAgentProvider.DefaultApiVersion } else { '2025-05-01-preview' }
        Write-Host "  ✅ Microsoft.App/agents is available (API: $apiVersion)" -ForegroundColor Green
    }
}
else {
    $sreAgentSkipReason = 'Disabled by -SkipSreAgent.'
    Write-Host "`n🤖 Skipping Azure SRE Agent deployment (-SkipSreAgent)." -ForegroundColor Yellow
}

$deploySreAgentValue = if ($deploySreAgent) { 'true' } else { 'false' }

# Confirm subscription
Write-Host "`n⚠️  Resources will be deployed to subscription: $($account.name)" -ForegroundColor Yellow
if (-not $Yes) {
    $confirm = Read-Host "Continue? (y/N)"
    if ($confirm -ne 'y' -and $confirm -ne 'Y') {
        Write-Host "Deployment cancelled." -ForegroundColor Red
        exit 0
    }
}
else {
    Write-Host "  ✅ Confirmation skipped (-Yes)" -ForegroundColor Gray
}

# Set variables
$resourceGroupName = "rg-$WorkloadName-$Location"
$deploymentName = "sre-demo-$(Get-Date -Format 'yyyyMMdd-HHmmss')"
$bicepFile = Join-Path $PSScriptRoot "..\infra\bicep\main.bicep"
$parametersFile = Join-Path $PSScriptRoot "..\infra\bicep\main.bicepparam"

Write-Host "`n📦 Deployment Configuration:" -ForegroundColor Cyan
Write-Host "  • Location:        $Location" -ForegroundColor White
Write-Host "  • Workload Name:   $WorkloadName" -ForegroundColor White
Write-Host "  • Resource Group:  $resourceGroupName" -ForegroundColor White
Write-Host "  • Deployment Name: $deploymentName" -ForegroundColor White
Write-Host "  • SRE Agent:       $(if ($deploySreAgent) { 'Enabled' } else { 'Disabled' })" -ForegroundColor White
Write-Host "  • Azure Monitor:   Enabled" -ForegroundColor White
if ($sreAgentSkipReason) {
    Write-Host "  • SRE Agent Note:  $sreAgentSkipReason" -ForegroundColor Gray
}

# Validate template
Write-Host "`n🔍 Validating Bicep template..." -ForegroundColor Yellow

if ($WhatIf) {
    Write-Host "  Running what-if analysis..." -ForegroundColor Gray
    $whatIfOutput = az deployment sub what-if `
        --location $Location `
        --template-file $bicepFile `
        --parameters $parametersFile location=$Location workloadName=$WorkloadName deploySreAgent=$deploySreAgentValue systemNodeVmSize=$SystemNodeVmSize userNodeVmSize=$UserNodeVmSize systemNodeCount=$SystemNodeCount userNodeCount=$UserNodeCount `
        --name $deploymentName 2>&1 | Out-String

    if ($LASTEXITCODE -ne 0) {
        Write-Host $whatIfOutput.Trim() -ForegroundColor Red
        Write-Error 'What-if analysis failed.'
        exit 1
    }

    if (-not [string]::IsNullOrWhiteSpace($whatIfOutput)) {
        Write-Host $whatIfOutput.Trim()
    }
    
    Write-Host "`n✅ What-if analysis complete. No changes were made." -ForegroundColor Green
    exit 0
}

# Deploy
Write-Host "`n🚀 Starting deployment..." -ForegroundColor Yellow
Write-Host "  This will take approximately 15-25 minutes." -ForegroundColor Gray
if ($VerboseLogging) {
    Write-Host "  Verbose Azure CLI logging enabled." -ForegroundColor Gray
}

$startTime = Get-Date

try {
    $azLoggingArgument = if ($VerboseLogging) { '--debug' } else { '--only-show-errors' }
    $createArguments = @(
        'deployment', 'sub', 'create',
        '--location', $Location,
        '--template-file', $bicepFile,
        '--parameters', $parametersFile, "location=$Location", "workloadName=$WorkloadName",
        "deploySreAgent=$deploySreAgentValue", "systemNodeVmSize=$SystemNodeVmSize", "userNodeVmSize=$UserNodeVmSize",
        "systemNodeCount=$SystemNodeCount", "userNodeCount=$UserNodeCount",
        '--name', $deploymentName,
        $azLoggingArgument,
        '--output', 'json'
    )

    $deployment = $null
    $showArguments = @('deployment', 'sub', 'show', '--name', $deploymentName, '--output', 'json')
    for ($attempt = 1; $attempt -le 2; $attempt++) {
        $create = Invoke-AzCliJson -Arguments $createArguments -StreamOutput:$VerboseLogging

        if ($create.ExitCode -eq 0) {
            if ($create.Json) {
                $deployment = $create.Json
                break
            }

            # Debug output can surround the JSON, so retrieve a clean result.
            $show = Invoke-AzCliJson -Arguments $showArguments
            if ($show.ExitCode -eq 0 -and $show.Json) {
                $deployment = $show.Json
                break
            }
        }

        Write-Host "`nAzure CLI deployment command failed." -ForegroundColor Red
        if ($create.Raw) {
            Write-Host "Azure CLI output:`n$($create.Raw.Trim())" -ForegroundColor Red
        }

        # Best-effort: if a deployment record exists, pull structured error details.
        $show = Invoke-AzCliJson -Arguments $showArguments
        if ($show.ExitCode -eq 0 -and $show.Json) {
            $state = $show.Json.properties.provisioningState
            Write-Host "`nDeployment provisioningState: $state" -ForegroundColor Yellow
            if ($show.Json.properties.error) {
                Write-Host "`nDeployment error (structured):" -ForegroundColor Yellow
                Write-Host ($show.Json.properties.error | ConvertTo-Json -Depth 50) -ForegroundColor Yellow
            }
        }

        Write-SubscriptionDeploymentFailureSummary -DeploymentName $deploymentName -ResourceGroupName $resourceGroupName

        if ($attempt -eq 1) {
            if (Test-AlertWorkspacePropagationFailure -ResourceGroupName $resourceGroupName) {
                $workspaceReady = Wait-LogAnalyticsWorkspaceReady `
                    -ResourceGroupName $resourceGroupName `
                    -WorkspaceName "log-$WorkloadName"
                if ($workspaceReady) {
                    Write-Host "`n🔁 Retrying deployment after Log Analytics workspace propagation..." -ForegroundColor Yellow
                    continue
                }
            }

            $deletedKeyVaultConflict = Get-DeletedKeyVaultConflict -ResourceGroupName $resourceGroupName
            if ($deletedKeyVaultConflict) {
                $resolved = Resolve-DeletedKeyVaultConflict -VaultName $deletedKeyVaultConflict.VaultName -Location $Location
                if ($resolved) {
                    Write-Host "`n🔁 Retrying deployment after Key Vault purge..." -ForegroundColor Yellow
                    continue
                }
            }
        }

        throw "Deployment failed (see output above)."
    }

    if (-not $deployment) {
        throw "Deployment failed (see output above)."
    }

    $endTime = Get-Date
    $duration = $endTime - $startTime

    Write-Host "`n✅ Deployment completed successfully!" -ForegroundColor Green
    Write-Host "   Duration: $($duration.Minutes) minutes $($duration.Seconds) seconds" -ForegroundColor Gray

    # Output deployment results
    Write-Host "`n📋 Deployment Outputs:" -ForegroundColor Cyan
    
    $outputs = $deployment.properties.outputs
    Write-Host "  • Resource Group:   $($outputs.resourceGroupName.value)" -ForegroundColor White
    Write-Host "  • AKS Cluster:      $($outputs.aksClusterName.value)" -ForegroundColor White
    Write-Host "  • AKS FQDN:         $($outputs.aksClusterFqdn.value)" -ForegroundColor White
    Write-Host "  • ACR Login Server: $($outputs.acrLoginServer.value)" -ForegroundColor White
    Write-Host "  • Key Vault URI:    $($outputs.keyVaultUri.value)" -ForegroundColor White
    Write-Host "  • Log Analytics ID: $($outputs.logAnalyticsWorkspaceId.value)" -ForegroundColor White
    Write-Host "  • App Insights ID:  $($outputs.appInsightsId.value)" -ForegroundColor White
    
    if ($outputs.grafanaDashboardUrl.value) {
        Write-Host "  • Grafana:          $($outputs.grafanaDashboardUrl.value)" -ForegroundColor White
        Write-Host "  • AMW ID:           $($outputs.azureMonitorWorkspaceId.value)" -ForegroundColor White
        Write-Host "  • Prometheus DCR:   $($outputs.prometheusDataCollectionRuleId.value)" -ForegroundColor White
    }

    if ($outputs.podRestartAlertId.value) {
        Write-Host "  • Alert (restarts): $($outputs.podRestartAlertId.value)" -ForegroundColor White
        Write-Host "  • Alert (HTTP 5xx): $($outputs.http5xxAlertId.value)" -ForegroundColor White
        Write-Host "  • Alert (failures): $($outputs.podFailureAlertId.value)" -ForegroundColor White
        Write-Host "  • Alert (crash/oom):$($outputs.crashLoopOomAlertId.value)" -ForegroundColor White
    }

    if ($outputs.defaultActionGroupId.value) {
        Write-Host "  • Action Group:     $($outputs.defaultActionGroupId.value)" -ForegroundColor White
        Write-Host "  • Incident Webhook: $($outputs.defaultActionGroupHasWebhook.value)" -ForegroundColor White
    }

    if ($outputs.sreAgentId.value) {
        Write-Host "  • SRE Agent:        $($outputs.sreAgentName.value)" -ForegroundColor White
        Write-Host "  • SRE Agent Portal: $($outputs.sreAgentPortalUrl.value)" -ForegroundColor White
    }
    elseif ($sreAgentSkipReason) {
        Write-Host "  • SRE Agent:        Skipped" -ForegroundColor Yellow
        Write-Host "  • Reason:           $sreAgentSkipReason" -ForegroundColor Gray
    }

    # Save outputs to file
    $outputsFile = Join-Path $PSScriptRoot "deployment-outputs.json"
    $deployment.properties.outputs | ConvertTo-Json -Depth 10 | Set-Content $outputsFile
    Write-Host "`n  📄 Outputs saved to: $outputsFile" -ForegroundColor Gray

}
catch {
    Write-Host "`n❌ Deployment failed!" -ForegroundColor Red
    Write-Host "   Error: $_" -ForegroundColor Red
    exit 1
}

# Get AKS credentials
Write-Host "`n🔑 Getting AKS credentials..." -ForegroundColor Yellow
az aks get-credentials `
    --resource-group $resourceGroupName `
    --name $outputs.aksClusterName.value `
    --overwrite-existing

Write-Host "  ✅ kubectl configured for cluster: $($outputs.aksClusterName.value)" -ForegroundColor Green

$sreAgentManagedIdentityPrincipalId = ''
if ($outputs.PSObject.Properties.Name -contains 'sreAgentManagedIdentityPrincipalId') {
    $sreAgentManagedIdentityPrincipalId = $outputs.sreAgentManagedIdentityPrincipalId.value
}

# Apply RBAC if not skipped
if (-not $SkipRbac) {
    Write-Host "`n🔐 Applying RBAC assignments..." -ForegroundColor Yellow
    Write-Host "  ⚠️  Note: If this fails due to subscription policies, run with -SkipRbac" -ForegroundColor Gray
    
    $rbacScript = Join-Path $PSScriptRoot "configure-rbac.ps1"
    if (Test-Path $rbacScript) {
        $rbacParams = @{
            ResourceGroupName = $resourceGroupName
            LabScopeOnly      = $LabScopedRbac
        }

        if ($currentUserPrincipalId) {
            $rbacParams.CurrentUserPrincipalId = $currentUserPrincipalId
        }

        if ($sreAgentManagedIdentityPrincipalId) {
            $rbacParams.SreAgentPrincipalId = $sreAgentManagedIdentityPrincipalId
            Write-Host "  ✅ Auto-detected SRE Agent managed identity principal ID" -ForegroundColor Green
        }
        elseif ($deploySreAgent) {
            Write-Host "  ⚠️  SRE Agent principal ID was not returned by the deployment. Agent-specific RBAC was skipped." -ForegroundColor Yellow
        }

        & $rbacScript @rbacParams
    }
    else {
        Write-Host "  ⚠️  RBAC script not found, skipping..." -ForegroundColor Yellow
    }
}

# Deploy application
Write-Host "`n📦 Deploying demo application to AKS..." -ForegroundColor Yellow
$k8sPath = Join-Path $PSScriptRoot "..\k8s\base\application.yaml"

if (Test-Path $k8sPath) {
    kubectl apply -f $k8sPath
    if ($LASTEXITCODE -ne 0) {
        throw "Failed to apply the demo application manifest: $k8sPath"
    }
    Write-Host "  ✅ Demo application manifest applied" -ForegroundColor Green
    
    Write-Host "`n⏳ Waiting for workloads to roll out..." -ForegroundColor Yellow
    $deploymentNamesRaw = kubectl get deployment -n pets -o jsonpath='{.items[*].metadata.name}' 2>$null
    $deploymentNames = @()
    if ($deploymentNamesRaw) {
        $deploymentNames = $deploymentNamesRaw -split '\s+' | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
    }
    if ($deploymentNames.Count -eq 0) {
        throw "No deployments were found in the pets namespace after applying the demo application manifest."
    }

    foreach ($deploymentName in $deploymentNames) {
        kubectl rollout status "deployment/$deploymentName" -n pets --timeout=300s 2>$null
        if ($LASTEXITCODE -ne 0) {
            throw "Rollout failed or timed out for deployment/$deploymentName. Check: kubectl describe deployment/$deploymentName -n pets"
        }
    }
    
    # Wait for LoadBalancer IP
    Write-Host "⏳ Waiting for store-front external IP..." -ForegroundColor Yellow
    $maxWait = 120
    $waited = 0
    $storeUrl = $null
    while ($waited -lt $maxWait) {
        $externalIp = kubectl get svc store-front -n pets -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>$null
        if ($externalIp) {
            $storeUrl = "http://$externalIp"
            break
        }
        Start-Sleep -Seconds 5
        $waited += 5
    }
    
    if ($storeUrl) {
        Write-Host "  ✅ Store Front URL: $storeUrl" -ForegroundColor Green
    }
    else {
        Write-Host "  ⚠️  Store Front external IP is still pending. Check again with: kubectl get svc store-front -n pets" -ForegroundColor Yellow
    }
}
else {
    Write-Host "  ⚠️  Application manifest not found at: $k8sPath" -ForegroundColor Yellow
}

# Run validation
Write-Host "`n🔍 Running deployment validation..." -ForegroundColor Yellow
$validateScript = Join-Path $PSScriptRoot "validate-deployment.ps1"

if (Test-Path $validateScript) {
    & pwsh -NoLogo -NoProfile -File $validateScript -ResourceGroupName $resourceGroupName
    if ($LASTEXITCODE -ne 0) {
        throw "Deployment validation failed. Review the validation output above before using the lab."
    }
}
else {
    throw "Deployment validation script not found at $validateScript"
}

$grafanaScript = Join-Path $PSScriptRoot "configure-grafana.ps1"
if (Test-Path $grafanaScript) {
    & pwsh -NoLogo -NoProfile -File $grafanaScript -ResourceGroupName $resourceGroupName
    if ($LASTEXITCODE -ne 0) {
        throw "Grafana dashboard provisioning failed. Review the Grafana output above."
    }
}
else {
    throw "Grafana configuration script not found at $grafanaScript"
}

if ($sreAgentSkipReason -and -not $outputs.sreAgentId.value) {
    Write-Host "`nℹ️  Azure SRE Agent was not deployed: $sreAgentSkipReason" -ForegroundColor Yellow
    Write-Host "   Re-run without -SkipSreAgent once Microsoft.App/agents is available in the subscription." -ForegroundColor Gray
}

# Configure SRE Agent (knowledge base, custom agents, connectors, scheduled tasks)
if ($outputs.sreAgentId.value) {
    Write-Host "`n🧠 Configuring SRE Agent (knowledge base, agents, connectors)..." -ForegroundColor Yellow
    $configureScript = Join-Path $PSScriptRoot "configure-sre-agent.ps1"
    if (Test-Path $configureScript) {
        try {
            $configureParams = @{
                ResourceGroupName = $resourceGroupName
                WorkloadName      = $WorkloadName
            }
            & $configureScript @configureParams
            if ($LASTEXITCODE -ne 0) {
                throw "SRE Agent configuration returned exit code $LASTEXITCODE"
            }
            Write-Host "  ✅ SRE Agent configuration complete" -ForegroundColor Green

            $verifyScript = Join-Path $PSScriptRoot "verify-sre-agent-configuration.ps1"
            if (-not (Test-Path $verifyScript)) {
                throw "SRE Agent verifier not found at $verifyScript"
            }
            $verifyParams = @{
                ResourceGroupName = $resourceGroupName
                WorkloadName      = $WorkloadName
                RequireMicrosoftLearnMcp = $true
            }
            & $verifyScript @verifyParams
            if ($LASTEXITCODE -ne 0) {
                throw "SRE Agent configuration verification returned exit code $LASTEXITCODE"
            }
        }
        catch {
            throw "SRE Agent configuration failed: $_"
        }
    }
    else {
        Write-Host "  ⚠️  Configuration script not found. Run configure-sre-agent.ps1 manually." -ForegroundColor Yellow
    }
}

$telemetryScript = Join-Path $PSScriptRoot "verify-telemetry.ps1"
if (Test-Path $telemetryScript) {
    & pwsh -NoLogo -NoProfile -File $telemetryScript -ResourceGroupName $resourceGroupName
    if ($LASTEXITCODE -ne 0) {
        throw "Container Insights telemetry verification failed. Review the telemetry output above."
    }
}
else {
    throw "Telemetry verification script not found at $telemetryScript"
}

# Final instructions
$aksName = if ($outputs.aksClusterName.value) { $outputs.aksClusterName.value } else { "<check Azure Portal>" }
$siteUrlDisplay = if ($storeUrl) { $storeUrl } else { "kubectl get svc store-front -n pets" }

Write-Host @"

╔══════════════════════════════════════════════════════════════════════════════╗
║                         Deployment Complete! 🎉                              ║
╠══════════════════════════════════════════════════════════════════════════════╣
║  Resources Deployed:                                                         ║
$(Format-BoxRow "    • AKS Cluster:    $aksName")
$(Format-BoxRow "    • Store Front:    $siteUrlDisplay")
║                                                                              ║
║  SRE Agent: See deployment output above for status                           ║
║    Portal: https://aka.ms/sreagent/portal                                    ║
║                                                                              ║
║  Quick Start (after SRE Agent setup):                                        ║
$(Format-BoxRow "    1. Open the store: $siteUrlDisplay")
║    2. Break something: break-oom                                             ║
║    3. Refresh store to see failure                                           ║
║    4. Ask SRE Agent: "Why are pods crashing in the pets namespace?"          ║
║    5. Fix it: fix-all                                                        ║
╚══════════════════════════════════════════════════════════════════════════════╝

"@ -ForegroundColor Cyan

