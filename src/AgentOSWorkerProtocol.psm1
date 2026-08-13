Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$projectRoot = Split-Path -Parent $PSScriptRoot
$adapterSchemaPath = Join-Path $projectRoot 'schemas\agent_os_worker_adapter.schema.json'
$requestSchemaPath = Join-Path $projectRoot 'schemas\agent_os_worker_request.schema.json'
$inputSchemaPath = Join-Path $projectRoot 'schemas\agent_os_worker_input.schema.json'
$resultSchemaPath = Join-Path $projectRoot 'schemas\agent_os_worker_result.schema.json'
$receiptSchemaPath = Join-Path $projectRoot 'schemas\agent_os_worker_receipt.schema.json'
$legacyInputSchemaPath = Join-Path $projectRoot 'schemas\agent_os_worker_input_legacy_0.1.schema.json'
$legacyResultSchemaPath = Join-Path $projectRoot 'schemas\agent_os_worker_result_legacy_0.1.schema.json'
$legacyReceiptSchemaPath = Join-Path $projectRoot 'schemas\agent_os_worker_receipt_legacy_0.1.schema.json'
$workerZeroHash = [string]::new('0', 64)
$workerTextEvidenceExtensions = @(
    '.md', '.txt', '.json', '.yaml', '.yml', '.csv', '.log', '.ini', '.xml',
    '.html', '.htm', '.ps1', '.psm1', '.py', '.js', '.ts', '.css'
)
Import-Module (Join-Path $PSScriptRoot 'AgentOSRuntime.psm1') -Force

function Get-WorkerNowText {
    return [DateTimeOffset]::Now.ToString('o')
}

function ConvertTo-WorkerDateText {
    param([Parameter(Mandatory)]$Value)
    if ($Value -is [DateTimeOffset] -or $Value -is [DateTime]) {
        return $Value.ToString('o')
    }
    return [string]$Value
}

function Write-WorkerJson {
    param(
        [Parameter(Mandatory)]$InputObject,
        [Parameter(Mandatory)][string]$LiteralPath
    )
    $json = $InputObject | ConvertTo-Json -Depth 50
    [IO.File]::WriteAllText($LiteralPath, $json + [Environment]::NewLine, [Text.UTF8Encoding]::new($false))
}

function Write-WorkerJsonAtomic {
    param(
        [Parameter(Mandatory)]$InputObject,
        [Parameter(Mandatory)][string]$LiteralPath
    )
    $temporaryPath = "$LiteralPath.tmp-$([Guid]::NewGuid().ToString('N'))"
    try {
        Write-WorkerJson -InputObject $InputObject -LiteralPath $temporaryPath
        [IO.File]::Move($temporaryPath, $LiteralPath, $true)
    }
    finally {
        if (Test-Path -LiteralPath $temporaryPath -PathType Leaf) {
            Remove-Item -LiteralPath $temporaryPath -Force
        }
    }
}

function Write-WorkerJsonCreateNew {
    param(
        [Parameter(Mandatory)]$InputObject,
        [Parameter(Mandatory)][string]$LiteralPath
    )
    $json = $InputObject | ConvertTo-Json -Depth 50
    $bytes = [Text.UTF8Encoding]::new($false).GetBytes($json + [Environment]::NewLine)
    $stream = [IO.File]::Open($LiteralPath, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
    try {
        $stream.Write($bytes, 0, $bytes.Length)
        $stream.Flush($true)
    }
    finally {
        $stream.Dispose()
    }
}

function Read-WorkerJson {
    param([Parameter(Mandatory)][string]$LiteralPath)
    if (-not (Test-Path -LiteralPath $LiteralPath -PathType Leaf)) {
        throw "Agent OS Worker JSON file not found: $LiteralPath"
    }
    return Get-Content -LiteralPath $LiteralPath -Raw -ErrorAction Stop |
        ConvertFrom-Json -Depth 50 -ErrorAction Stop
}

function Read-WorkerJsonDocument {
    param([Parameter(Mandatory)][string]$LiteralPath)
    if (-not (Test-Path -LiteralPath $LiteralPath -PathType Leaf)) {
        throw "Agent OS Worker JSON file not found: $LiteralPath"
    }
    $bytes = [IO.File]::ReadAllBytes($LiteralPath)
    try {
        $text = [Text.UTF8Encoding]::new($false, $true).GetString($bytes)
        if ($text.Length -gt 0 -and $text[0] -eq [char]0xFEFF) {
            $text = $text.Substring(1)
        }
        $document = $text | ConvertFrom-Json -Depth 50 -ErrorAction Stop
    }
    catch {
        throw "Agent OS Worker JSON file is unreadable: $LiteralPath"
    }
    $hash = [Security.Cryptography.SHA256]::HashData($bytes)
    return [pscustomobject]@{
        document = $document
        sha256 = [Convert]::ToHexString($hash)
        size_bytes = [int64]$bytes.LongLength
    }
}

function Get-WorkerFileSha256 {
    param([Parameter(Mandatory)][string]$LiteralPath)
    return (Get-FileHash -LiteralPath $LiteralPath -Algorithm SHA256 -ErrorAction Stop).Hash.ToUpperInvariant()
}

function Get-WorkerTextSha256 {
    param([Parameter(Mandatory)][string]$Text)
    $bytes = [Text.Encoding]::UTF8.GetBytes($Text)
    $hash = [Security.Cryptography.SHA256]::HashData($bytes)
    return [Convert]::ToHexString($hash)
}

function Test-WorkerJsonSchema {
    param(
        [Parameter(Mandatory)]$Document,
        [Parameter(Mandatory)][string]$SchemaPath
    )
    $json = $Document | ConvertTo-Json -Depth 50
    return [bool]($json | Test-Json -SchemaFile $SchemaPath -ErrorAction Stop)
}

function Test-WorkerVersionedJsonSchema {
    param(
        [Parameter(Mandatory)]$Document,
        [Parameter(Mandatory)][string]$CurrentSchemaPath,
        [Parameter(Mandatory)][string]$LegacySchemaPath,
        [Parameter(Mandatory)][string]$LedgerVersion
    )

    try {
        if (Test-WorkerJsonSchema -Document $Document -SchemaPath $CurrentSchemaPath) {
            return $true
        }
    }
    catch {}
    if ($LedgerVersion -ne '0.1') {
        return $false
    }
    try {
        return Test-WorkerJsonSchema -Document $Document -SchemaPath $LegacySchemaPath
    }
    catch {
        return $false
    }
}

function Assert-WorkerNotReparsePoint {
    param([Parameter(Mandatory)][string]$LiteralPath)
    if (-not (Test-Path -LiteralPath $LiteralPath)) {
        return
    }
    $item = Get-Item -LiteralPath $LiteralPath -Force -ErrorAction Stop
    $linkType = if ($item.PSObject.Properties['LinkType']) { [string]$item.LinkType } else { '' }
    if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0 -or
        -not [string]::IsNullOrWhiteSpace($linkType)) {
        throw "Agent OS Worker path cannot be a link or reparse point: $LiteralPath"
    }
}

function Assert-WorkerPathAncestors {
    param([Parameter(Mandatory)][string]$LiteralPath)
    $fullPath = [IO.Path]::GetFullPath($LiteralPath)
    $root = [IO.Path]::GetPathRoot($fullPath)
    $current = $root
    Assert-WorkerNotReparsePoint -LiteralPath $current
    foreach ($segment in @(($fullPath.Substring($root.Length)) -split '[\\/]' | Where-Object { $_ })) {
        $current = Join-Path $current $segment
        if (-not (Test-Path -LiteralPath $current)) {
            break
        }
        Assert-WorkerNotReparsePoint -LiteralPath $current
    }
}

