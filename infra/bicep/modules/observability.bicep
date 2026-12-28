// =============================================================================
// Observability Stack Module
// =============================================================================
// Deploys Azure Managed Grafana and Azure Monitor managed service for
// Prometheus. These integrate with SRE Agent for comprehensive monitoring.
// =============================================================================

@description('Name of the Managed Grafana workspace')
param grafanaName string

@description('Name of the Azure Monitor workspace for Prometheus')
param prometheusName string

@description('Azure region for deployment')
param location string

@description('Tags to apply to resources')
param tags object

@description('AKS cluster ID to monitor')
param aksClusterId string

var aksClusterName = last(split(aksClusterId, '/'))

resource aksCluster 'Microsoft.ContainerService/managedClusters@2024-02-01' existing = {
  name: aksClusterName
}

// =============================================================================
// RESOURCES
// =============================================================================

// Azure Monitor Workspace for Prometheus
resource azureMonitorWorkspace 'Microsoft.Monitor/accounts@2023-04-03' = {
  name: prometheusName
  location: location
  tags: tags
}

// Data collection endpoint
resource dataCollectionEndpoint 'Microsoft.Insights/dataCollectionEndpoints@2022-06-01' = {
  name: '${prometheusName}-dce'
  location: location
  tags: tags
  properties: {
    networkAcls: {
      publicNetworkAccess: 'Enabled'
    }
  }
}

// Data collection rule for Prometheus metrics
resource dataCollectionRule 'Microsoft.Insights/dataCollectionRules@2022-06-01' = {
  name: '${prometheusName}-dcr'
  location: location
  tags: tags
  properties: {
    dataCollectionEndpointId: dataCollectionEndpoint.id
    dataSources: {
      prometheusForwarder: [
        {
          name: 'PrometheusDataSource'
          streams: [
            'Microsoft-PrometheusMetrics'
          ]
          labelIncludeFilter: {}
        }
      ]
    }
    destinations: {
      monitoringAccounts: [
        {
          name: 'MonitoringAccount'
          accountResourceId: azureMonitorWorkspace.id
        }
      ]
    }
    dataFlows: [
      {
        streams: [
          'Microsoft-PrometheusMetrics'
        ]
        destinations: [
          'MonitoringAccount'
        ]
      }
    ]
  }
}

// DCE association - must be named 'configurationAccessEndpoint' per Azure requirements
resource aksPrometheusDceAssociation 'Microsoft.Insights/dataCollectionRuleAssociations@2022-06-01' = {
  name: 'configurationAccessEndpoint'
  scope: aksCluster
  properties: {
    description: 'Data collection endpoint association for Prometheus metrics'
    dataCollectionEndpointId: dataCollectionEndpoint.id
  }
}

// DCR association - separate resource with distinct name
resource aksPrometheusDcrAssociation 'Microsoft.Insights/dataCollectionRuleAssociations@2022-06-01' = {
  name: '${prometheusName}-dcr-association'
  scope: aksCluster
  properties: {
    description: 'Data collection rule association for Prometheus metrics'
    dataCollectionRuleId: dataCollectionRule.id
  }
}

// Azure Managed Grafana
resource grafana 'Microsoft.Dashboard/grafana@2023-09-01' = {
  name: grafanaName
  location: location
  tags: tags
  sku: {
    name: 'Standard'
  }
  identity: {
    type: 'SystemAssigned'
  }
  properties: {
    publicNetworkAccess: 'Enabled'
    zoneRedundancy: 'Disabled'
    apiKey: 'Disabled'
    deterministicOutboundIP: 'Disabled'
    grafanaIntegrations: {
      azureMonitorWorkspaceIntegrations: [
        {
          azureMonitorWorkspaceResourceId: azureMonitorWorkspace.id
        }
      ]
    }
  }
}

// Grant Grafana Monitoring Reader on the resource group.
resource grafanaMonitoringReaderRole 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(grafana.id, subscription().subscriptionId, 'MonitoringReader')
  properties: {
    roleDefinitionId: subscriptionResourceId(
      'Microsoft.Authorization/roleDefinitions',
      '43d0d8ad-25c7-4714-9337-8ba259a9fe05'
    ) // Monitoring Reader
    principalId: grafana.identity.principalId
    principalType: 'ServicePrincipal'
  }
}

resource grafanaMonitoringDataReaderRole 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(azureMonitorWorkspace.id, grafana.id, 'MonitoringDataReader')
  scope: azureMonitorWorkspace
  properties: {
    roleDefinitionId: subscriptionResourceId(
      'Microsoft.Authorization/roleDefinitions',
      'b0d8363b-8ddd-447d-831f-62ca05bff136'
    ) // Monitoring Data Reader
    principalId: grafana.identity.principalId
    principalType: 'ServicePrincipal'
  }
}

// Grant the deploying user Grafana Admin on the workspace.
// Without a Grafana data-plane role, the Grafana REST API rejects the
// deployer's token with HTTP 401, which breaks dashboard provisioning.
resource grafanaDeployerAdminRole 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(grafana.id, deployer().objectId, '22926164-76b3-42b3-bc55-97df8dab3e41')
  scope: grafana
  properties: {
    roleDefinitionId: subscriptionResourceId(
      'Microsoft.Authorization/roleDefinitions',
      '22926164-76b3-42b3-bc55-97df8dab3e41'
    ) // Grafana Admin
    principalId: deployer().objectId
    principalType: 'User'
  }
}

resource aksMetricsPublisherRole 'Microsoft.Authorization/roleAssignments@2022-04-01' = {  name: guid(azureMonitorWorkspace.id, aksCluster.id, 'MonitoringMetricsPublisher')
  scope: azureMonitorWorkspace
  properties: {
    roleDefinitionId: subscriptionResourceId(
      'Microsoft.Authorization/roleDefinitions',
      '3913510d-42f4-4e42-8a64-420c390055eb'
    )
    principalId: aksCluster.identity.principalId
    principalType: 'ServicePrincipal'
  }
}

// =============================================================================
// OUTPUTS
// =============================================================================

output grafanaId string = grafana.id
output grafanaName string = grafana.name
output grafanaEndpoint string = grafana.properties.endpoint
output azureMonitorWorkspaceId string = azureMonitorWorkspace.id
output dataCollectionEndpointId string = dataCollectionEndpoint.id
output dataCollectionRuleId string = dataCollectionRule.id
output dataCollectionEndpointAssociationId string = aksPrometheusDceAssociation.id
output dataCollectionRuleAssociationId string = aksPrometheusDcrAssociation.id
