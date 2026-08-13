[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateSet('Prepare', 'Accept', 'Inspect')]
    [string]$Action,

    [string]$RuntimeTaskPath,
    [string]$RuntimeRoot,
    [string]$AdapterManifestPath,
    [string]$AdapterRoot,
    [string]$RequestPath,
    [string]$WorkerRoot,
    [string]$JobPath,
    [string]$ResultPath,
    [switch]$AsJson
)

$ErrorActionPreference = 'Stop'
$projectRoot = Split-Path -Parent $PSScriptRoot
if (-not $WorkerRoot) {
    $WorkerRoot = Join-Path $projectRoot 'runtime\agent_os_worker_jobs'
}
if (-not $RuntimeRoot) {
    $RuntimeRoot = Join-Path $projectRoot 'runtime\agent_os_tasks'
}
if (-not $AdapterRoot) {
    $AdapterRoot = Join-Path $projectRoot 'adapters'
}
Import-Module (Join-Path $projectRoot 'src\AgentOSWorkerProtocol.psm1') -Force

$arguments = @{
    Action = $Action
    WorkerRoot = $WorkerRoot
    RuntimeRoot = $RuntimeRoot
    AdapterRoot = $AdapterRoot
}
foreach ($name in @(
    'RuntimeTaskPath',
    'AdapterManifestPath',
    'RequestPath',
    'JobPath',
    'ResultPath'
)) {
    if ($PSBoundParameters.ContainsKey($name)) {
        $arguments[$name] = Get-Variable -Name $name -ValueOnly
    }
}
$result = Invoke-AgentOSWorkerProtocol @arguments
if ($AsJson) {
    return $result | ConvertTo-Json -Depth 50
}
return $result