function Assert-WorkerSafeText {
    param([Parameter(Mandatory)][string]$Text)
    $patterns = @(
        '(?i)\b(?:sk-[A-Za-z0-9_-]{12,}|gh[pousr]_[A-Za-z0-9]{20,})\b',
        '(?i)(?:\bapi[-_ ]?key\b|\baccess[-_ ]?token\b|\brefresh[-_ ]?token\b|\bclient[-_ ]?secret\b|\bsecret\b|\btoken\b|\bpassword\b|\bcookie\b|密码|口令|密钥|令牌|凭据)\s*[:=：]\s*\S+',
        '(?i)\bBearer\s+[A-Za-z0-9._~+/-]+=*',
        '\b(?:AKIA|ASIA)[A-Z0-9]{16}\b'
    )
    foreach ($pattern in $patterns) {
        if ($Text -match $pattern) {
            throw 'Agent OS Worker refuses to persist credential-like text.'
        }
    }
}

function Get-WorkerTrustedEvidenceContentMode {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Kind
    )

    if ($Kind -in @('report', 'log')) {
        return 'text_utf8'
    }
    $extension = [IO.Path]::GetExtension($Path).ToLowerInvariant()
    if ($extension -in $workerTextEvidenceExtensions) {
        return 'text_utf8'
    }
    return 'binary'
}

function Get-WorkerEvidenceRecordContentMode {
    param([Parameter(Mandatory)]$Record)

    if ($Record.PSObject.Properties['content_mode']) {
        return [string]$Record.content_mode
    }
    return Get-WorkerTrustedEvidenceContentMode `
        -Path ([string]$Record.path) `
        -Kind ([string]$Record.kind)
}

function Assert-WorkerSafeEvidenceBytes {
    param(
        [Parameter(Mandatory)][byte[]]$Bytes,
        [switch]$RequireValidUtf8,
        [Parameter(Mandatory)][string]$Path
    )

    if ($RequireValidUtf8) {
        try {
            $probeText = [Text.UTF8Encoding]::new($false, $true).GetString($Bytes)
        }
        catch {
            throw "Agent OS Worker text evidence is not valid UTF-8: $Path"
        }
    }
    else {
        # Binary outputs are still scanned as a loss-tolerant UTF-8 probe so an
        # untrusted Worker cannot hide textual credentials behind an extension.
        $probeText = [Text.UTF8Encoding]::new($false, $false).GetString($Bytes)
    }
    Assert-WorkerSafeText -Text $probeText
}

function Test-WorkerPathWithinRoot {
    param(
        [Parameter(Mandatory)][string]$RootPath,
        [Parameter(Mandatory)][string]$CandidatePath
    )
    $root = [IO.Path]::GetFullPath($RootPath).TrimEnd('\', '/')
    $candidate = [IO.Path]::GetFullPath($CandidatePath)
    return $candidate.StartsWith($root + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)
}

function ConvertTo-WorkerLedgerEventHashInput {
    param(
        [Parameter(Mandatory)]$Event,
        [Parameter(Mandatory)][bool]$IncludeRequestSha256,
        [Parameter(Mandatory)][bool]$IncludeContentMode
    )

    $ledgerVersion = [string]$Event.schema_version
    if ($ledgerVersion -notin @('0.1', '0.2')) {
        throw "Unsupported Agent OS Worker Ledger event version: $ledgerVersion"
    }
    $normalizedEvidence = @($Event.evidence | ForEach-Object {
        $entry = [ordered]@{
            path = [string]$_.path
            kind = [string]$_.kind
        }
        if ($IncludeContentMode) {
            $entry.content_mode = [string]$_.content_mode
        }
        $entry.sha256 = [string]$_.sha256
        [pscustomobject]$entry
    })

    $payload = [ordered]@{
        schema_version = $ledgerVersion
        sequence = [int]$Event.sequence
        job_id = [string]$Event.job_id
        timestamp = ConvertTo-WorkerDateText -Value $Event.timestamp
        event = [string]$Event.event
        from_state = if ($null -eq $Event.from_state) { $null } else { [string]$Event.from_state }
        to_state = [string]$Event.to_state
        input_sha256 = [string]$Event.input_sha256
        result_sha256 = if ($null -eq $Event.result_sha256) { $null } else { [string]$Event.result_sha256 }
        receipt_sha256 = if ($null -eq $Event.receipt_sha256) { $null } else { [string]$Event.receipt_sha256 }
    }
    if ($IncludeRequestSha256) {
        $payload.request_sha256 = [string]$Event.request_sha256
    }
    $payload.evidence = $normalizedEvidence
    $payload.prev_event_sha256 = [string]$Event.prev_event_sha256
    return $payload
}

function Get-WorkerLedgerEventSha256ForFormat {
    param(
        [Parameter(Mandatory)]$Event,
        [Parameter(Mandatory)][bool]$IncludeRequestSha256,
        [Parameter(Mandatory)][bool]$IncludeContentMode
    )

    $payload = ConvertTo-WorkerLedgerEventHashInput `
        -Event $Event `
        -IncludeRequestSha256 $IncludeRequestSha256 `
        -IncludeContentMode $IncludeContentMode
    return Get-WorkerTextSha256 -Text ($payload | ConvertTo-Json -Depth 20 -Compress)
}

function Get-WorkerLedgerEventSha256Candidates {
    param([Parameter(Mandatory)]$Event)

    $version = [string]$Event.schema_version
    if ($version -eq '0.2') {
        return @(Get-WorkerLedgerEventSha256ForFormat `
            -Event $Event `
            -IncludeRequestSha256 $true `
            -IncludeContentMode $true)
    }
    if ($version -ne '0.1') {
        throw "Unsupported Agent OS Worker Ledger event version: $version"
    }

    $hasRequestSha256 = [bool]$Event.PSObject.Properties['request_sha256']
    $hasContentMode = @($Event.evidence).Count -eq 0 -or
        @($Event.evidence | Where-Object { -not $_.PSObject.Properties['content_mode'] }).Count -eq 0
    $candidates = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $null = $candidates.Add((Get-WorkerLedgerEventSha256ForFormat `
        -Event $Event `
        -IncludeRequestSha256 $hasRequestSha256 `
        -IncludeContentMode $false))
    if ($hasContentMode) {
        $null = $candidates.Add((Get-WorkerLedgerEventSha256ForFormat `
            -Event $Event `
            -IncludeRequestSha256 $hasRequestSha256 `
            -IncludeContentMode $true))
    }
    return @($candidates)
}

