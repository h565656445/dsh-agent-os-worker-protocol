$ErrorActionPreference = 'Stop'

# Pester 5 兼容化：初始化与辅助函数移入 BeforeAll（Discovery/Run 作用域隔离），
# 候选验证经 HERMES_HARNESS_ROOT 注入真实项目根；晋级后 $PSScriptRoot 兜底，行为等价。
BeforeAll {

    $script:HarnessRoot = $env:HERMES_HARNESS_ROOT
    if (-not $script:HarnessRoot) {
        $script:HarnessRoot = Split-Path -Parent $PSScriptRoot
    }
    $projectRoot = $script:HarnessRoot
$workerRunnerPath = Join-Path $projectRoot 'runner\agent_os_worker.ps1'
$runtimeRunnerPath = Join-Path $projectRoot 'runner\agent_os_runtime.ps1'
$planningRunnerPath = Join-Path $projectRoot 'runner\agent_os_planner.ps1'
$inputSchemaPath = Join-Path $projectRoot 'schemas\agent_os_worker_input.schema.json'
$resultSchemaPath = Join-Path $projectRoot 'schemas\agent_os_worker_result.schema.json'
$workerModulePath = Join-Path $projectRoot 'src\AgentOSWorkerProtocol.psm1'
$legacyLedgerFixturePaths = @(
    (Join-Path $PSScriptRoot 'fixtures\agent_os_worker_ledger_v0.1-no-request.jsonl'),
    (Join-Path $PSScriptRoot 'fixtures\agent_os_worker_ledger_v0.1-request-no-mode.jsonl'),
    (Join-Path $PSScriptRoot 'fixtures\agent_os_worker_ledger_v0.1.jsonl'),
    (Join-Path $PSScriptRoot 'fixtures\agent_os_worker_ledger_v0.1-mode-hashed.jsonl')
)
$legacyJobFixturePaths = @(
    (Join-Path $PSScriptRoot 'fixtures\worker-job-20260717-222129-955a5870.fixture.json'),
    (Join-Path $PSScriptRoot 'fixtures\worker-job-20260717-223957-ec2ef42f.fixture.json')
)
$legacyPreparedJobFixturePath = Join-Path $PSScriptRoot 'fixtures\worker-job-20260717-222129-955a5870-prepared.fixture.json'

$workerRunner = {
    [CmdletBinding()]
    param(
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

    $arguments = @{}
    foreach ($entry in $PSBoundParameters.GetEnumerator()) {
        $arguments[$entry.Key] = $entry.Value
    }
    if ($JobPath -and -not $WorkerRoot) {
        $arguments.WorkerRoot = Split-Path -Parent $JobPath
    }
    if ($RuntimeTaskPath -and -not $RuntimeRoot) {
        $arguments.RuntimeRoot = Split-Path -Parent $RuntimeTaskPath
    }
    if ($AdapterManifestPath -and -not $AdapterRoot) {
        $arguments.AdapterRoot = Split-Path -Parent $AdapterManifestPath
    }
    & $workerRunnerPath @arguments
}

function New-TestRunningAgentOSTask {
    param([Parameter(Mandatory)][string]$Root)

    $planRoot = Join-Path $Root 'plans'
    $plan = & $planningRunnerPath `
        -Action Initialize `
        -Objective '把 Hermes Harness 逐步建设为受控 Agent OS' `
        -RuntimeRoot $planRoot `
        -AsJson | ConvertFrom-Json -Depth 50
    $null = & $planningRunnerPath -Action Advance -RunPath $plan.run_path -RuntimeRoot $planRoot -AsJson
    $approved = & $planningRunnerPath -Action Approve -RunPath $plan.run_path -RuntimeRoot $planRoot -AsJson |
        ConvertFrom-Json -Depth 50

    $authorizationPath = Join-Path $Root 'authorization.json'
    [ordered]@{
        schema_version = 'bootstrap-0.1'
        task_key = 'AOS-001'
        plan_id = $approved.plan_id
        plan_path = $approved.plan_path
        plan_approved_sha256 = $approved.approved_sha256
        authorization = [ordered]@{
            source = 'user'
            instruction = '开始 AOS-001'
            granted_at = [DateTimeOffset]::Now.ToString('o')
            scope = @('implement', 'verify')
            excluded = @('complete_without_user_approval', 'start_AOS-002')
        }
        state = 'authorized'
    } | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $authorizationPath -Encoding utf8
    $authorizationSha256 = (Get-FileHash -LiteralPath $authorizationPath -Algorithm SHA256).Hash
    $runtimeRoot = Join-Path $Root 'runtime-tasks'
    $task = & $runtimeRunnerPath `
        -Action Initialize `
        -PlanPath $approved.plan_path `
        -PlanTaskId AOS-001 `
        -AuthorizationPath $authorizationPath `
        -AuthorizationSha256 $authorizationSha256 `
        -RuntimeRoot $runtimeRoot `
        -AsJson | ConvertFrom-Json -Depth 50
    $null = & $runtimeRunnerPath `
        -Action Transition `
        -TaskPath $task.task_path `
        -RuntimeRoot $runtimeRoot `
        -ToState ready `
        -Reason 'worker protocol fixture ready' `
        -AsJson
    $null = & $runtimeRunnerPath `
        -Action Transition `
        -TaskPath $task.task_path `
        -RuntimeRoot $runtimeRoot `
        -ToState running `
        -Reason 'worker protocol fixture running' `
        -AsJson
    return $task
}

function New-TestWorkerAdapterManifest {
    param([Parameter(Mandatory)][string]$Path)

    [ordered]@{
        schema_version = '0.1'
        adapter_id = 'test-local-summary'
        adapter_type = 'local_tool'
        display_name = 'Test local summary adapter'
        capabilities = @(
            [ordered]@{
                capability = 'summarize_text'
                context_slots = @(
                    [ordered]@{
                        slot = 'source'
                        required = $true
                        max_items = 1
                        max_bytes = 1024
                        content_mode = 'text_utf8'
                        allowed_roots = @('.')
                        allowed_extensions = @('.md')
                    }
                )
                outputs = @('summary')
            }
        )
        permissions = [ordered]@{
            context_read = 'snapshotted_only'
            output_write = 'job_output_only'
            network = $false
            side_effects = @()
        }
    } | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $Path -Encoding utf8
}

function New-TestPreparedSummaryJob {
    param([Parameter(Mandatory)][string]$Root)

    $runtimeTask = New-TestRunningAgentOSTask -Root $Root
    $sourcePath = Join-Path $Root 'source.md'
    Set-Content -LiteralPath $sourcePath -Value '# Source' -Encoding utf8
    $adapterPath = Join-Path $Root 'adapter.json'
    New-TestWorkerAdapterManifest -Path $adapterPath
    $requestPath = Join-Path $Root 'request.json'
    [ordered]@{
        schema_version = '0.1'
        capability = 'summarize_text'
        objective = '生成带证据的摘要'
        context = @([ordered]@{ slot = 'source'; path = $sourcePath })
        requested_outputs = @('summary')
        permissions_requested = [ordered]@{
            output_write = $true
            network = $false
            side_effects = @()
        }
    } | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $requestPath -Encoding utf8
    return & $workerRunner `
        -Action Prepare `
        -RuntimeTaskPath $runtimeTask.task_path `
        -AdapterManifestPath $adapterPath `
        -RequestPath $requestPath `
        -WorkerRoot (Join-Path $Root 'worker-jobs') `
        -AsJson | ConvertFrom-Json -Depth 50
}

function New-TestWorkerResultFile {
    param(
        [Parameter(Mandatory)]$Prepared,
        [string]$Status = 'succeeded',
        [string[]]$Errors = @(),
        [bool]$Network = $false,
        [string]$AdapterId,
        [string]$Capability
    )

    if (-not $AdapterId) { $AdapterId = [string]$Prepared.adapter_id }
    if (-not $Capability) { $Capability = [string]$Prepared.capability }
    $evidencePath = Join-Path $Prepared.job_path 'output\summary.md'
    Set-Content -LiteralPath $evidencePath -Value '# Summary' -Encoding utf8
    $resultPath = Join-Path $Prepared.job_path 'output\worker_result.json'
    [ordered]@{
        schema_version = '0.1'
        job_id = [string]$Prepared.job_id
        adapter_id = $AdapterId
        capability = $Capability
        input_sha256 = [string]$Prepared.input_sha256
        status = $Status
        summary = '摘要结果'
        permissions_used = [ordered]@{ output_write = $true; network = $Network; side_effects = @() }
        evidence = @([ordered]@{
            path = 'output/summary.md'
            kind = 'artifact'
            content_mode = 'text_utf8'
            sha256 = (Get-FileHash -LiteralPath $evidencePath -Algorithm SHA256).Hash
        })
        errors = @($Errors)
        completed_at = [DateTimeOffset]::Now.ToString('o')
    } | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $resultPath -Encoding utf8
    return [pscustomobject]@{
        result_path = $resultPath
        evidence_path = $evidencePath
    }
}

function Restore-TestWorkerJobFixture {
    param(
        [Parameter(Mandatory)][string]$ManifestPath,
        [Parameter(Mandatory)][string]$WorkerRoot
    )

    $manifest = Get-Content -LiteralPath $ManifestPath -Raw | ConvertFrom-Json -Depth 20
    $jobPath = Join-Path $WorkerRoot ([string]$manifest.job_id)
    $null = New-Item -ItemType Directory -Path $jobPath -Force
    foreach ($file in @($manifest.files)) {
        $destination = Join-Path $jobPath (([string]$file.path).Replace('/', [IO.Path]::DirectorySeparatorChar))
        $null = New-Item -ItemType Directory -Path (Split-Path -Parent $destination) -Force
        [IO.File]::WriteAllBytes($destination, [Convert]::FromBase64String([string]$file.base64))
    }
    [IO.File]::WriteAllBytes((Join-Path $jobPath 'job.lock'), [byte[]]::new(0))
    return $jobPath
}

}

Describe 'Agent OS Worker protocol public interface' {
    It 'prepares only the context declared by the selected capability' {
        $root = Join-Path $TestDrive 'minimal-context'
        $runtimeTask = New-TestRunningAgentOSTask -Root $root
        $sourcePath = Join-Path $root 'source.md'
        $extraPath = Join-Path $root 'extra.md'
        Set-Content -LiteralPath $sourcePath -Value '# Source' -Encoding utf8
        Set-Content -LiteralPath $extraPath -Value '# Extra' -Encoding utf8
        $adapterPath = Join-Path $root 'adapter.json'
        New-TestWorkerAdapterManifest -Path $adapterPath
        $requestPath = Join-Path $root 'request.json'
        [ordered]@{
            schema_version = '0.1'
            capability = 'summarize_text'
            objective = '对唯一输入文件生成摘要'
            context = @(
                [ordered]@{ slot = 'source'; path = $sourcePath }
            )
            requested_outputs = @('summary')
            permissions_requested = [ordered]@{
                output_write = $true
                network = $false
                side_effects = @()
            }
        } | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $requestPath -Encoding utf8

        $prepared = & $workerRunner `
            -Action Prepare `
            -RuntimeTaskPath $runtimeTask.task_path `
            -AdapterManifestPath $adapterPath `
            -RequestPath $requestPath `
            -WorkerRoot (Join-Path $root 'worker-jobs') `
            -AsJson | ConvertFrom-Json -Depth 50

        $prepared.state | Should -Be 'prepared'
        $prepared.adapter_id | Should -Be 'test-local-summary'
        $prepared.capability | Should -Be 'summarize_text'
        $prepared.context_count | Should -Be 1
        $inputJson = Get-Content -LiteralPath $prepared.input_path -Raw
        ($inputJson | Test-Json -SchemaFile $inputSchemaPath) | Should -Be $true
        $input = $inputJson | ConvertFrom-Json -Depth 50
        @($input.context).Count | Should -Be 1
        $input.context[0].slot | Should -Be 'source'
        $input.context[0].content_mode | Should -Be 'text_utf8'
        $input.context[0].source_sha256 | Should -Be (Get-FileHash -LiteralPath $sourcePath -Algorithm SHA256).Hash
        (@($input.runtime_task.PSObject.Properties.Name) -contains 'contract_path') | Should -Be $false
        $input.request_sha256 | Should -Be (Get-FileHash -LiteralPath $requestPath -Algorithm SHA256).Hash
        $preparedEvent = Get-Content -LiteralPath (Join-Path $prepared.job_path 'ledger.jsonl') |
            Select-Object -First 1 | ConvertFrom-Json -Depth 20
        $preparedEvent.request_sha256 | Should -Be $input.request_sha256
        $runtimeInspection = & $runtimeRunnerPath `
            -Action Inspect `
            -TaskPath $runtimeTask.task_path `
            -RuntimeRoot (Split-Path -Parent $runtimeTask.task_path) `
            -AsJson | ConvertFrom-Json -Depth 50
        $input.runtime_task.ledger_head_sha256 | Should -Be $runtimeInspection.ledger_head_sha256
        $input.runtime_task.ledger_sequence | Should -Be $runtimeInspection.last_trusted_sequence
        @(Get-ChildItem -LiteralPath (Join-Path $prepared.job_path 'context') -File).Count | Should -Be 1
        @(Get-ChildItem -LiteralPath $prepared.job_path -Recurse -File | Where-Object Name -eq 'extra.md').Count |
            Should -Be 0
    }

    It 'rejects context outside the declared capability before creating a job' {
        $root = Join-Path $TestDrive 'undeclared-context'
        $runtimeTask = New-TestRunningAgentOSTask -Root $root
        $sourcePath = Join-Path $root 'source.md'
        $extraPath = Join-Path $root 'extra.md'
        Set-Content -LiteralPath $sourcePath -Value '# Source' -Encoding utf8
        Set-Content -LiteralPath $extraPath -Value '# Extra' -Encoding utf8
        $adapterPath = Join-Path $root 'adapter.json'
        New-TestWorkerAdapterManifest -Path $adapterPath
        $requestPath = Join-Path $root 'request.json'
        [ordered]@{
            schema_version = '0.1'
            capability = 'summarize_text'
            objective = '尝试携带未声明上下文'
            context = @(
                [ordered]@{ slot = 'source'; path = $sourcePath },
                [ordered]@{ slot = 'private_notes'; path = $extraPath }
            )
            requested_outputs = @('summary')
            permissions_requested = [ordered]@{
                output_write = $true
                network = $false
                side_effects = @()
            }
        } | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $requestPath -Encoding utf8
        $workerRoot = Join-Path $root 'worker-jobs'

        $thrownMessage = $null
        try {
            $null = & $workerRunner `
                -Action Prepare `
                -RuntimeTaskPath $runtimeTask.task_path `
                -AdapterManifestPath $adapterPath `
                -RequestPath $requestPath `
                -WorkerRoot $workerRoot
        }
        catch {
            $thrownMessage = $_.Exception.Message
        }

        $thrownMessage | Should -Match 'undeclared context slot'
        Test-Path -LiteralPath $workerRoot | Should -Be $false
    }

    It 'rejects permissions beyond the adapter boundary before creating a job' {
        $root = Join-Path $TestDrive 'permission-boundary'
        $runtimeTask = New-TestRunningAgentOSTask -Root $root
        $sourcePath = Join-Path $root 'source.md'
        Set-Content -LiteralPath $sourcePath -Value '# Source' -Encoding utf8
        $adapterPath = Join-Path $root 'adapter.json'
        New-TestWorkerAdapterManifest -Path $adapterPath
        $requestPath = Join-Path $root 'request.json'
        [ordered]@{
            schema_version = '0.1'
            capability = 'summarize_text'
            objective = '尝试申请适配器没有声明的网络权限'
            context = @(
                [ordered]@{ slot = 'source'; path = $sourcePath }
            )
            requested_outputs = @('summary')
            permissions_requested = [ordered]@{
                output_write = $true
                network = $true
                side_effects = @()
            }
        } | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $requestPath -Encoding utf8
        $workerRoot = Join-Path $root 'worker-jobs'

        $thrownMessage = $null
        try {
            $null = & $workerRunner `
                -Action Prepare `
                -RuntimeTaskPath $runtimeTask.task_path `
                -AdapterManifestPath $adapterPath `
                -RequestPath $requestPath `
                -WorkerRoot $workerRoot
        }
        catch {
            $thrownMessage = $_.Exception.Message
        }

        $thrownMessage | Should -Match 'exceeds adapter network permission'
        Test-Path -LiteralPath $workerRoot | Should -Be $false
    }

    It 'rejects a declared context file that exceeds the adapter byte limit' {
        $root = Join-Path $TestDrive 'oversized-context'
        $runtimeTask = New-TestRunningAgentOSTask -Root $root
        $sourcePath = Join-Path $root 'source.md'
        Set-Content -LiteralPath $sourcePath -Value ('x' * 2048) -Encoding utf8
        $adapterPath = Join-Path $root 'adapter.json'
        New-TestWorkerAdapterManifest -Path $adapterPath
        $requestPath = Join-Path $root 'request.json'
        [ordered]@{
            schema_version = '0.1'
            capability = 'summarize_text'
            objective = '尝试提交超限上下文'
            context = @([ordered]@{ slot = 'source'; path = $sourcePath })
            requested_outputs = @('summary')
            permissions_requested = [ordered]@{ output_write = $true; network = $false; side_effects = @() }
        } | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $requestPath -Encoding utf8
        $workerRoot = Join-Path $root 'worker-jobs'

        $thrownMessage = $null
        try {
            $null = & $workerRunner `
                -Action Prepare `
                -RuntimeTaskPath $runtimeTask.task_path `
                -AdapterManifestPath $adapterPath `
                -RequestPath $requestPath `
                -WorkerRoot $workerRoot
        }
        catch {
            $thrownMessage = $_.Exception.Message
        }
        $thrownMessage | Should -Match 'context byte limit'
        Test-Path -LiteralPath $workerRoot | Should -Be $false
    }

    It 'rejects a context file outside the adapter allowed roots' {
        $root = Join-Path $TestDrive 'context-root-boundary'
        $runtimeTask = New-TestRunningAgentOSTask -Root $root
        $allowedRoot = Join-Path $root 'allowed'
        $null = New-Item -ItemType Directory -Path $allowedRoot
        $sourcePath = Join-Path $root 'outside.md'
        Set-Content -LiteralPath $sourcePath -Value '# Outside' -Encoding utf8
        $adapterPath = Join-Path $allowedRoot 'adapter.json'
        New-TestWorkerAdapterManifest -Path $adapterPath
        $requestPath = Join-Path $root 'request.json'
        [ordered]@{
            schema_version = '0.1'
            capability = 'summarize_text'
            objective = '尝试读取适配器允许根目录之外的文件'
            context = @([ordered]@{ slot = 'source'; path = $sourcePath })
            requested_outputs = @('summary')
            permissions_requested = [ordered]@{ output_write = $true; network = $false; side_effects = @() }
        } | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $requestPath -Encoding utf8
        $workerRoot = Join-Path $root 'worker-jobs'

        $thrownMessage = $null
        try {
            $null = & $workerRunner `
                -Action Prepare `
                -RuntimeTaskPath $runtimeTask.task_path `
                -AdapterManifestPath $adapterPath `
                -RequestPath $requestPath `
                -WorkerRoot $workerRoot
        }
        catch {
            $thrownMessage = $_.Exception.Message
        }
        $thrownMessage | Should -Match 'outside adapter allowed roots'
        Test-Path -LiteralPath $workerRoot | Should -Be $false
    }

    It 'rejects credential-like text content before creating a job' {
        $root = Join-Path $TestDrive 'credential-content'
        $runtimeTask = New-TestRunningAgentOSTask -Root $root
        $sourcePath = Join-Path $root 'source.md'
        Set-Content -LiteralPath $sourcePath -Value 'api_key = sk-examplecredential123456789' -Encoding utf8
        $adapterPath = Join-Path $root 'adapter.json'
        New-TestWorkerAdapterManifest -Path $adapterPath
        $requestPath = Join-Path $root 'request.json'
        [ordered]@{
            schema_version = '0.1'
            capability = 'summarize_text'
            objective = '不应持久化凭据内容'
            context = @([ordered]@{ slot = 'source'; path = $sourcePath })
            requested_outputs = @('summary')
            permissions_requested = [ordered]@{ output_write = $true; network = $false; side_effects = @() }
        } | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $requestPath -Encoding utf8
        $workerRoot = Join-Path $root 'worker-jobs'

        $thrownMessage = $null
        try {
            $null = & $workerRunner `
                -Action Prepare `
                -RuntimeTaskPath $runtimeTask.task_path `
                -AdapterManifestPath $adapterPath `
                -RequestPath $requestPath `
                -WorkerRoot $workerRoot
        }
        catch { $thrownMessage = $_.Exception.Message }
        $thrownMessage | Should -Match 'credential-like text'
        Test-Path -LiteralPath $workerRoot | Should -Be $false
    }

    It 'scans a text slot even when its extension is log' {
        $root = Join-Path $TestDrive 'credential-log-content'
        $runtimeTask = New-TestRunningAgentOSTask -Root $root
        $sourcePath = Join-Path $root 'source.log'
        Set-Content -LiteralPath $sourcePath -Value 'cookie: sensitive-session-value' -Encoding utf8
        $adapterPath = Join-Path $root 'adapter.json'
        New-TestWorkerAdapterManifest -Path $adapterPath
        $adapter = Get-Content -LiteralPath $adapterPath -Raw | ConvertFrom-Json -Depth 20
        $adapter.capabilities[0].context_slots[0].allowed_extensions = @('.log')
        $adapter | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $adapterPath -Encoding utf8
        $requestPath = Join-Path $root 'request.json'
        [ordered]@{
            schema_version = '0.1'; capability = 'summarize_text'; objective = '扫描日志文本'
            context = @([ordered]@{ slot = 'source'; path = $sourcePath })
            requested_outputs = @('summary')
            permissions_requested = [ordered]@{ output_write = $true; network = $false; side_effects = @() }
        } | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $requestPath -Encoding utf8

        $thrownMessage = $null
        try {
            $null = & $workerRunner `
                -Action Prepare `
                -RuntimeTaskPath $runtimeTask.task_path `
                -AdapterManifestPath $adapterPath `
                -RequestPath $requestPath `
                -WorkerRoot (Join-Path $root 'worker-jobs')
        }
        catch { $thrownMessage = $_.Exception.Message }
        $thrownMessage | Should -Match 'credential-like text'
    }

    It 'requires the protocol output channel for every prepared job' {
        $root = Join-Path $TestDrive 'output-channel-required'
        $runtimeTask = New-TestRunningAgentOSTask -Root $root
        $sourcePath = Join-Path $root 'source.md'
        Set-Content -LiteralPath $sourcePath -Value '# Source' -Encoding utf8
        $adapterPath = Join-Path $root 'adapter.json'
        New-TestWorkerAdapterManifest -Path $adapterPath
        $requestPath = Join-Path $root 'request.json'
        [ordered]@{
            schema_version = '0.1'; capability = 'summarize_text'; objective = '无输出通道'
            context = @([ordered]@{ slot = 'source'; path = $sourcePath })
            requested_outputs = @('summary')
            permissions_requested = [ordered]@{ output_write = $false; network = $false; side_effects = @() }
        } | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $requestPath -Encoding utf8

        $thrownMessage = $null
        try {
            $null = & $workerRunner `
                -Action Prepare `
                -RuntimeTaskPath $runtimeTask.task_path `
                -AdapterManifestPath $adapterPath `
                -RequestPath $requestPath `
                -WorkerRoot (Join-Path $root 'worker-jobs')
        }
        catch { $thrownMessage = $_.Exception.Message }
        $thrownMessage | Should -Match 'request failed schema validation|not valid with the schema'
    }

    It 'requires a separate approval mechanism for every sensitive side effect' {
        $root = Join-Path $TestDrive 'side-effect-gate'
        $runtimeTask = New-TestRunningAgentOSTask -Root $root
        $sourcePath = Join-Path $root 'source.md'
        Set-Content -LiteralPath $sourcePath -Value '# Source' -Encoding utf8
        $adapterPath = Join-Path $root 'adapter.json'
        New-TestWorkerAdapterManifest -Path $adapterPath
        $adapter = Get-Content -LiteralPath $adapterPath -Raw | ConvertFrom-Json -Depth 20
        $adapter.permissions.side_effects = @('publish')
        $adapter | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $adapterPath -Encoding utf8
        $requestPath = Join-Path $root 'request.json'
        [ordered]@{
            schema_version = '0.1'
            capability = 'summarize_text'
            objective = '尝试发布'
            context = @([ordered]@{ slot = 'source'; path = $sourcePath })
            requested_outputs = @('summary')
            permissions_requested = [ordered]@{ output_write = $true; network = $false; side_effects = @('publish') }
        } | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $requestPath -Encoding utf8

        $thrownMessage = $null
        try {
            $null = & $workerRunner `
                -Action Prepare `
                -RuntimeTaskPath $runtimeTask.task_path `
                -AdapterManifestPath $adapterPath `
                -RequestPath $requestPath `
                -WorkerRoot (Join-Path $root 'worker-jobs')
        }
        catch { $thrownMessage = $_.Exception.Message }
        $thrownMessage | Should -Match 'separate human approval'
    }

    It 'does not infer trust roots from supplied task and adapter paths' {
        $root = Join-Path $TestDrive 'configured-trust-roots'
        $runtimeTask = New-TestRunningAgentOSTask -Root $root
        $sourcePath = Join-Path $root 'source.md'
        Set-Content -LiteralPath $sourcePath -Value '# Source' -Encoding utf8
        $adapterPath = Join-Path $root 'adapter.json'
        New-TestWorkerAdapterManifest -Path $adapterPath
        $requestPath = Join-Path $root 'request.json'
        [ordered]@{
            schema_version = '0.1'
            capability = 'summarize_text'
            objective = '不应由传入路径反推信任根'
            context = @([ordered]@{ slot = 'source'; path = $sourcePath })
            requested_outputs = @('summary')
            permissions_requested = [ordered]@{ output_write = $true; network = $false; side_effects = @() }
        } | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $requestPath -Encoding utf8

        $thrownMessage = $null
        try {
            $null = & $workerRunnerPath `
                -Action Prepare `
                -RuntimeTaskPath $runtimeTask.task_path `
                -AdapterManifestPath $adapterPath `
                -RequestPath $requestPath `
                -WorkerRoot (Join-Path $root 'worker-jobs')
        }
        catch { $thrownMessage = $_.Exception.Message }
        $thrownMessage | Should -Match 'configured runtime root'
    }

    It 'rejects an adapter manifest outside the explicitly configured adapter root' {
        $root = Join-Path $TestDrive 'adapter-trust-root'
        $runtimeTask = New-TestRunningAgentOSTask -Root $root
        $sourcePath = Join-Path $root 'source.md'
        Set-Content -LiteralPath $sourcePath -Value '# Source' -Encoding utf8
        $adapterPath = Join-Path $root 'outside-adapter.json'
        New-TestWorkerAdapterManifest -Path $adapterPath
        $trustedAdapterRoot = Join-Path $root 'trusted-adapters'
        $null = New-Item -ItemType Directory -Path $trustedAdapterRoot
        $requestPath = Join-Path $root 'request.json'
        [ordered]@{
            schema_version = '0.1'
            capability = 'summarize_text'
            objective = '拒绝未注册适配器'
            context = @([ordered]@{ slot = 'source'; path = $sourcePath })
            requested_outputs = @('summary')
            permissions_requested = [ordered]@{ output_write = $true; network = $false; side_effects = @() }
        } | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $requestPath -Encoding utf8

        $thrownMessage = $null
        try {
            $null = & $workerRunner `
                -Action Prepare `
                -RuntimeTaskPath $runtimeTask.task_path `
                -RuntimeRoot (Split-Path -Parent $runtimeTask.task_path) `
                -AdapterManifestPath $adapterPath `
                -AdapterRoot $trustedAdapterRoot `
                -RequestPath $requestPath `
                -WorkerRoot (Join-Path $root 'worker-jobs')
        }
        catch { $thrownMessage = $_.Exception.Message }
        $thrownMessage | Should -Match 'adapter manifest path must remain inside'
    }

    It 'accepts a structured terminal result only when every evidence hash matches' {
        $root = Join-Path $TestDrive 'accepted-result'
        $runtimeTask = New-TestRunningAgentOSTask -Root $root
        $sourcePath = Join-Path $root 'source.md'
        Set-Content -LiteralPath $sourcePath -Value '# Source' -Encoding utf8
        $adapterPath = Join-Path $root 'adapter.json'
        New-TestWorkerAdapterManifest -Path $adapterPath
        $requestPath = Join-Path $root 'request.json'
        [ordered]@{
            schema_version = '0.1'
            capability = 'summarize_text'
            objective = '生成带证据的摘要'
            context = @([ordered]@{ slot = 'source'; path = $sourcePath })
            requested_outputs = @('summary')
            permissions_requested = [ordered]@{
                output_write = $true
                network = $false
                side_effects = @()
            }
        } | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $requestPath -Encoding utf8
        $workerRoot = Join-Path $root 'worker-jobs'
        $prepared = & $workerRunner `
            -Action Prepare `
            -RuntimeTaskPath $runtimeTask.task_path `
            -AdapterManifestPath $adapterPath `
            -RequestPath $requestPath `
            -WorkerRoot $workerRoot `
            -AsJson | ConvertFrom-Json -Depth 50
        $evidencePath = Join-Path $prepared.job_path 'output\summary.md'
        Set-Content -LiteralPath $evidencePath -Value '# Summary' -Encoding utf8
        $resultPath = Join-Path $prepared.job_path 'output\worker_result.json'
        [ordered]@{
            schema_version = '0.1'
            job_id = $prepared.job_id
            adapter_id = $prepared.adapter_id
            capability = $prepared.capability
            input_sha256 = $prepared.input_sha256
            status = 'succeeded'
            summary = '摘要已生成'
            permissions_used = [ordered]@{
                output_write = $true
                network = $false
                side_effects = @()
            }
            evidence = @(
                [ordered]@{
                    path = 'output/summary.md'
                    kind = 'artifact'
                    content_mode = 'text_utf8'
                    sha256 = (Get-FileHash -LiteralPath $evidencePath -Algorithm SHA256).Hash
                }
            )
            errors = @()
            completed_at = [DateTimeOffset]::Now.ToString('o')
        } | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $resultPath -Encoding utf8

        (Get-Content -LiteralPath $resultPath -Raw | Test-Json -SchemaFile $resultSchemaPath) | Should -Be $true
        $accepted = & $workerRunner `
            -Action Accept `
            -JobPath $prepared.job_path `
            -ResultPath $resultPath `
            -AsJson | ConvertFrom-Json -Depth 50

        $accepted.state | Should -Be 'succeeded'
        $accepted.result_sha256 | Should -Be (Get-FileHash -LiteralPath $resultPath -Algorithm SHA256).Hash
        $accepted.evidence_count | Should -Be 1
        Test-Path -LiteralPath $accepted.receipt_path -PathType Leaf | Should -Be $true
        $inspection = & $workerRunner `
            -Action Inspect `
            -JobPath $prepared.job_path `
            -AsJson | ConvertFrom-Json -Depth 50
        $inspection.state | Should -Be 'succeeded'
        $inspection.ledger_integrity | Should -Be 'valid'
        $inspection.evidence_integrity | Should -Be 'valid'
        $inspection.ledger_head_sha256 | Should -Match '^[A-F0-9]{64}$'

        Add-Content -LiteralPath $evidencePath -Value 'tampered after acceptance' -Encoding utf8
        $tamperedInspection = & $workerRunner `
            -Action Inspect `
            -JobPath $prepared.job_path `
            -AsJson | ConvertFrom-Json -Depth 50
        $tamperedInspection.ledger_integrity | Should -Be 'valid'
        $tamperedInspection.evidence_integrity | Should -Be 'broken'
    }

    It 'rejects a mismatched evidence hash and leaves the job prepared' {
        $root = Join-Path $TestDrive 'mismatched-evidence'
        $prepared = New-TestPreparedSummaryJob -Root $root
        $evidencePath = Join-Path $prepared.job_path 'output\summary.md'
        Set-Content -LiteralPath $evidencePath -Value '# Summary' -Encoding utf8
        $resultPath = Join-Path $prepared.job_path 'output\worker_result.json'
        [ordered]@{
            schema_version = '0.1'
            job_id = $prepared.job_id
            adapter_id = $prepared.adapter_id
            capability = $prepared.capability
            input_sha256 = $prepared.input_sha256
            status = 'succeeded'
            summary = '摘要已生成'
            permissions_used = [ordered]@{ output_write = $true; network = $false; side_effects = @() }
            evidence = @([ordered]@{ path = 'output/summary.md'; kind = 'artifact'; content_mode = 'text_utf8'; sha256 = ('A' * 64) -join '' })
            errors = @()
            completed_at = [DateTimeOffset]::Now.ToString('o')
        } | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $resultPath -Encoding utf8

        $thrownMessage = $null
        try {
            $null = & $workerRunner -Action Accept -JobPath $prepared.job_path -ResultPath $resultPath
        }
        catch {
            $thrownMessage = $_.Exception.Message
        }
        $thrownMessage | Should -Match 'evidence hash mismatch'
        $inspection = & $workerRunner -Action Inspect -JobPath $prepared.job_path -AsJson |
            ConvertFrom-Json -Depth 50
        $inspection.state | Should -Be 'prepared'
        $inspection.ledger_integrity | Should -Be 'valid'
        Test-Path -LiteralPath (Join-Path $prepared.job_path 'result_receipt.json') | Should -Be $false
    }

    It 'rejects reported permission use beyond the prepared input' {
        $root = Join-Path $TestDrive 'result-permission-overreach'
        $prepared = New-TestPreparedSummaryJob -Root $root
        $evidencePath = Join-Path $prepared.job_path 'output\summary.md'
        Set-Content -LiteralPath $evidencePath -Value '# Summary' -Encoding utf8
        $resultPath = Join-Path $prepared.job_path 'output\worker_result.json'
        [ordered]@{
            schema_version = '0.1'
            job_id = $prepared.job_id
            adapter_id = $prepared.adapter_id
            capability = $prepared.capability
            input_sha256 = $prepared.input_sha256
            status = 'succeeded'
            summary = '摘要已生成'
            permissions_used = [ordered]@{ output_write = $true; network = $true; side_effects = @() }
            evidence = @([ordered]@{
                path = 'output/summary.md'
                kind = 'artifact'
                content_mode = 'text_utf8'
                sha256 = (Get-FileHash -LiteralPath $evidencePath -Algorithm SHA256).Hash
            })
            errors = @()
            completed_at = [DateTimeOffset]::Now.ToString('o')
        } | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $resultPath -Encoding utf8

        $thrownMessage = $null
        try {
            $null = & $workerRunner -Action Accept -JobPath $prepared.job_path -ResultPath $resultPath
        }
        catch {
            $thrownMessage = $_.Exception.Message
        }
        $thrownMessage | Should -Match 'unauthorized network use'
        $inspection = & $workerRunner -Action Inspect -JobPath $prepared.job_path -AsJson |
            ConvertFrom-Json -Depth 50
        $inspection.state | Should -Be 'prepared'
        $inspection.ledger_integrity | Should -Be 'valid'
    }

    It 'rejects credential-like text evidence before accepting a terminal result' {
        $root = Join-Path $TestDrive 'credential-evidence'
        $prepared = New-TestPreparedSummaryJob -Root $root
        $files = New-TestWorkerResultFile -Prepared $prepared
        Set-Content -LiteralPath $files.evidence_path -Value 'api_key: sk-outputcredential123456789' -Encoding utf8
        $result = Get-Content -LiteralPath $files.result_path -Raw | ConvertFrom-Json -Depth 20
        $result.evidence[0].sha256 = (Get-FileHash -LiteralPath $files.evidence_path -Algorithm SHA256).Hash
        $result | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $files.result_path -Encoding utf8

        $thrownMessage = $null
        try { $null = & $workerRunner -Action Accept -JobPath $prepared.job_path -ResultPath $files.result_path }
        catch { $thrownMessage = $_.Exception.Message }
        $thrownMessage | Should -Match 'credential-like text'
        (& $workerRunner -Action Inspect -JobPath $prepared.job_path -AsJson |
            ConvertFrom-Json -Depth 50).state | Should -Be 'prepared'
    }

    It 'rejects a text evidence path falsely reported as binary' {
        $root = Join-Path $TestDrive 'false-binary-evidence'
        $prepared = New-TestPreparedSummaryJob -Root $root
        $files = New-TestWorkerResultFile -Prepared $prepared
        Set-Content -LiteralPath $files.evidence_path -Value 'api_key: sk-falsebinarycredential123456789' -Encoding utf8
        $result = Get-Content -LiteralPath $files.result_path -Raw | ConvertFrom-Json -Depth 20
        $result.evidence[0].content_mode = 'binary'
        $result.evidence[0].sha256 = (Get-FileHash -LiteralPath $files.evidence_path -Algorithm SHA256).Hash
        $result | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $files.result_path -Encoding utf8

        $thrownMessage = $null
        try { $null = & $workerRunner -Action Accept -JobPath $prepared.job_path -ResultPath $files.result_path }
        catch { $thrownMessage = $_.Exception.Message }
        $thrownMessage | Should -Match 'not valid with the schema|schema validation|trusted protocol content mode'
        (& $workerRunner -Action Inspect -JobPath $prepared.job_path -AsJson |
            ConvertFrom-Json -Depth 50).state | Should -Be 'prepared'
    }

    It 'rejects credential-like bytes in evidence with an unknown binary extension' {
        $root = Join-Path $TestDrive 'binary-credential-evidence'
        $prepared = New-TestPreparedSummaryJob -Root $root
        $files = New-TestWorkerResultFile -Prepared $prepared
        $binaryPath = Join-Path $prepared.job_path 'output\secret.blob'
        Set-Content -LiteralPath $binaryPath -Value 'api_key: sk-binarycredential123456789' -Encoding utf8
        $result = Get-Content -LiteralPath $files.result_path -Raw | ConvertFrom-Json -Depth 20
        $result.evidence[0].path = 'output/secret.blob'
        $result.evidence[0].kind = 'artifact'
        $result.evidence[0].content_mode = 'binary'
        $result.evidence[0].sha256 = (Get-FileHash -LiteralPath $binaryPath -Algorithm SHA256).Hash
        $result | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $files.result_path -Encoding utf8

        $thrownMessage = $null
        try { $null = & $workerRunner -Action Accept -JobPath $prepared.job_path -ResultPath $files.result_path }
        catch { $thrownMessage = $_.Exception.Message }
        $thrownMessage | Should -Match 'credential-like text'
        (& $workerRunner -Action Inspect -JobPath $prepared.job_path -AsJson |
            ConvertFrom-Json -Depth 50).state | Should -Be 'prepared'
    }

    It 'validates every fixed legacy 0.1 Worker Ledger hash format' {
        $module = Import-Module $workerModulePath -Force -PassThru
        foreach ($fixturePath in $legacyLedgerFixturePaths) {
            $events = @([IO.File]::ReadAllLines($fixturePath) | ForEach-Object {
                $_ | ConvertFrom-Json -Depth 20
            })
            $events.Count | Should -Be 2
            foreach ($event in $events) {
                $candidates = @(& $module {
                    param($LegacyEvent)
                    Get-WorkerLedgerEventSha256Candidates -Event $LegacyEvent
                } $event)
                ($candidates -contains [string]$event.event_sha256) | Should -Be $true
            }
            $fixtureJobPath = Join-Path $TestDrive ([string]$events[0].job_id)
            $null = New-Item -ItemType Directory -Path $fixtureJobPath -Force
            $fixtureLedgerPath = Join-Path $fixtureJobPath 'ledger.jsonl'
            Copy-Item -LiteralPath $fixturePath -Destination $fixtureLedgerPath
            $trusted = & $module {
                param($FixtureJobPath, $FixtureLedgerPath)
                Get-WorkerTrustedLedger -Context ([pscustomobject]@{
                    job_path = $FixtureJobPath
                    ledger_path = $FixtureLedgerPath
                })
            } $fixtureJobPath $fixtureLedgerPath
            $trusted.integrity | Should -Be 'valid'
            $trusted.last_sequence | Should -Be 2
        }
    }

    It 'inspects complete legacy 0.1 Worker jobs through compatibility schemas' {
        $workerRoot = Join-Path $TestDrive 'legacy-worker-jobs'
        $null = New-Item -ItemType Directory -Path $workerRoot -Force
        foreach ($fixturePath in $legacyJobFixturePaths) {
            $jobPath = Restore-TestWorkerJobFixture -ManifestPath $fixturePath -WorkerRoot $workerRoot
            $inspection = & $workerRunner `
                -Action Inspect `
                -JobPath $jobPath `
                -WorkerRoot $workerRoot `
                -AsJson | ConvertFrom-Json -Depth 50
            $inspection.state | Should -Be 'succeeded'
            $inspection.ledger_integrity | Should -Be 'valid'
            $inspection.evidence_integrity | Should -Be 'valid'
            $inspection.last_sequence | Should -Be 2
        }
    }

    It 'refuses a legacy prepared job without a request hash before writing a receipt' {
        $workerRoot = Join-Path $TestDrive 'legacy-prepared-worker-jobs'
        $null = New-Item -ItemType Directory -Path $workerRoot -Force
        $jobPath = Restore-TestWorkerJobFixture `
            -ManifestPath $legacyPreparedJobFixturePath `
            -WorkerRoot $workerRoot
        $before = & $workerRunner `
            -Action Inspect `
            -JobPath $jobPath `
            -WorkerRoot $workerRoot `
            -AsJson | ConvertFrom-Json -Depth 50
        $before.state | Should -Be 'prepared'
        $before.ledger_integrity | Should -Be 'valid'
        $before.evidence_integrity | Should -Be 'not_applicable'

        $thrownMessage = $null
        try {
            $null = & $workerRunner `
                -Action Accept `
                -JobPath $jobPath `
                -WorkerRoot $workerRoot `
                -ResultPath (Join-Path $jobPath 'output\worker_result.json')
        }
        catch { $thrownMessage = $_.Exception.Message }
        $thrownMessage | Should -Match 'legacy prepared job lacks a request hash binding'
        Test-Path -LiteralPath (Join-Path $jobPath 'result_receipt.json') | Should -Be $false
        @([IO.File]::ReadAllLines((Join-Path $jobPath 'ledger.jsonl'))).Count | Should -Be 1
        (& $workerRunner -Action Inspect -JobPath $jobPath -WorkerRoot $workerRoot -AsJson |
            ConvertFrom-Json -Depth 50).state | Should -Be 'prepared'
    }

    It 'binds evidence content mode into the terminal Ledger hash' {
        $root = Join-Path $TestDrive 'ledger-content-mode-tamper'
        $prepared = New-TestPreparedSummaryJob -Root $root
        $files = New-TestWorkerResultFile -Prepared $prepared
        $null = & $workerRunner `
            -Action Accept `
            -JobPath $prepared.job_path `
            -ResultPath $files.result_path `
            -AsJson

        $ledgerPath = Join-Path $prepared.job_path 'ledger.jsonl'
        $events = @([IO.File]::ReadAllLines($ledgerPath) | ForEach-Object {
            $_ | ConvertFrom-Json -Depth 20
        })
        $events[-1].evidence[0].content_mode = 'binary'
        [IO.File]::WriteAllLines(
            $ledgerPath,
            @($events | ForEach-Object { $_ | ConvertTo-Json -Depth 20 -Compress }),
            [Text.UTF8Encoding]::new($false)
        )

        $inspection = & $workerRunner -Action Inspect -JobPath $prepared.job_path -AsJson |
            ConvertFrom-Json -Depth 50
        $inspection.ledger_integrity | Should -Be 'broken'
        $inspection.ledger_errors[0] | Should -Match 'invalid content or hash'
    }

    It 'rejects a Worker Ledger version downgrade from 0.2 to 0.1' {
        $root = Join-Path $TestDrive 'ledger-version-downgrade'
        $prepared = New-TestPreparedSummaryJob -Root $root
        $files = New-TestWorkerResultFile -Prepared $prepared
        $null = & $workerRunner `
            -Action Accept `
            -JobPath $prepared.job_path `
            -ResultPath $files.result_path `
            -AsJson

        $ledgerPath = Join-Path $prepared.job_path 'ledger.jsonl'
        $events = @([IO.File]::ReadAllLines($ledgerPath) | ForEach-Object {
            $_ | ConvertFrom-Json -Depth 20
        })
        $events[-1].schema_version = '0.1'
        $module = Import-Module $workerModulePath -Force -PassThru
        $events[-1].event_sha256 = @(& $module {
            param($DowngradedEvent)
            Get-WorkerLedgerEventSha256Candidates -Event $DowngradedEvent
        } $events[-1])[0]
        [IO.File]::WriteAllLines(
            $ledgerPath,
            @($events | ForEach-Object { $_ | ConvertTo-Json -Depth 20 -Compress }),
            [Text.UTF8Encoding]::new($false)
        )

        $inspection = & $workerRunner -Action Inspect -JobPath $prepared.job_path -AsJson |
            ConvertFrom-Json -Depth 50
        $inspection.ledger_integrity | Should -Be 'broken'
        $inspection.ledger_errors[0] | Should -Match 'chain or lifecycle|version downgrade'
    }

    It 'binds result identity to the hashed Worker input instead of mutable job cache' {
        $root = Join-Path $TestDrive 'immutable-result-binding'
        $prepared = New-TestPreparedSummaryJob -Root $root
        $files = New-TestWorkerResultFile `
            -Prepared $prepared `
            -AdapterId 'attacker-worker' `
            -Capability 'attacker_capability'
        $jobPath = Join-Path $prepared.job_path 'job.json'
        $job = Get-Content -LiteralPath $jobPath -Raw | ConvertFrom-Json -Depth 20
        $job.adapter_id = 'attacker-worker'
        $job.capability = 'attacker_capability'
        $job | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $jobPath -Encoding utf8

        $thrownMessage = $null
        try { $null = & $workerRunner -Action Accept -JobPath $prepared.job_path -ResultPath $files.result_path }
        catch { $thrownMessage = $_.Exception.Message }
        $thrownMessage | Should -Match 'trusted prepared job|hashed Worker input'
        Test-Path -LiteralPath (Join-Path $prepared.job_path 'result_receipt.json') | Should -Be $false
    }

    It 'recovers a stale mutable job snapshot from a valid terminal Ledger' {
        $root = Join-Path $TestDrive 'recover-job-snapshot'
        $prepared = New-TestPreparedSummaryJob -Root $root
        $files = New-TestWorkerResultFile -Prepared $prepared
        $null = & $workerRunner `
            -Action Accept `
            -JobPath $prepared.job_path `
            -ResultPath $files.result_path `
            -AsJson
        $jobPath = Join-Path $prepared.job_path 'job.json'
        $job = Get-Content -LiteralPath $jobPath -Raw | ConvertFrom-Json -Depth 20
        $job.state = 'prepared'
        $job | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $jobPath -Encoding utf8

        $inspection = & $workerRunner -Action Inspect -JobPath $prepared.job_path -AsJson |
            ConvertFrom-Json -Depth 50
        $inspection.state | Should -Be 'succeeded'
        $inspection.ledger_integrity | Should -Be 'valid'
        $inspection.evidence_integrity | Should -Be 'valid'
        $inspection.snapshot_rewritten | Should -Be $true
        (Get-Content -LiteralPath $jobPath -Raw | ConvertFrom-Json -Depth 20).state | Should -Be 'succeeded'
    }

    It 'never overwrites a pre-existing untrusted result receipt' {
        $root = Join-Path $TestDrive 'preexisting-receipt'
        $prepared = New-TestPreparedSummaryJob -Root $root
        $files = New-TestWorkerResultFile -Prepared $prepared
        $receiptPath = Join-Path $prepared.job_path 'result_receipt.json'
        Set-Content -LiteralPath $receiptPath -Value 'sentinel' -Encoding utf8

        $thrownMessage = $null
        try { $null = & $workerRunner -Action Accept -JobPath $prepared.job_path -ResultPath $files.result_path }
        catch { $thrownMessage = $_.Exception.Message }
        $thrownMessage | Should -Match 'pre-existing result receipt'
        (Get-Content -LiteralPath $receiptPath -Raw).Trim() | Should -Be 'sentinel'
    }

    It 'recovers an exact receipt left before the terminal Ledger append' {
        $root = Join-Path $TestDrive 'recover-orphan-receipt'
        $prepared = New-TestPreparedSummaryJob -Root $root
        $files = New-TestWorkerResultFile -Prepared $prepared
        $resultSha256 = (Get-FileHash -LiteralPath $files.result_path -Algorithm SHA256).Hash
        $evidenceSha256 = (Get-FileHash -LiteralPath $files.evidence_path -Algorithm SHA256).Hash
        $receiptPath = Join-Path $prepared.job_path 'result_receipt.json'
        [ordered]@{
            schema_version = '0.1'
            job_id = $prepared.job_id
            accepted_at = [DateTimeOffset]::Now.ToString('o')
            state = 'succeeded'
            input_sha256 = $prepared.input_sha256
            result_path = 'output/worker_result.json'
            result_sha256 = $resultSha256
            evidence = @([ordered]@{
                path = 'output/summary.md'
                kind = 'artifact'
                content_mode = 'text_utf8'
                sha256 = $evidenceSha256
            })
        } | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $receiptPath -Encoding utf8

        $accepted = & $workerRunner `
            -Action Accept `
            -JobPath $prepared.job_path `
            -ResultPath $files.result_path `
            -AsJson | ConvertFrom-Json -Depth 50
        $accepted.state | Should -Be 'succeeded'
        $inspection = & $workerRunner -Action Inspect -JobPath $prepared.job_path -AsJson |
            ConvertFrom-Json -Depth 50
        $inspection.ledger_integrity | Should -Be 'valid'
        $inspection.evidence_integrity | Should -Be 'valid'
    }

    It 'rejects a pre-existing receipt with undeclared fields' {
        $root = Join-Path $TestDrive 'receipt-extra-field'
        $prepared = New-TestPreparedSummaryJob -Root $root
        $files = New-TestWorkerResultFile -Prepared $prepared
        $receiptPath = Join-Path $prepared.job_path 'result_receipt.json'
        [ordered]@{
            schema_version = '0.1'; job_id = $prepared.job_id
            accepted_at = [DateTimeOffset]::Now.ToString('o'); state = 'succeeded'
            input_sha256 = $prepared.input_sha256; result_path = 'output/worker_result.json'
            result_sha256 = (Get-FileHash -LiteralPath $files.result_path -Algorithm SHA256).Hash
            evidence = @([ordered]@{
                path = 'output/summary.md'; kind = 'artifact'; content_mode = 'text_utf8'
                sha256 = (Get-FileHash -LiteralPath $files.evidence_path -Algorithm SHA256).Hash
            })
            undeclared = 'must not be anchored'
        } | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $receiptPath -Encoding utf8

        $thrownMessage = $null
        try { $null = & $workerRunner -Action Accept -JobPath $prepared.job_path -ResultPath $files.result_path }
        catch { $thrownMessage = $_.Exception.Message }
        $thrownMessage | Should -Match 'pre-existing result receipt'
    }

    It 'uses the job lock to reject concurrent result acceptance' {
        $root = Join-Path $TestDrive 'concurrent-accept'
        $prepared = New-TestPreparedSummaryJob -Root $root
        $files = New-TestWorkerResultFile -Prepared $prepared
        $lockPath = Join-Path $prepared.job_path 'job.lock'
        if (-not (Test-Path -LiteralPath $lockPath)) {
            [IO.File]::WriteAllText($lockPath, '')
        }
        $handle = [IO.File]::Open($lockPath, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
        try {
            $thrownMessage = $null
            try { $null = & $workerRunner -Action Accept -JobPath $prepared.job_path -ResultPath $files.result_path }
            catch { $thrownMessage = $_.Exception.Message }
            $thrownMessage | Should -Match 'already accepting a result|lock'
        }
        finally {
            $handle.Dispose()
        }
        Test-Path -LiteralPath (Join-Path $prepared.job_path 'result_receipt.json') | Should -Be $false
    }

    It 'requires failed and blocked results to include at least one error' {
        foreach ($status in @('failed', 'blocked')) {
            $document = [ordered]@{
                schema_version = '0.1'
                job_id = 'worker-job-20260717-000000-abcdef12'
                adapter_id = 'test-local-summary'
                capability = 'summarize_text'
                input_sha256 = ('A' * 64) -join ''
                status = $status
                summary = '未完成'
                permissions_used = [ordered]@{ output_write = $true; network = $false; side_effects = @() }
                evidence = @([ordered]@{ path = 'output/failure.log'; kind = 'log'; content_mode = 'text_utf8'; sha256 = ('B' * 64) -join '' })
                errors = @()
                completed_at = [DateTimeOffset]::Now.ToString('o')
            } | ConvertTo-Json -Depth 20
            $schemaAccepted = $true
            try {
                $null = $document | Test-Json -SchemaFile $resultSchemaPath -ErrorAction Stop
            }
            catch {
                $schemaAccepted = $false
            }
            $schemaAccepted | Should -Be $false
        }
    }
}