function Get-WorkerLedgerEventSha256 {
    param([Parameter(Mandatory)]$Event)
    if ([string]$Event.schema_version -eq '0.2') {
        return Get-WorkerLedgerEventSha256ForFormat `
            -Event $Event `
            -IncludeRequestSha256 $true `
            -IncludeContentMode $true
    }
    return @(Get-WorkerLedgerEventSha256Candidates -Event $Event)[0]
}

function New-WorkerLedgerEvent {
    param(
        [Parameter(Mandatory)][int]$Sequence,
        [Parameter(Mandatory)][string]$JobId,
        [AllowNull()]$FromState,
        [Parameter(Mandatory)][string]$ToState,
        [Parameter(Mandatory)][string]$InputSha256,
        [AllowNull()]$ResultSha256,
        [AllowNull()]$ReceiptSha256,
        [Parameter(Mandatory)][string]$RequestSha256,
        [object[]]$Evidence = @(),
        [Parameter(Mandatory)][string]$PreviousEventSha256,
        [Parameter(Mandatory)][string]$EventName
    )

    $event = [ordered]@{
        schema_version = '0.2'
        sequence = $Sequence
        job_id = $JobId
        timestamp = Get-WorkerNowText
        event = $EventName
        from_state = $FromState
        to_state = $ToState
        input_sha256 = $InputSha256
        result_sha256 = $ResultSha256
        receipt_sha256 = $ReceiptSha256
        request_sha256 = $RequestSha256
        evidence = @($Evidence)
        prev_event_sha256 = $PreviousEventSha256
        event_sha256 = $null
    }
    $event.event_sha256 = Get-WorkerLedgerEventSha256 -Event $event
    return [pscustomobject]$event
}

function Write-WorkerLedgerEvent {
    param(
        [Parameter(Mandatory)][string]$LedgerPath,
        [Parameter(Mandatory)]$Event,
        [switch]$Initialize
    )
    $line = $Event | ConvertTo-Json -Depth 20 -Compress
    if ($Initialize) {
        [IO.File]::WriteAllText($LedgerPath, $line + [Environment]::NewLine, [Text.UTF8Encoding]::new($false))
    }
    else {
        [IO.File]::AppendAllText($LedgerPath, $line + [Environment]::NewLine, [Text.UTF8Encoding]::new($false))
    }
}

function Get-WorkerJobContext {
    param(
        [Parameter(Mandatory)][string]$JobPath,
        [Parameter(Mandatory)][string]$WorkerRoot
    )

    $fullJobPath = [IO.Path]::GetFullPath($JobPath)
    $fullWorkerRoot = [IO.Path]::GetFullPath($WorkerRoot)
    if (-not (Test-WorkerPathWithinRoot -RootPath $fullWorkerRoot -CandidatePath $fullJobPath)) {
        throw 'Agent OS Worker job path must remain inside WorkerRoot.'
    }
    if (-not (Test-Path -LiteralPath $fullJobPath -PathType Container)) {
        throw "Agent OS Worker job directory not found: $fullJobPath"
    }
    Assert-WorkerPathAncestors -LiteralPath $fullJobPath
    foreach ($path in @(
        (Join-Path $fullJobPath 'worker_input.json'),
        (Join-Path $fullJobPath 'job.json'),
        (Join-Path $fullJobPath 'ledger.jsonl'),
        (Join-Path $fullJobPath 'job.lock'),
        (Join-Path $fullJobPath 'result_receipt.json'),
        (Join-Path $fullJobPath 'context'),
        (Join-Path $fullJobPath 'output')
    )) {
        Assert-WorkerNotReparsePoint -LiteralPath $path
    }
    return [pscustomobject]@{
        job_path = $fullJobPath
        worker_root = $fullWorkerRoot
        input_path = Join-Path $fullJobPath 'worker_input.json'
        job_record_path = Join-Path $fullJobPath 'job.json'
        ledger_path = Join-Path $fullJobPath 'ledger.jsonl'
        output_path = Join-Path $fullJobPath 'output'
        receipt_path = Join-Path $fullJobPath 'result_receipt.json'
    }
}

function Get-WorkerTrustedLedger {
    param([Parameter(Mandatory)]$Context)

    $errors = [System.Collections.Generic.List[string]]::new()
    $trusted = [System.Collections.Generic.List[object]]::new()
    if (-not (Test-Path -LiteralPath $Context.ledger_path -PathType Leaf)) {
        $errors.Add('Worker Ledger is missing.')
        return [pscustomobject]@{
            integrity = 'broken'; errors = @($errors); events = @(); state = $null
            last_sequence = 0; head_sha256 = $workerZeroHash
        }
    }
    $lines = @([IO.File]::ReadAllLines($Context.ledger_path) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    $expectedSequence = 1
    $expectedPreviousHash = $workerZeroHash
    $expectedState = $null
    $expectedInputSha256 = $null
    $expectedRequestSha256 = $null
    $expectedLedgerVersion = $null
    foreach ($line in $lines) {
        try {
            $event = $line | ConvertFrom-Json -Depth 20 -ErrorAction Stop
        }
        catch {
            $errors.Add("Worker Ledger event $expectedSequence is unreadable.")
            break
        }
        $eventVersion = [string]$event.schema_version
        $required = @('schema_version', 'sequence', 'job_id', 'timestamp', 'event', 'from_state', 'to_state',
            'input_sha256', 'result_sha256', 'receipt_sha256', 'evidence', 'prev_event_sha256', 'event_sha256')
        if ($eventVersion -eq '0.2') {
            $required += 'request_sha256'
        }
        if (@($required | Where-Object { -not $event.PSObject.Properties[$_] }).Count -gt 0) {
            $errors.Add("Worker Ledger event $expectedSequence is structurally incomplete.")
            break
        }
        $eventRequestSha256 = if ($event.PSObject.Properties['request_sha256']) {
            [string]$event.request_sha256
        }
        else { $null }
        $fromState = if ($null -eq $event.from_state) { $null } else { [string]$event.from_state }
        $transitionValid = ($expectedSequence -eq 1 -and $null -eq $fromState -and [string]$event.to_state -eq 'prepared') -or
            ($expectedSequence -eq 2 -and $fromState -eq 'prepared' -and [string]$event.to_state -in @('succeeded', 'failed', 'blocked'))
        $versionTransitionValid = $expectedSequence -eq 1 -or
            ($expectedLedgerVersion -eq '0.1' -and $eventVersion -in @('0.1', '0.2')) -or
            ($expectedLedgerVersion -eq '0.2' -and $eventVersion -eq '0.2')
        $requestTransitionValid = $expectedSequence -eq 1 -or
            (-not [string]::IsNullOrWhiteSpace($expectedRequestSha256) -and $eventRequestSha256 -eq $expectedRequestSha256) -or
            ([string]::IsNullOrWhiteSpace($expectedRequestSha256) -and $expectedLedgerVersion -eq '0.1' -and
                (($eventVersion -eq '0.1' -and [string]::IsNullOrWhiteSpace($eventRequestSha256)) -or
                 ($eventVersion -eq '0.2' -and -not [string]::IsNullOrWhiteSpace($eventRequestSha256))))
        if ($eventVersion -notin @('0.1', '0.2') -or
            [int]$event.sequence -ne $expectedSequence -or
            [string]$event.job_id -ne (Split-Path -Leaf $Context.job_path) -or
            [string]$event.prev_event_sha256 -ne $expectedPreviousHash -or
            $fromState -ne $expectedState -or
            ($expectedSequence -gt 1 -and [string]$event.input_sha256 -ne $expectedInputSha256) -or
            -not $requestTransitionValid -or
            -not $versionTransitionValid -or
            -not $transitionValid) {
            $errors.Add("Worker Ledger event $expectedSequence violates the chain or lifecycle.")
            break
        }
        $expectedName = if ($expectedSequence -eq 1) { 'job_prepared' } else { 'result_accepted' }
        $calculatedEventSha256 = @(Get-WorkerLedgerEventSha256Candidates -Event $event)
        if ([string]$event.event -ne $expectedName -or
            [string]$event.event_sha256 -notin $calculatedEventSha256) {
            $errors.Add("Worker Ledger event $expectedSequence has invalid content or hash (stored=$([string]$event.event_sha256), calculated=$($calculatedEventSha256 -join ',')).")
            break
        }
        $trusted.Add($event)
        if ($expectedSequence -eq 1) {
            $expectedInputSha256 = [string]$event.input_sha256
            $expectedRequestSha256 = $eventRequestSha256
        }
        $expectedSequence++
        $expectedPreviousHash = [string]$event.event_sha256
        $expectedState = [string]$event.to_state
        $expectedLedgerVersion = $eventVersion
        if ($expectedState -ne 'prepared' -and $expectedSequence -le $lines.Count) {
            $errors.Add('Worker Ledger contains an event after a terminal result.')
            break
        }
    }
    if ($lines.Count -eq 0) {
        $errors.Add('Worker Ledger contains no events.')
    }
    $integrity = if ($errors.Count -eq 0 -and $trusted.Count -eq $lines.Count) { 'valid' } else { 'broken' }
    return [pscustomobject]@{
        integrity = $integrity
        errors = @($errors)
        events = @($trusted)
        state = if ($trusted.Count -gt 0) { [string]$trusted[$trusted.Count - 1].to_state } else { $null }
        last_sequence = $trusted.Count
        head_sha256 = if ($trusted.Count -gt 0) { [string]$trusted[$trusted.Count - 1].event_sha256 } else { $workerZeroHash }
    }
}

function Initialize-AgentOSWorkerJob {
    param(
        [Parameter(Mandatory)][string]$RuntimeTaskPath,
        [Parameter(Mandatory)][string]$RuntimeRoot,
        [Parameter(Mandatory)][string]$AdapterManifestPath,
        [Parameter(Mandatory)][string]$AdapterRoot,
        [Parameter(Mandatory)][string]$RequestPath,
        [Parameter(Mandatory)][string]$WorkerRoot
    )

    $fullRuntimeTaskPath = [IO.Path]::GetFullPath($RuntimeTaskPath)
    $fullRuntimeRoot = [IO.Path]::GetFullPath($RuntimeRoot)
    $runtimeState = Invoke-AgentOSRuntime `
        -Action Inspect `
        -TaskPath $fullRuntimeTaskPath `
        -RuntimeRoot $fullRuntimeRoot
    if ([string]$runtimeState.state -ne 'running' -or [string]$runtimeState.ledger_integrity -ne 'valid') {
        throw 'Agent OS Worker preparation requires a running task with a trusted Ledger.'
    }
    $runtimeContractDocument = Read-WorkerJsonDocument -LiteralPath $runtimeState.contract_path
    if ([string]$runtimeContractDocument.sha256 -ne [string]$runtimeState.contract_sha256) {
        throw 'Agent OS Worker runtime contract changed after trusted inspection.'
    }
    $runtimeContract = $runtimeContractDocument.document

    $fullAdapterPath = [IO.Path]::GetFullPath($AdapterManifestPath)
    $fullAdapterRoot = [IO.Path]::GetFullPath($AdapterRoot)
    if (-not (Test-Path -LiteralPath $fullAdapterRoot -PathType Container)) {
        throw 'Agent OS Worker configured adapter root does not exist.'
    }
    Assert-WorkerPathAncestors -LiteralPath $fullAdapterRoot
    Assert-WorkerNotReparsePoint -LiteralPath $fullAdapterRoot
    if (-not (Test-WorkerPathWithinRoot -RootPath $fullAdapterRoot -CandidatePath $fullAdapterPath)) {
        throw 'Agent OS Worker adapter manifest path must remain inside the configured adapter root.'
    }
    $fullRequestPath = [IO.Path]::GetFullPath($RequestPath)
    foreach ($path in @($fullAdapterPath, $fullRequestPath)) {
        Assert-WorkerPathAncestors -LiteralPath $path
        Assert-WorkerNotReparsePoint -LiteralPath $path
    }
    $adapterDocument = Read-WorkerJsonDocument -LiteralPath $fullAdapterPath
    $requestDocument = Read-WorkerJsonDocument -LiteralPath $fullRequestPath
    $adapter = $adapterDocument.document
    $request = $requestDocument.document
    if (-not (Test-WorkerJsonSchema -Document $adapter -SchemaPath $adapterSchemaPath)) {
        throw 'Agent OS Worker adapter manifest failed schema validation.'
    }
    if (-not (Test-WorkerJsonSchema -Document $request -SchemaPath $requestSchemaPath)) {
        throw 'Agent OS Worker request failed schema validation.'
    }
    Assert-WorkerSafeText -Text ([string]$request.objective)

    $capabilities = @($adapter.capabilities | Where-Object { [string]$_.capability -eq [string]$request.capability })
    if ($capabilities.Count -ne 1) {
        throw 'Agent OS Worker request must match exactly one adapter capability.'
    }
    $capability = $capabilities[0]
    $slotDefinitions = @{}
    foreach ($slot in @($capability.context_slots)) {
        if ($slotDefinitions.ContainsKey([string]$slot.slot)) {
            throw 'Agent OS Worker adapter contains duplicate context slots.'
        }
        $slotDefinitions[[string]$slot.slot] = $slot
    }
    foreach ($binding in @($request.context)) {
        if (-not $slotDefinitions.ContainsKey([string]$binding.slot)) {
            throw "Agent OS Worker request includes an undeclared context slot: $($binding.slot)"
        }
    }
    $validatedBindings = [System.Collections.Generic.List[object]]::new()
    foreach ($definition in $slotDefinitions.Values) {
        $bindings = @($request.context | Where-Object { [string]$_.slot -eq [string]$definition.slot })
        if ([bool]$definition.required -and $bindings.Count -eq 0) {
            throw "Agent OS Worker request is missing required context: $($definition.slot)"
        }
        if ($bindings.Count -gt [int]$definition.max_items) {
            throw "Agent OS Worker request exceeds context limit for $($definition.slot)."
        }
        foreach ($binding in $bindings) {
            $sourcePath = [IO.Path]::GetFullPath([string]$binding.path)
            if (-not (Test-Path -LiteralPath $sourcePath -PathType Leaf)) {
                throw "Agent OS Worker context file not found: $sourcePath"
            }
            Assert-WorkerPathAncestors -LiteralPath $sourcePath
            Assert-WorkerNotReparsePoint -LiteralPath $sourcePath
            if ([IO.Path]::GetExtension($sourcePath) -notin @($definition.allowed_extensions)) {
                throw "Agent OS Worker context extension is not allowed for $($definition.slot)."
            }
            $sourceBytes = [IO.File]::ReadAllBytes($sourcePath)
            if ([int64]$sourceBytes.LongLength -gt [int64]$definition.max_bytes) {
                throw "Agent OS Worker context byte limit exceeded for $($definition.slot)."
            }
            $insideAllowedRoot = $false
            foreach ($allowedRoot in @($definition.allowed_roots)) {
                $allowedRootPath = if ([IO.Path]::IsPathRooted([string]$allowedRoot)) {
                    [IO.Path]::GetFullPath([string]$allowedRoot)
                }
                else {
                    [IO.Path]::GetFullPath((Join-Path (Split-Path -Parent $fullAdapterPath) ([string]$allowedRoot)))
                }
                if (-not (Test-Path -LiteralPath $allowedRootPath -PathType Container)) {
                    throw "Agent OS Worker adapter allowed root not found: $allowedRootPath"
                }
                Assert-WorkerPathAncestors -LiteralPath $allowedRootPath
                Assert-WorkerNotReparsePoint -LiteralPath $allowedRootPath
                if (Test-WorkerPathWithinRoot -RootPath $allowedRootPath -CandidatePath $sourcePath) {
                    $insideAllowedRoot = $true
                    break
                }
            }
            if (-not $insideAllowedRoot) {
                throw "Agent OS Worker context is outside adapter allowed roots for $($definition.slot)."
            }
            Assert-WorkerSafeText -Text $sourcePath
            if ([string]$definition.content_mode -eq 'text_utf8') {
                try {
                    $sourceText = [Text.UTF8Encoding]::new($false, $true).GetString($sourceBytes)
                }
                catch {
                    throw "Agent OS Worker text context is not valid UTF-8: $sourcePath"
                }
                Assert-WorkerSafeText -Text $sourceText
            }
            $validatedBindings.Add([pscustomobject]@{
                slot = [string]$binding.slot
                source_path = $sourcePath
                source_sha256 = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($sourceBytes))
                size_bytes = [int64]$sourceBytes.LongLength
                content_mode = [string]$definition.content_mode
            })
        }
    }
    foreach ($output in @($request.requested_outputs)) {
        if ([string]$output -notin @($capability.outputs | ForEach-Object { [string]$_ })) {
            throw "Agent OS Worker requested output is not declared by the capability: $output"
        }
    }
    if ([bool]$request.permissions_requested.network -and -not [bool]$adapter.permissions.network) {
        throw 'Agent OS Worker request exceeds adapter network permission.'
    }
    if ([bool]$request.permissions_requested.output_write -and [string]$adapter.permissions.output_write -ne 'job_output_only') {
        throw 'Agent OS Worker request exceeds adapter output permission.'
    }
    if (@($request.permissions_requested.side_effects).Count -gt 0) {
        throw 'Agent OS Worker sensitive side effects require a separate human approval mechanism.'
    }
    foreach ($sideEffect in @($request.permissions_requested.side_effects)) {
        if ([string]$sideEffect -notin @($adapter.permissions.side_effects | ForEach-Object { [string]$_ })) {
            throw "Agent OS Worker request exceeds adapter side-effect permission: $sideEffect"
        }
    }

    $fullWorkerRoot = [IO.Path]::GetFullPath($WorkerRoot)
    Assert-WorkerPathAncestors -LiteralPath $fullWorkerRoot
    $jobId = 'worker-job-{0}-{1}' -f `
        [DateTimeOffset]::Now.ToString('yyyyMMdd-HHmmss'), `
        ([Guid]::NewGuid().ToString('N').Substring(0, 8))
    $jobPath = Join-Path $fullWorkerRoot $jobId
    if (-not (Test-WorkerPathWithinRoot -RootPath $fullWorkerRoot -CandidatePath $jobPath)) {
        throw 'Agent OS Worker generated job path escaped WorkerRoot.'
    }
    if (Test-Path -LiteralPath $jobPath) {
        throw 'Agent OS Worker generated job already exists.'
    }
    $contextPath = Join-Path $jobPath 'context'
    $outputPath = Join-Path $jobPath 'output'
    $null = [IO.Directory]::CreateDirectory($contextPath)
    $null = [IO.Directory]::CreateDirectory($outputPath)

    $snapshots = [System.Collections.Generic.List[object]]::new()
    $index = 0
    foreach ($binding in @($validatedBindings)) {
        $index++
        $sourcePath = [string]$binding.source_path
        $snapshotName = '{0:000}_{1}' -f $index, [IO.Path]::GetFileName($sourcePath)
        $snapshotPath = Join-Path $contextPath $snapshotName
        Copy-Item -LiteralPath $sourcePath -Destination $snapshotPath -ErrorAction Stop
        $snapshotItem = Get-Item -LiteralPath $snapshotPath -Force
        $snapshotSha256 = Get-WorkerFileSha256 -LiteralPath $snapshotPath
        $sourceSha256AfterCopy = Get-WorkerFileSha256 -LiteralPath $sourcePath
        if ([string]$binding.source_sha256 -ne $snapshotSha256 -or
            $sourceSha256AfterCopy -ne $snapshotSha256 -or
            [int64]$snapshotItem.Length -ne [int64]$binding.size_bytes) {
            throw 'Agent OS Worker context changed while its snapshot was being created.'
        }
        $snapshots.Add([pscustomobject][ordered]@{
            slot = [string]$binding.slot
            snapshot_path = $snapshotPath
            source_sha256 = $snapshotSha256
            size_bytes = [int64]$snapshotItem.Length
            content_mode = [string]$binding.content_mode
        })
    }

    $commitRuntimeState = Invoke-AgentOSRuntime `
        -Action Inspect `
        -TaskPath $fullRuntimeTaskPath `
        -RuntimeRoot $fullRuntimeRoot
    if ([string]$commitRuntimeState.state -ne 'running' -or
        [string]$commitRuntimeState.ledger_integrity -ne 'valid' -or
        [string]$commitRuntimeState.contract_sha256 -ne [string]$runtimeState.contract_sha256 -or
        [string]$commitRuntimeState.ledger_head_sha256 -ne [string]$runtimeState.ledger_head_sha256 -or
        [int]$commitRuntimeState.last_trusted_sequence -ne [int]$runtimeState.last_trusted_sequence) {
        throw 'Agent OS Worker runtime authorization changed before the job was committed.'
    }

    $input = [ordered]@{
        schema_version = '0.1'
        job_id = $jobId
        created_at = Get-WorkerNowText
        runtime_task = [ordered]@{
            task_id = [string]$runtimeContract.task_id
            task_key = [string]$runtimeContract.task_key
            contract_sha256 = [string]$runtimeState.contract_sha256
            ledger_head_sha256 = [string]$runtimeState.ledger_head_sha256
            ledger_sequence = [int]$runtimeState.last_trusted_sequence
        }
        adapter = [ordered]@{
            adapter_id = [string]$adapter.adapter_id
            adapter_type = [string]$adapter.adapter_type
            manifest_sha256 = [string]$adapterDocument.sha256
        }
        request_sha256 = [string]$requestDocument.sha256
        capability = [string]$request.capability
        objective = [string]$request.objective
        context = @($snapshots)
        requested_outputs = @($request.requested_outputs | ForEach-Object { [string]$_ })
        permissions = [ordered]@{
            context_read = 'snapshotted_only'
            output_write = if ([bool]$request.permissions_requested.output_write) { 'job_output_only' } else { 'none' }
            network = [bool]$request.permissions_requested.network
            side_effects = @($request.permissions_requested.side_effects | ForEach-Object { [string]$_ })
        }
    }
    if (-not (Test-WorkerJsonSchema -Document $input -SchemaPath $inputSchemaPath)) {
        throw 'Agent OS Worker input envelope failed schema validation.'
    }
    $inputPath = Join-Path $jobPath 'worker_input.json'
    Write-WorkerJson -InputObject $input -LiteralPath $inputPath
    $job = [ordered]@{
        schema_version = '0.1'
        job_id = $jobId
        state = 'prepared'
        created_at = Get-WorkerNowText
        updated_at = Get-WorkerNowText
        input_path = $inputPath
        input_sha256 = Get-WorkerFileSha256 -LiteralPath $inputPath
        adapter_id = [string]$adapter.adapter_id
        capability = [string]$request.capability
        runtime_task_id = [string]$runtimeContract.task_id
    }
    $jobRecordPath = Join-Path $jobPath 'job.json'
    Write-WorkerJson -InputObject $job -LiteralPath $jobRecordPath
    [IO.File]::WriteAllText((Join-Path $jobPath 'job.lock'), '', [Text.UTF8Encoding]::new($false))
    $preparedEvent = New-WorkerLedgerEvent `
        -Sequence 1 `
        -JobId $jobId `
        -FromState $null `
        -ToState prepared `
        -InputSha256 ([string]$job.input_sha256) `
        -ResultSha256 $null `
        -ReceiptSha256 $null `
        -RequestSha256 ([string]$requestDocument.sha256) `
        -PreviousEventSha256 $workerZeroHash `
        -EventName job_prepared
    Write-WorkerLedgerEvent `
        -LedgerPath (Join-Path $jobPath 'ledger.jsonl') `
        -Event $preparedEvent `
        -Initialize

    return [pscustomobject][ordered]@{
        job_id = $jobId
        state = 'prepared'
        job_path = $jobPath
        input_path = $inputPath
        input_sha256 = [string]$job.input_sha256
        adapter_id = [string]$adapter.adapter_id
        capability = [string]$request.capability
        context_count = $snapshots.Count
        ledger_head_sha256 = [string]$preparedEvent.event_sha256
    }
}

function Get-AgentOSWorkerJobInspection {
    param(
        [Parameter(Mandatory)][string]$JobPath,
        [Parameter(Mandatory)][string]$WorkerRoot
    )

    $context = Get-WorkerJobContext -JobPath $JobPath -WorkerRoot $WorkerRoot
    $ledger = Get-WorkerTrustedLedger -Context $context
    $controlErrors = [System.Collections.Generic.List[string]]::new()
    $evidenceErrors = [System.Collections.Generic.List[string]]::new()
    $job = $null
    $input = $null
    $receipt = $null
    $resultPath = $null
    $snapshotRewritten = $false
    if ([string]$ledger.integrity -eq 'valid') {
        try {
            $job = Read-WorkerJson -LiteralPath $context.job_record_path
            $input = Read-WorkerJson -LiteralPath $context.input_path
            $firstEvent = @($ledger.events)[0]
            $firstLedgerVersion = [string]$firstEvent.schema_version
            $requestBindingEvents = @($ledger.events | Where-Object {
                $_.PSObject.Properties['request_sha256'] -and
                -not [string]::IsNullOrWhiteSpace([string]$_.request_sha256)
            })
            $requestBindingEvent = if ($requestBindingEvents.Count -gt 0) {
                $requestBindingEvents[-1]
            }
            else { $null }
            $requestBindingInvalid = $null -ne $requestBindingEvent -and
                (-not $input.PSObject.Properties['request_sha256'] -or
                 [string]$input.request_sha256 -ne [string]$requestBindingEvent.request_sha256)
            if (-not (Test-WorkerVersionedJsonSchema `
                    -Document $input `
                    -CurrentSchemaPath $inputSchemaPath `
                    -LegacySchemaPath $legacyInputSchemaPath `
                    -LedgerVersion $firstLedgerVersion) -or
                [string]$input.job_id -ne (Split-Path -Leaf $context.job_path) -or
                (Get-WorkerFileSha256 -LiteralPath $context.input_path) -ne [string]$firstEvent.input_sha256 -or
                $requestBindingInvalid) {
                $controlErrors.Add('Worker input no longer matches its prepared Ledger event.')
            }
            if ([string]$job.job_id -ne (Split-Path -Leaf $context.job_path) -or
                [string]$job.input_sha256 -ne [string]$firstEvent.input_sha256 -or
                [string]$job.adapter_id -ne [string]$input.adapter.adapter_id -or
                [string]$job.capability -ne [string]$input.capability -or
                [string]$job.runtime_task_id -ne [string]$input.runtime_task.task_id) {
                $controlErrors.Add('Worker job immutable bindings do not match the hashed Worker input.')
            }
            if ([string]$ledger.state -eq 'prepared' -and [string]$job.state -ne 'prepared') {
                $controlErrors.Add('Worker prepared job cache has an impossible state.')
            }
        }
        catch {
            $controlErrors.Add($_.Exception.Message)
        }
    }

    if ([string]$ledger.integrity -eq 'valid' -and [string]$ledger.state -ne 'prepared') {
        try {
            $finalEvent = @($ledger.events)[-1]
            $finalLedgerVersion = [string]$finalEvent.schema_version
            $receipt = Read-WorkerJson -LiteralPath $context.receipt_path
            if (-not (Test-WorkerVersionedJsonSchema `
                    -Document $receipt `
                    -CurrentSchemaPath $receiptSchemaPath `
                    -LegacySchemaPath $legacyReceiptSchemaPath `
                    -LedgerVersion $finalLedgerVersion) -or
                (Get-WorkerFileSha256 -LiteralPath $context.receipt_path) -ne [string]$finalEvent.receipt_sha256 -or
                [string]$receipt.job_id -ne (Split-Path -Leaf $context.job_path) -or
                [string]$receipt.state -ne [string]$ledger.state -or
                [string]$receipt.input_sha256 -ne [string]$finalEvent.input_sha256 -or
                [string]$receipt.result_sha256 -ne [string]$finalEvent.result_sha256) {
                $evidenceErrors.Add('Worker result receipt does not match the terminal Ledger event.')
            }
            $resultPath = [IO.Path]::GetFullPath((Join-Path $context.job_path ([string]$receipt.result_path)))
            if (-not (Test-WorkerPathWithinRoot -RootPath $context.output_path -CandidatePath $resultPath) -or
                -not (Test-Path -LiteralPath $resultPath -PathType Leaf)) {
                throw 'Worker result receipt points outside the job output directory.'
            }
            Assert-WorkerPathAncestors -LiteralPath $resultPath
            Assert-WorkerNotReparsePoint -LiteralPath $resultPath
            $resultDocument = Read-WorkerJsonDocument -LiteralPath $resultPath
            $result = $resultDocument.document
            if ([string]$resultDocument.sha256 -ne [string]$finalEvent.result_sha256 -or
                -not (Test-WorkerVersionedJsonSchema `
                    -Document $result `
                    -CurrentSchemaPath $resultSchemaPath `
                    -LegacySchemaPath $legacyResultSchemaPath `
                    -LedgerVersion $finalLedgerVersion) -or
                [string]$result.job_id -ne [string]$input.job_id -or
                [string]$result.adapter_id -ne [string]$input.adapter.adapter_id -or
                [string]$result.capability -ne [string]$input.capability -or
                [string]$result.input_sha256 -ne [string]$finalEvent.input_sha256 -or
                [string]$result.status -ne [string]$ledger.state) {
                $evidenceErrors.Add('Worker result file is missing, outside output, or hash-mismatched.')
            }
            $ledgerEvidence = @($finalEvent.evidence)
            $receiptEvidence = @($receipt.evidence)
            $resultEvidence = @($result.evidence)
            if ($ledgerEvidence.Count -ne $receiptEvidence.Count -or
                $ledgerEvidence.Count -ne $resultEvidence.Count) {
                $evidenceErrors.Add('Worker receipt evidence count does not match the Ledger.')
            }
            else {
                for ($index = 0; $index -lt $ledgerEvidence.Count; $index++) {
                    $expected = $ledgerEvidence[$index]
                    $recorded = $receiptEvidence[$index]
                    $reported = $resultEvidence[$index]
                    $trustedContentMode = Get-WorkerTrustedEvidenceContentMode `
                        -Path ([string]$expected.path) `
                        -Kind ([string]$expected.kind)
                    $expectedContentMode = Get-WorkerEvidenceRecordContentMode -Record $expected
                    $recordedContentMode = Get-WorkerEvidenceRecordContentMode -Record $recorded
                    $reportedContentMode = Get-WorkerEvidenceRecordContentMode -Record $reported
                    if ([string]$recorded.path -ne [string]$expected.path -or
                        [string]$recorded.kind -ne [string]$expected.kind -or
                        $recordedContentMode -ne $expectedContentMode -or
                        [string]$recorded.sha256 -ne [string]$expected.sha256 -or
                        [string]$reported.path -ne [string]$expected.path -or
                        [string]$reported.kind -ne [string]$expected.kind -or
                        $reportedContentMode -ne $expectedContentMode -or
                        [string]$reported.sha256 -ne [string]$expected.sha256 -or
                        $expectedContentMode -ne $trustedContentMode) {
                        $evidenceErrors.Add("Worker receipt evidence $index does not match the Ledger.")
                        continue
                    }
                    $evidencePath = [IO.Path]::GetFullPath((Join-Path $context.job_path ([string]$expected.path)))
                    if (-not (Test-WorkerPathWithinRoot -RootPath $context.output_path -CandidatePath $evidencePath) -or
                        -not (Test-Path -LiteralPath $evidencePath -PathType Leaf)) {
                        $evidenceErrors.Add("Worker evidence $index is missing or outside output.")
                        continue
                    }
                    Assert-WorkerPathAncestors -LiteralPath $evidencePath
                    Assert-WorkerNotReparsePoint -LiteralPath $evidencePath
                    if ((Get-WorkerFileSha256 -LiteralPath $evidencePath) -ne [string]$expected.sha256) {
                        $evidenceErrors.Add("Worker evidence $index hash no longer matches.")
                    }
                    Assert-WorkerSafeEvidenceBytes `
                        -Bytes ([IO.File]::ReadAllBytes($evidencePath)) `
                        -RequireValidUtf8:($trustedContentMode -eq 'text_utf8') `
                        -Path ([string]$expected.path)
                }
            }
        }
        catch {
            $evidenceErrors.Add($_.Exception.Message)
        }
    }

    if ([string]$ledger.integrity -eq 'valid' -and
        [string]$ledger.state -ne 'prepared' -and
        $controlErrors.Count -eq 0 -and
        $evidenceErrors.Count -eq 0 -and
        [string]$job.state -ne [string]$ledger.state) {
        $job.state = [string]$ledger.state
        $job.updated_at = Get-WorkerNowText
        $job | Add-Member -NotePropertyName result_path -NotePropertyValue $resultPath -Force
        $job | Add-Member -NotePropertyName result_sha256 -NotePropertyValue ([string]$receipt.result_sha256) -Force
        $job | Add-Member -NotePropertyName receipt_path -NotePropertyValue $context.receipt_path -Force
        Write-WorkerJsonAtomic -InputObject $job -LiteralPath $context.job_record_path
        $snapshotRewritten = $true
    }

    $ledgerErrors = @($ledger.errors) + @($controlErrors)
    return [pscustomobject][ordered]@{
        job_id = Split-Path -Leaf $context.job_path
        job_path = $context.job_path
        state = [string]$ledger.state
        ledger_integrity = if ([string]$ledger.integrity -eq 'valid' -and $controlErrors.Count -eq 0) { 'valid' } else { 'broken' }
        ledger_errors = @($ledgerErrors)
        last_sequence = [int]$ledger.last_sequence
        ledger_head_sha256 = [string]$ledger.head_sha256
        input_sha256 = if ($null -ne $input) { Get-WorkerFileSha256 -LiteralPath $context.input_path } else { $null }
        evidence_integrity = if ([string]$ledger.state -eq 'prepared') {
            'not_applicable'
        }
        elseif ($evidenceErrors.Count -eq 0) {
            'valid'
        }
        else {
            'broken'
        }
        evidence_errors = @($evidenceErrors)
        receipt_path = if (Test-Path -LiteralPath $context.receipt_path -PathType Leaf) { $context.receipt_path } else { $null }
        snapshot_rewritten = $snapshotRewritten
    }
}

function Complete-AgentOSWorkerJobUnderLock {
    param(
        [Parameter(Mandatory)][string]$JobPath,
        [Parameter(Mandatory)][string]$ResultPath,
        [Parameter(Mandatory)][string]$WorkerRoot
    )

    $context = Get-WorkerJobContext -JobPath $JobPath -WorkerRoot $WorkerRoot
    $inspection = Get-AgentOSWorkerJobInspection -JobPath $context.job_path -WorkerRoot $context.worker_root
    if ([string]$inspection.ledger_integrity -ne 'valid' -or [string]$inspection.state -ne 'prepared') {
        throw "Agent OS Worker accepts results only for a trusted prepared job: state=$($inspection.state); $(@($inspection.ledger_errors) -join '; ')"
    }
    $job = Read-WorkerJson -LiteralPath $context.job_record_path
    $input = Read-WorkerJson -LiteralPath $context.input_path
    $preparedLedger = Get-WorkerTrustedLedger -Context $context
    $preparedEvent = @($preparedLedger.events)[0]
    $preparedRequestSha256 = if ($preparedEvent.PSObject.Properties['request_sha256'] -and
        -not [string]::IsNullOrWhiteSpace([string]$preparedEvent.request_sha256)) {
        [string]$preparedEvent.request_sha256
    }
    elseif ($input.PSObject.Properties['request_sha256'] -and
        -not [string]::IsNullOrWhiteSpace([string]$input.request_sha256)) {
        [string]$input.request_sha256
    }
    else {
        throw 'Agent OS Worker legacy prepared job lacks a request hash binding and cannot be upgraded safely.'
    }
    $fullResultPath = [IO.Path]::GetFullPath($ResultPath)
    if (-not (Test-WorkerPathWithinRoot -RootPath $context.output_path -CandidatePath $fullResultPath) -or
        -not (Test-Path -LiteralPath $fullResultPath -PathType Leaf)) {
        throw 'Agent OS Worker result must be a file inside the job output directory.'
    }
    Assert-WorkerPathAncestors -LiteralPath $fullResultPath
    Assert-WorkerNotReparsePoint -LiteralPath $fullResultPath
    $artifactLocks = [System.Collections.Generic.List[IDisposable]]::new()
    try {
    try {
        $resultLock = [IO.File]::Open(
            $fullResultPath,
            [IO.FileMode]::Open,
            [IO.FileAccess]::Read,
            [IO.FileShare]::Read
        )
        $artifactLocks.Add($resultLock)
    }
    catch {
        throw 'Agent OS Worker result file cannot be locked for stable acceptance.'
    }
    $resultDocument = Read-WorkerJsonDocument -LiteralPath $fullResultPath
    $result = $resultDocument.document
    if (-not (Test-WorkerJsonSchema -Document $result -SchemaPath $resultSchemaPath)) {
        throw 'Agent OS Worker result failed schema validation.'
    }
    if ([string]$result.job_id -ne [string]$input.job_id -or
        [string]$result.adapter_id -ne [string]$input.adapter.adapter_id -or
        [string]$result.capability -ne [string]$input.capability -or
        [string]$result.input_sha256 -ne [string]$inspection.input_sha256) {
        throw 'Agent OS Worker result does not bind to the hashed Worker input.'
    }
    Assert-WorkerSafeText -Text ([string]$result.summary)
    foreach ($errorText in @($result.errors)) {
        Assert-WorkerSafeText -Text ([string]$errorText)
    }
    if ([bool]$result.permissions_used.output_write -and [string]$input.permissions.output_write -ne 'job_output_only') {
        throw 'Agent OS Worker result reports unauthorized output writes.'
    }
    if ([bool]$result.permissions_used.network -and -not [bool]$input.permissions.network) {
        throw 'Agent OS Worker result reports unauthorized network use.'
    }
    foreach ($sideEffect in @($result.permissions_used.side_effects)) {
        if ([string]$sideEffect -notin @($input.permissions.side_effects | ForEach-Object { [string]$_ })) {
            throw "Agent OS Worker result reports an unauthorized side effect: $sideEffect"
        }
    }

    $evidenceRecords = [System.Collections.Generic.List[object]]::new()
    $seenEvidencePaths = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($evidence in @($result.evidence)) {
        $relativePath = ([string]$evidence.path).Replace('/', [IO.Path]::DirectorySeparatorChar)
        $evidencePath = [IO.Path]::GetFullPath((Join-Path $context.job_path $relativePath))
        $trustedContentMode = Get-WorkerTrustedEvidenceContentMode `
            -Path ([string]$evidence.path) `
            -Kind ([string]$evidence.kind)
        if ([string]$evidence.content_mode -ne $trustedContentMode) {
            throw "Agent OS Worker evidence does not match the trusted protocol content mode: $($evidence.path)"
        }
        if (-not $seenEvidencePaths.Add($evidencePath)) {
            throw 'Agent OS Worker result contains duplicate evidence paths.'
        }
        if (-not (Test-WorkerPathWithinRoot -RootPath $context.output_path -CandidatePath $evidencePath) -or
            -not (Test-Path -LiteralPath $evidencePath -PathType Leaf)) {
            throw 'Agent OS Worker evidence must be a file inside the job output directory.'
        }
        Assert-WorkerPathAncestors -LiteralPath $evidencePath
        Assert-WorkerNotReparsePoint -LiteralPath $evidencePath
        try {
            $evidenceLock = [IO.File]::Open(
                $evidencePath,
                [IO.FileMode]::Open,
                [IO.FileAccess]::Read,
                [IO.FileShare]::Read
            )
            $artifactLocks.Add($evidenceLock)
        }
        catch {
            throw "Agent OS Worker evidence cannot be locked for stable acceptance: $($evidence.path)"
        }
        $actualSha256 = Get-WorkerFileSha256 -LiteralPath $evidencePath
        if ($actualSha256 -ne [string]$evidence.sha256) {
            throw "Agent OS Worker evidence hash mismatch: $($evidence.path)"
        }
        $evidenceRecords.Add([pscustomobject][ordered]@{
            path = ([string]$evidence.path).Replace('\', '/')
            kind = [string]$evidence.kind
            content_mode = $trustedContentMode
            sha256 = $actualSha256
        })
        Assert-WorkerSafeEvidenceBytes `
            -Bytes ([IO.File]::ReadAllBytes($evidencePath)) `
            -RequireValidUtf8:($trustedContentMode -eq 'text_utf8') `
            -Path ([string]$evidence.path)
    }
    $resultSha256 = [string]$resultDocument.sha256
    $resultRelativePath = [IO.Path]::GetRelativePath($context.job_path, $fullResultPath).Replace('\', '/')
    $candidateReceipt = [ordered]@{
        schema_version = '0.1'
        job_id = [string]$input.job_id
        accepted_at = Get-WorkerNowText
        state = [string]$result.status
        input_sha256 = [string]$inspection.input_sha256
        result_path = $resultRelativePath
        result_sha256 = $resultSha256
        evidence = @($evidenceRecords)
    }
    if (-not (Test-WorkerJsonSchema -Document $candidateReceipt -SchemaPath $receiptSchemaPath)) {
        throw 'Agent OS Worker generated an invalid result receipt.'
    }
    if (Test-Path -LiteralPath $context.receipt_path) {
        try {
            Assert-WorkerNotReparsePoint -LiteralPath $context.receipt_path
            $receipt = Read-WorkerJson -LiteralPath $context.receipt_path
            if (-not (Test-WorkerJsonSchema -Document $receipt -SchemaPath $receiptSchemaPath) -or
                [string]$receipt.job_id -ne [string]$candidateReceipt.job_id -or
                [string]$receipt.state -ne [string]$candidateReceipt.state -or
                [string]$receipt.input_sha256 -ne [string]$candidateReceipt.input_sha256 -or
                [string]$receipt.result_path -ne [string]$candidateReceipt.result_path -or
                [string]$receipt.result_sha256 -ne [string]$candidateReceipt.result_sha256 -or
                @($receipt.evidence).Count -ne $evidenceRecords.Count) {
                throw 'receipt mismatch'
            }
            for ($index = 0; $index -lt $evidenceRecords.Count; $index++) {
                if ([string]$receipt.evidence[$index].path -ne [string]$evidenceRecords[$index].path -or
                    [string]$receipt.evidence[$index].kind -ne [string]$evidenceRecords[$index].kind -or
                    [string]$receipt.evidence[$index].content_mode -ne [string]$evidenceRecords[$index].content_mode -or
                    [string]$receipt.evidence[$index].sha256 -ne [string]$evidenceRecords[$index].sha256) {
                    throw 'receipt evidence mismatch'
                }
            }
        }
        catch {
            throw 'Agent OS Worker refuses a pre-existing result receipt that is not an exact recoverable commit.'
        }
    }
    else {
        $receipt = [pscustomobject]$candidateReceipt
        try {
            Write-WorkerJsonCreateNew -InputObject $receipt -LiteralPath $context.receipt_path
        }
        catch {
            throw 'Agent OS Worker refuses a pre-existing result receipt created during acceptance.'
        }
    }
    $receiptSha256 = Get-WorkerFileSha256 -LiteralPath $context.receipt_path
    $ledger = Get-WorkerTrustedLedger -Context $context
    $acceptedEvent = New-WorkerLedgerEvent `
        -Sequence 2 `
        -JobId ([string]$input.job_id) `
        -FromState prepared `
        -ToState ([string]$result.status) `
        -InputSha256 ([string]$inspection.input_sha256) `
        -ResultSha256 $resultSha256 `
        -ReceiptSha256 $receiptSha256 `
        -RequestSha256 $preparedRequestSha256 `
        -Evidence @($evidenceRecords) `
        -PreviousEventSha256 ([string]$ledger.head_sha256) `
        -EventName result_accepted
    Write-WorkerLedgerEvent -LedgerPath $context.ledger_path -Event $acceptedEvent

    $verified = Get-AgentOSWorkerJobInspection -JobPath $context.job_path -WorkerRoot $context.worker_root
    if ([string]$verified.ledger_integrity -ne 'valid' -or [string]$verified.evidence_integrity -ne 'valid') {
        throw 'Agent OS Worker result persistence failed integrity verification.'
    }
    return [pscustomobject][ordered]@{
        job_id = [string]$input.job_id
        state = [string]$result.status
        receipt_path = $context.receipt_path
        result_sha256 = $resultSha256
        evidence_count = $evidenceRecords.Count
        ledger_head_sha256 = [string]$verified.ledger_head_sha256
    }
    }
    finally {
        for ($index = $artifactLocks.Count - 1; $index -ge 0; $index--) {
            $artifactLocks[$index].Dispose()
        }
    }
}

function Complete-AgentOSWorkerJob {
    param(
        [Parameter(Mandatory)][string]$JobPath,
        [Parameter(Mandatory)][string]$ResultPath,
        [Parameter(Mandatory)][string]$WorkerRoot
    )

    $context = Get-WorkerJobContext -JobPath $JobPath -WorkerRoot $WorkerRoot
    try {
        $lockHandle = [IO.File]::Open(
            (Join-Path $context.job_path 'job.lock'),
            [IO.FileMode]::Open,
            [IO.FileAccess]::ReadWrite,
            [IO.FileShare]::None
        )
    }
    catch {
        throw 'Agent OS Worker job is already accepting a result or its lock is unavailable.'
    }
    try {
        return Complete-AgentOSWorkerJobUnderLock `
            -JobPath $context.job_path `
            -ResultPath $ResultPath `
            -WorkerRoot $context.worker_root
    }
    finally {
        $lockHandle.Dispose()
    }
}

function Invoke-AgentOSWorkerProtocol {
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
        [Parameter(Mandatory)][string]$WorkerRoot,
        [string]$JobPath,
        [string]$ResultPath
    )

    switch ($Action) {
        'Prepare' {
            foreach ($required in @(
                @{ name = 'RuntimeTaskPath'; value = $RuntimeTaskPath },
                @{ name = 'RuntimeRoot'; value = $RuntimeRoot },
                @{ name = 'AdapterManifestPath'; value = $AdapterManifestPath },
                @{ name = 'AdapterRoot'; value = $AdapterRoot },
                @{ name = 'RequestPath'; value = $RequestPath }
            )) {
                if ([string]::IsNullOrWhiteSpace([string]$required.value)) {
                    throw "Agent OS Worker Prepare requires $($required.name)."
                }
            }
            return Initialize-AgentOSWorkerJob `
                -RuntimeTaskPath $RuntimeTaskPath `
                -RuntimeRoot $RuntimeRoot `
                -AdapterManifestPath $AdapterManifestPath `
                -AdapterRoot $AdapterRoot `
                -RequestPath $RequestPath `
                -WorkerRoot $WorkerRoot
        }
        'Accept' {
            foreach ($required in @(
                @{ name = 'JobPath'; value = $JobPath },
                @{ name = 'ResultPath'; value = $ResultPath }
            )) {
                if ([string]::IsNullOrWhiteSpace([string]$required.value)) {
                    throw "Agent OS Worker Accept requires $($required.name)."
                }
            }
            return Complete-AgentOSWorkerJob `
                -JobPath $JobPath `
                -ResultPath $ResultPath `
                -WorkerRoot $WorkerRoot
        }
        'Inspect' {
            if ([string]::IsNullOrWhiteSpace($JobPath)) {
                throw 'Agent OS Worker Inspect requires JobPath.'
            }
            return Get-AgentOSWorkerJobInspection -JobPath $JobPath -WorkerRoot $WorkerRoot
        }
    }
}

Export-ModuleMember -Function 'Invoke-AgentOSWorkerProtocol'
