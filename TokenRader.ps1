[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if ([Threading.Thread]::CurrentThread.GetApartmentState() -ne [Threading.ApartmentState]::STA) {
    $arguments = @('-NoProfile', '-STA', '-File', ('"' + $PSCommandPath + '"'))
    $hostExecutable = if ($PSVersionTable.PSEdition -eq 'Core') { Join-Path $PSHOME 'pwsh.exe' } else { Join-Path $PSHOME 'powershell.exe' }
    Start-Process -FilePath $hostExecutable -ArgumentList $arguments -WindowStyle Hidden | Out-Null
    exit
}

Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase
Import-Module (Join-Path $PSScriptRoot 'TokenRader.Core.psm1') -Force
. (Join-Path $PSScriptRoot 'TokenRader.Explorer.UI.ps1')

$script:Paths = Get-TokenRaderPaths -ProjectRoot $PSScriptRoot
$script:Prices = Get-TokenRaderPrices -PricingPath $script:Paths.PricingPath -SubscriptionReference
$script:State = @{
    Refreshing = $false
    CurrentPriceUrl = ''
    AccountIdentity = ''
    LastSnapshot = $null
    ViewMode = 'session'
    UiState = 'Idle'
    MeasurementGeneration = [Int64]0
    RequestSequence = [Int64]0
    BaselineRequestId = [Int64]0
    EndCaptureRequestId = [Int64]0
    IntervalComputeRequestId = [Int64]0
    IsMeasuring = $false
    IntervalBaseline = $null
    IntervalResult = $null
    IntervalComputing = $false
    IntervalComputeStopping = $false
    IntervalActiveScanRateLimits = $false
    IntervalComputePending = $false
    IntervalComputePendingRequest = $null
    IntervalLastError = ''
    LastFailureInfo = ''
    IntervalFinalRetry = $null
    IntervalEnd = $null
    IntervalCache = $null
    BackgroundJobs = @{}
    CloseRequested = $false
    CloseDispatchPending = $false
    IndexReady = $false
    IndexCatalogAvailable = $false
    IndexSyncing = $false
    IndexSyncStopping = $false
    IndexSyncRequestId = [Int64]0
    HistoryBackfillRunning = $false
    HistoryBackfillStopping = $false
    HistoryBackfillRequestId = [Int64]0
    HistoryCoverage = $null
    UsageHistoryRefreshing = $false
    UsageHistoryStopping = $false
    UsageHistoryRequestId = [Int64]0
    UsageHistoryPending = $false
    UsageHistoryPendingRequest = $null
    ToolBackfillRunning = $false
    ToolBackfillRequestId = [Int64]0
    ToolBackfillCompleted = $false
    PendingMeasurementStart = $false
    RateLimits = $null
    RateLimitSnapshotCache = @{}
    QuotaEstimates = $null
    WeeklyReferenceEstimate = $null
    QuotaEstimateAccountIdentity = ''
    # When the locally known account tag changes, quota evidence before this
    # boundary belongs to the previous account and must not be calibrated into
    # the new account's estimate.  This is populated from the existing runtime
    # snapshot in Refresh-Application; it never reads auth data here.
    QuotaAccountEpochAt = $null
    QuotaDiagnostics = $null
    QuotaCalibrationMessage = '美元总额需通过一次使额度百分比上升的时间段测量进行反推。'
    Projects = @()
    ProjectCache = @{}
    ManualServiceTiers = @{}
    QuotaPlanSelection = ''
    FiveHourNotApplicable = $false
}

$script:WindowClosing = $false
$script:BackgroundPollTimer = $null

# Runs in a background runspace so interval computation never blocks the UI.
# The baseline and snapshot cache cross the runspace boundary through
# PowerShell serialization, which preserves DateTimeOffset, DateTime, Int64 and
# nested pscustomobject graphs (verified by tests/Run-Tests.ps1).
$script:IntervalComputeScript = {
    param(
        $Baseline,
        $Snapshots,
        $EndOffsets,
        $EndRevision,
        $EndedAt,
        [string]$PricingPath,
        [string]$ModulePath,
        [string]$SessionsRoot,
        [bool]$ScanRateLimits,
        [Threading.CancellationToken]$CancellationToken,
        [hashtable]$ProgressState,
        [hashtable]$ManualServiceTiers = @{},
        [string]$AccountIdentity = '',
        $QuotaNotBefore = $null,
        [string]$QuotaPlanSelection = ''
    )
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'
    Import-Module $ModulePath -Force
    try {
    $prices = Get-TokenRaderPrices -PricingPath $PricingPath -SubscriptionReference
    $prices | Add-Member -NotePropertyName ManualServiceTiers -NotePropertyValue $ManualServiceTiers -Force
    $prices | Add-Member -NotePropertyName QuotaPlanSelection -NotePropertyValue $QuotaPlanSelection -Force
    # This UI generation explicitly opts all dollar surfaces into the same
    # subscription reference. Older windows retain their original API basis.
    if ($null -ne $ProgressState) {
        $ProgressState.Stage = '同步增量日志'
        $ProgressState.LastProgressAt = [DateTimeOffset]::Now
    }
    # The indexed core path owns interval parsing, end-boundary snapshots and
    # rate-limit selection.  Deliberately do not fall back to the old full-log
    # path here; a missing indexed function is a worker error reported
    # asynchronously to the UI.
    $indexedCommand = Get-Command -Name Get-TokenRaderIndexedIntervalResult -ErrorAction Stop
    $indexedParameters = @{
        Baseline = $Baseline
        PricingDocument = $prices
        BaselineSnapshots = $Snapshots
        EndOffsets = $EndOffsets
    }
    if ($null -ne $EndRevision -and $indexedCommand.Parameters.ContainsKey('EndRevision')) { $indexedParameters.EndRevision = $EndRevision }
    if ($null -ne $EndedAt -and $indexedCommand.Parameters.ContainsKey('EndedAt')) { $indexedParameters.EndedAt = $EndedAt }
    if ($indexedCommand.Parameters.ContainsKey('ScanRateLimits')) { $indexedParameters.ScanRateLimits = $ScanRateLimits }
    if ($indexedCommand.Parameters.ContainsKey('SessionsRoot')) { $indexedParameters.SessionsRoot = $SessionsRoot }
    if ($indexedCommand.Parameters.ContainsKey('CancellationToken')) { $indexedParameters.CancellationToken = $CancellationToken }
    if ($indexedCommand.Parameters.ContainsKey('ProgressState')) { $indexedParameters.ProgressState = $ProgressState }
    # AccountIdentity and QuotaNotBefore are non-secret runtime boundaries.  The
    # core accepts them optionally so older modules remain usable during an
    # in-place upgrade; never perform a new account/auth lookup in this worker.
    if ($indexedCommand.Parameters.ContainsKey('AccountIdentity')) { $indexedParameters.AccountIdentity = $AccountIdentity }
    if ($indexedCommand.Parameters.ContainsKey('QuotaNotBefore') -and $null -ne $QuotaNotBefore) {
        $indexedParameters.QuotaNotBefore = $QuotaNotBefore
    }
    $result = & $indexedCommand.Name @indexedParameters
    $latest = if ($null -ne $result -and $null -ne $result.PSObject.Properties['EndRateLimits']) { $result.EndRateLimits }
              elseif ($null -ne $result -and $null -ne $result.PSObject.Properties['RateLimits']) { $result.RateLimits }
              else { $null }
    [pscustomobject]@{
        Result = $result
        LatestRateLimits = $latest
    }
    } finally { Close-TokenRaderIndex -KeepWatcher }
}

# Measurement setup/teardown runs in a dedicated worker and requires the
# indexed snapshot contract. No WPF object or UI state crosses this boundary.
$script:MeasurementBaselineScript = {
    param(
        [string]$SessionsRoot,
        [string]$PricingPath,
        [string]$ModulePath,
        [string]$AccountIdentity,
        [Threading.CancellationToken]$CancellationToken,
        [hashtable]$ProgressState
    )
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'
    Import-Module $ModulePath -Force
    try {
    $prices = Get-TokenRaderPrices -PricingPath $PricingPath -SubscriptionReference
    [void](Get-Command -Name CaptureMeasurementBaseline -ErrorAction Stop)
    $CancellationToken.ThrowIfCancellationRequested()
    if ($null -ne $ProgressState) {
        $ProgressState.Stage = '核对最近24小时已有进度'
        $ProgressState.LastProgressAt = [DateTimeOffset]::Now
    }
    # This preparation owns a fixed recent-history target. Older history is
    # still a separate manual task; do not run the all-history button loop.
    $preparedHistory = Complete-TokenRaderRecentHistory -SessionsRoot $SessionsRoot `
        -CancellationToken $CancellationToken -ProgressState $ProgressState
    $CancellationToken.ThrowIfCancellationRequested()
    if ($null -eq $preparedHistory -or $null -eq $preparedHistory.PSObject.Properties['Completed'] -or
        -not [bool]$preparedHistory.Completed) {
        throw '最近24小时日志尚未补齐；已提交批次保留，可重试，尚未开始计时。'
    }
    if ($null -ne $ProgressState) {
        $ProgressState.Stage = '读取冻结边界额度快照'
        $ProgressState.LastProgressAt = [DateTimeOffset]::Now
    }
    $baseline = CaptureMeasurementBaseline -SessionsRoot $SessionsRoot -PricingDocument $prices -AccountIdentity $AccountIdentity `
        -CancellationToken $CancellationToken -ProgressState $ProgressState -PreparedHistory $preparedHistory
    if ($null -eq $baseline) { throw '未能创建时间段测量基线。' }
    if ($null -eq $baseline.PSObject.Properties['StartOffsets']) {
        $offsets = @{}
        foreach ($entry in @($baseline.Files)) { $offsets[[string]$entry.FilePath] = [Int64]$entry.Length }
        Add-Member -InputObject $baseline -NotePropertyName StartOffsets -NotePropertyValue $offsets
    }
    if ($null -eq $baseline.PSObject.Properties['StartRateLimits']) {
        $startLimits = if ($null -ne $baseline.PSObject.Properties['RateLimits']) { $baseline.RateLimits } else { $null }
        Add-Member -InputObject $baseline -NotePropertyName StartRateLimits -NotePropertyValue $startLimits
    }
    if ($null -eq $baseline.PSObject.Properties['IndexRevision']) {
        Add-Member -InputObject $baseline -NotePropertyName IndexRevision -NotePropertyValue ''
    }
    return $baseline
    } finally { Close-TokenRaderIndex -KeepWatcher }
}

$script:MeasurementEndScript = {
    param(
        $Baseline,
        [string]$SessionsRoot,
        [string]$ModulePath,
        [Threading.CancellationToken]$CancellationToken
    )
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'
    Import-Module $ModulePath -Force
    try {
    [void](Get-Command -Name CaptureMeasurementEnd -ErrorAction Stop)
    $ending = CaptureMeasurementEnd -Baseline $Baseline -CancellationToken $CancellationToken
    if ($null -eq $ending) { throw '未能冻结时间段结束位置。' }
    if ($null -eq $ending.PSObject.Properties['EndOffsets']) { throw '结束快照缺少 EndOffsets。' }
    if ($null -eq $ending.PSObject.Properties['EndRevision']) {
        Add-Member -InputObject $ending -NotePropertyName EndRevision -NotePropertyValue ([DateTimeOffset]::Now)
    }
    return $ending
    } finally { Close-TokenRaderIndex -KeepWatcher }
}

$script:IndexSyncScript = {
    param(
        [string]$SessionsRoot,
        [string]$ModulePath,
        [bool]$FullReconcile,
        [bool]$Startup,
        [Threading.CancellationToken]$CancellationToken,
        [hashtable]$ProgressState
    )
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'
    Import-Module $ModulePath -Force
    try {
        if ($null -ne $ProgressState) {
            $ProgressState.Stage = '打开索引'
            $ProgressState.LastProgressAt = [DateTimeOffset]::Now
        }
        if ($Startup) {
            Initialize-TokenRaderIndexFromNow -SessionsRoot $SessionsRoot -ProgressState $ProgressState -CancellationToken $CancellationToken | Out-Null
        } else {
            Open-TokenRaderIndex -SessionsRoot $SessionsRoot | Out-Null
            Update-TokenRaderIndex -SessionsRoot $SessionsRoot -FullReconcile:$FullReconcile -ProgressState $ProgressState -CancellationToken $CancellationToken | Out-Null
        }
        $index = Get-TokenRaderIndex
        $coverage = Get-TokenRaderHistoryCoverage -Connection $index.Connection
        [pscustomobject]@{
            SchemaInitialized = $true
            IndexRevision = [Int64](GetIndexRevision -SessionsRoot $SessionsRoot)
            LatestRateLimits = Get-TokenRaderIndexedLatestRateLimits -SessionsRoot $SessionsRoot
            HistoryCoverage = $coverage
        }
    } finally {
        Close-TokenRaderIndex -KeepWatcher
    }
}

$script:HistoryBackfillScript = {
    param([string]$SessionsRoot, [string]$ModulePath,
        [Threading.CancellationToken]$CancellationToken, [hashtable]$ProgressState)
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'
    Import-Module $ModulePath -Force
    try {
        $totalProcessed = [Int64]0
        $retryBlocked = $true
        do {
            $CancellationToken.ThrowIfCancellationRequested()
            $batch = Invoke-TokenRaderHistoryBackfillBatch -SessionsRoot $SessionsRoot `
                -ProgressState $ProgressState -CancellationToken $CancellationToken `
                -MaxBytes 8388608 -MaxMilliseconds 2000 -RetryBlocked:$retryBlocked
            $retryBlocked = $false
            $totalProcessed += [Int64]$batch.ProcessedBytes
            $ProgressState.HistoryProcessedBytes = $totalProcessed
            $ProgressState.RemainingFiles = [Int64]$batch.RemainingFiles
            $ProgressState.RemainingBytes = [Int64]$batch.RemainingBytes
            $ProgressState.LastProgressAt = [DateTimeOffset]::Now
            # Unreadable/temporarily locked files can remain pending. Return
            # to a resumable paused UI rather than spinning an empty batch.
            $attemptedFiles = if ($null -ne $batch.PSObject.Properties['AttemptedFiles']) { [Int64]$batch.AttemptedFiles } else { [Int64]0 }
            $eligibleFiles = if ($null -ne $batch.PSObject.Properties['EligibleFiles']) { [Int64]$batch.EligibleFiles } else { [Int64]0 }
            if (-not [bool]$batch.Completed -and [Int64]$batch.ProcessedBytes -eq 0 -and
                ($attemptedFiles -eq 0 -or $eligibleFiles -eq 0)) { break }
        } while (-not [bool]$batch.Completed)
        $index = Get-TokenRaderIndex
        [pscustomobject]@{
            HistoryCoverage = Get-TokenRaderHistoryCoverage -Connection $index.Connection
            IndexRevision = [Int64]$batch.IndexRevision
            ProcessedBytes = $totalProcessed
            Completed = [bool]$batch.Completed
            RemainingFiles = [Int64]$batch.RemainingFiles
            BlockedFiles = if ($null -ne $batch.PSObject.Properties['BlockedFiles']) { [Int64]$batch.BlockedFiles } else { [Int64]0 }
        }
    } finally { Close-TokenRaderIndex -KeepWatcher }
}

$script:UsageHistoryScript = {
    param(
        [string]$SessionsRoot,
        [string]$PricingPath,
        [string]$ModulePath,
        [int]$DayOffset,
        [bool]$ForceRefresh,
        [bool]$PurgeExpired,
        [Threading.CancellationToken]$CancellationToken,
        [hashtable]$ProgressState
    )
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'
    Import-Module $ModulePath -Force
    try {
        $prices = Get-TokenRaderPrices -PricingPath $PricingPath -SubscriptionReference
        Get-TokenRaderUsageHistoryWindow `
            -SessionsRoot $SessionsRoot `
            -PricingDocument $prices `
            -DayOffset $DayOffset `
            -ForceRefresh:$ForceRefresh `
            -PurgeExpired:$PurgeExpired `
            -CancellationToken $CancellationToken `
            -ProgressState $ProgressState
    } finally {
        Close-TokenRaderIndex -KeepWatcher
    }
}

$script:ToolBackfillScript = {
    param(
        [string]$SessionsRoot,
        [string]$ModulePath,
        [Threading.CancellationToken]$CancellationToken,
        [hashtable]$ProgressState
    )
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'
    Import-Module $ModulePath -Force
    try {
        Invoke-TokenRaderToolBackfill `
            -SessionsRoot $SessionsRoot `
            -Days 7 `
            -CancellationToken $CancellationToken `
            -ProgressState $ProgressState
    } finally {
        Close-TokenRaderIndex -KeepWatcher
    }
}

[xml]$xaml = Get-Content -Raw -Encoding UTF8 -LiteralPath (Join-Path $PSScriptRoot 'MainWindow.xaml')
$reader = New-Object System.Xml.XmlNodeReader $xaml
$script:Window = [Windows.Markup.XamlReader]::Load($reader)

$controlNames = @(
    'AutoRefreshCheckBox', 'HistoryRangeComboBox', 'RefreshButton', 'RebuildIndexButton', 'PurgeOldIndexButton', 'AccountNameText', 'PlanText', 'AccountIdText', 'AccountHintText',
    'SessionCountText', 'OpenLogsButton', 'ProjectComboBox', 'ScopeComboBox', 'SessionListBox', 'SelectedSessionText', 'UpdatedText',
    'ScopeBadgeText', 'ModelMetricText', 'CachedMetricText', 'UncachedMetricText', 'OutputMetricText',
    'TotalMetricText', 'HitRateMetricText', 'HitRateProgress', 'UsdCostText', 'CostBreakdownText',
    'LongContextText', 'PricingVerifiedText', 'OpenPricingButton', 'InputPriceText', 'CachedPriceText',
    'OutputPriceText', 'FormulaText', 'PricingDataGrid', 'CaveatText', 'StatusText'
    'IntervalStatusText', 'IntervalTimeText', 'StartMeasureButton', 'StopMeasureButton', 'ViewIntervalButton', 'MeasurementPricingButton', 'ExplorerButton', 'QuotaPlanButton'
    'FiveHourUsageText', 'FiveHourProgress', 'FiveHourDollarText', 'FiveHourResetText',
    'WeeklyUsageText', 'WeeklyProgress', 'WeeklyDollarText', 'WeeklyResetText', 'QuotaEstimateHintText',
    'UsageHistoryRangeComboBox', 'UsageHistoryTokenText', 'UsageHistoryUsdText', 'UsageHistoryWindowText',
    'UsageHistoryModelText', 'UsageHistoryStatusText', 'UsageHistoryModelGrid',
    'BackfillToolUsageButton', 'ToolCallCountText', 'InputImageCountText', 'GeneratedImageCountText',
    'ComputerScreenshotCountText', 'ToolUsageGrid', 'ToolUsageStatusText', 'UnpricedUsageText'
    'HistoryBackfillButton', 'HistoryCoverageText', 'HistoryBackfillStatusText', 'UsageHistoryCoverageText'
)
foreach ($name in $controlNames) {
    Set-Variable -Name $name -Scope Script -Value $script:Window.FindName($name)
}

function Open-TokenRaderUrl {
    param([Parameter(Mandatory = $true)][string]$Url)
    if ([string]::IsNullOrWhiteSpace($Url)) { return }
    $startInfo = New-Object System.Diagnostics.ProcessStartInfo
    $startInfo.FileName = $Url
    $startInfo.UseShellExecute = $true
    [Diagnostics.Process]::Start($startInfo) | Out-Null
}

function Get-SelectedScope {
    $item = $script:ScopeComboBox.SelectedItem
    if ($null -ne $item -and $null -ne $item.Tag) {
        $tag = [string]$item.Tag
        if ($tag -eq 'call' -or $tag -eq 'project') { return $tag }
    }
    return 'task'
}

function Get-SelectedHistoryDays {
    $item = $script:HistoryRangeComboBox.SelectedItem
    if ($null -ne $item -and $null -ne $item.Tag) {
        $days = 0
        if ([int]::TryParse([string]$item.Tag, [ref]$days) -and $days -ge 0) { return $days }
    }
    return 1
}

function Get-SelectedUsageHistoryDayOffset {
    $item = $script:UsageHistoryRangeComboBox.SelectedItem
    if ($null -ne $item -and $null -ne $item.Tag) {
        $offset = 0
        if ([int]::TryParse([string]$item.Tag, [ref]$offset) -and $offset -ge 0 -and $offset -le 6) { return $offset }
    }
    return 0
}

function New-TokenRaderRequestId {
    $script:State.RequestSequence = [Int64]$script:State.RequestSequence + 1
    return [Int64]$script:State.RequestSequence
}

function ConvertTo-TokenRaderCopyableStatusText {
    param([AllowNull()][string]$Message)
    if ([string]::IsNullOrWhiteSpace($Message)) { return '' }
    $text = [string]$Message

    # Use the already-formatted UI/exception message only. Preserve useful
    # multiline exception causes, while omitting structured session-record
    # lines and any apparent body field if a lower layer includes one.
    $safeLines = New-Object System.Collections.Generic.List[string]
    $omittedBody = $false
    foreach ($line in [regex]::Split($text, '\r?\n')) {
        $recordMarker = [regex]::Match($line, '(?i)\{\s*"(?:type|payload|session_id|response_item|event_msg)"\s*:')
        if ($recordMarker.Success) {
            $prefix = $line.Substring(0, $recordMarker.Index).TrimEnd()
            if (-not [string]::IsNullOrWhiteSpace($prefix)) { [void]$safeLines.Add($prefix) }
            $omittedBody = $true
            continue
        }
        $bodyMarker = [regex]::Match($line, '(?i)"(?:text|content|output|input|prompt|transcript|tool_output)"\s*:')
        if ($bodyMarker.Success) {
            $prefix = $line.Substring(0, $bodyMarker.Index).TrimEnd()
            if ([string]::IsNullOrWhiteSpace($prefix)) { $prefix = '诊断信息' }
            [void]$safeLines.Add($prefix)
            $omittedBody = $true
            continue
        }
        [void]$safeLines.Add($line)
    }
    if ($omittedBody) { [void]$safeLines.Add('[日志正文片段已省略]') }
    $safeText = [string]::Join([Environment]::NewLine, $safeLines.ToArray()).Trim()
    if ([string]::IsNullOrWhiteSpace($safeText)) { return '失败详情包含日志记录内容，已省略。' }
    if ($safeText.Length -gt 8192) {
        return $safeText.Substring(0, 8192) + [Environment]::NewLine + '… [尾部已截断，原始日志正文不会被读取或复制。]'
    }
    return $safeText
}

function Set-TokenRaderLastFailureInfo {
    param([AllowNull()][string]$Message)
    $copyableMessage = ConvertTo-TokenRaderCopyableStatusText -Message $Message
    if ([string]::IsNullOrWhiteSpace($copyableMessage)) { return }
    # Keep the last user-visible failure in memory only. Ordinary status and
    # progress updates deliberately do not clear or replace this value.
    $script:State.LastFailureInfo = $copyableMessage
}

function Get-TokenRaderCopyableStatusInfo {
    param([AllowNull()][string]$CurrentStatus)
    $lines = New-Object System.Collections.Generic.List[string]
    $safeStatus = ConvertTo-TokenRaderCopyableStatusText -Message $CurrentStatus
    $lastFailure = ''
    if ($script:State.ContainsKey('LastFailureInfo')) {
        $lastFailure = ConvertTo-TokenRaderCopyableStatusText -Message ([string]$script:State.LastFailureInfo)
    }
    if (-not [string]::IsNullOrWhiteSpace($safeStatus)) { [void]$lines.Add('当前状态：' + $safeStatus) }
    if (-not [string]::IsNullOrWhiteSpace($lastFailure)) { [void]$lines.Add('最近失败：' + $lastFailure) }
    return ($lines -join [Environment]::NewLine)
}

function Copy-TokenRaderStatusAndFailureInfo {
    param([AllowNull()][string]$CurrentStatus)
    $copyText = Get-TokenRaderCopyableStatusInfo -CurrentStatus $CurrentStatus
    if ([string]::IsNullOrWhiteSpace($copyText)) { return $false }
    try {
        [System.Windows.Clipboard]::SetText($copyText)
        return $true
    } catch {
        try { $script:StatusText.Text = '复制失败：剪贴板暂不可用；请关闭其他剪贴板占用后重试。' } catch { }
        return $false
    }
}

function Initialize-TokenRaderStatusCopyMenus {
    $targets = @(
        $script:StatusText,
        $script:HistoryBackfillStatusText,
        $script:UsageHistoryStatusText,
        $script:ToolUsageStatusText
    )
    foreach ($target in $targets) {
        if ($null -eq $target) { continue }
        $contextMenu = New-Object Windows.Controls.ContextMenu
        $copyItem = New-Object Windows.Controls.MenuItem
        $copyItem.Header = '复制状态/失败信息'
        $copyItem.ToolTip = '手动点击后复制当前状态和最近失败信息；不会读取或复制原始日志正文。'
        $copyItem.Tag = $target
        $copyItem.Add_Click({
            param($sender, $eventArgs)
            $statusControl = $sender.Tag
            $currentStatus = if ($null -ne $statusControl) { [string]$statusControl.Text } else { '' }
            [void](Copy-TokenRaderStatusAndFailureInfo -CurrentStatus $currentStatus)
        })
        [void]$contextMenu.Items.Add($copyItem)
        $target.ContextMenu = $contextMenu
        $target.ToolTip = '右键可手动复制当前状态和最近失败信息。'
    }
}

function Set-TokenRaderUiState {
    param(
        [Parameter(Mandatory = $true)]
        [ValidateSet('Idle', 'Starting', 'Measuring', 'Stopping', 'ComputingFinal', 'Ready', 'Error', 'Closing')]
        [string]$NewState,
        [string]$StatusMessage = ''
    )

    if ($NewState -eq 'Error' -and -not [string]::IsNullOrWhiteSpace($StatusMessage)) {
        Set-TokenRaderLastFailureInfo -Message $StatusMessage
    }
    $script:State.UiState = $NewState
    $script:State.IsMeasuring = ($NewState -eq 'Measuring')
    $canOperate = $NewState -in @('Idle', 'Ready', 'Error')
    $canViewInterval = $NewState -in @('Measuring', 'Stopping', 'ComputingFinal', 'Ready')

    # All WPF state changes are made on the dispatcher thread.  Keeping this
    # transition in one helper prevents a late worker callback from partially
    # re-enabling controls during finalization.
    $indexReady = [bool]$script:State.IndexReady -and -not [bool]$script:State.IndexSyncing
    # “开始计算”始终可以触发准备流程。若索引仍在同步，测量会在
    # 同步完成后自动继续，而不是让按钮永久灰掉。
    $historyBusy = $script:State.ContainsKey('HistoryBackfillRunning') -and [bool]$script:State.HistoryBackfillRunning
    $boundaryBusy = @($script:State.BackgroundJobs.Values | Where-Object { [string]$_.Kind -in @('MeasurementBaseline', 'MeasurementEnd') }).Count -gt 0
    $script:StartMeasureButton.IsEnabled = ($canOperate -and -not $historyBusy -and -not $boundaryBusy -and
        -not [bool]$script:State.ToolBackfillRunning -and -not [bool]$script:State.UsageHistoryRefreshing)
    $script:StopMeasureButton.IsEnabled = ($NewState -in @('Starting', 'Measuring'))
    $script:StopMeasureButton.Content = if ($NewState -eq 'Starting') { '取消准备' } else { '结束计算' }
    $script:ViewIntervalButton.IsEnabled = ($canViewInterval -and $null -ne $script:State.IntervalBaseline)
    $script:MeasurementPricingButton.IsEnabled = ($NewState -in @('Measuring', 'Ready') -and $null -ne $script:State.IntervalBaseline)
    $script:RefreshButton.IsEnabled = ($canOperate -and -not $boundaryBusy -and -not [bool]$script:State.IndexSyncing -and -not $historyBusy)
    $script:RebuildIndexButton.IsEnabled = ($canOperate -and $indexReady -and -not $boundaryBusy -and -not $historyBusy -and -not [bool]$script:State.UsageHistoryRefreshing -and -not [bool]$script:State.ToolBackfillRunning)
    $script:PurgeOldIndexButton.IsEnabled = $script:RebuildIndexButton.IsEnabled
    $script:BackfillToolUsageButton.IsEnabled = ($canOperate -and $indexReady -and -not $boundaryBusy -and
        -not [bool]$script:State.ToolBackfillRunning -and -not [bool]$script:State.ToolBackfillCompleted -and
        -not [bool]$script:State.UsageHistoryRefreshing -and -not [bool]$script:State.IndexSyncing -and -not $historyBusy)
    Update-TokenRaderHistoryBackfillButton
    # 历史浏览范围不参与开始/结束时间段的计量边界，测量进行中也可切换。
    $script:HistoryRangeComboBox.IsEnabled = ($NewState -in @('Idle', 'Measuring', 'Ready', 'Error') -and -not $historyBusy)
    $script:UsageHistoryRangeComboBox.IsEnabled = ($NewState -in @('Idle', 'Measuring', 'Ready', 'Error') -and -not $historyBusy)
    $script:SessionListBox.IsEnabled = $canOperate
    $script:ProjectComboBox.IsEnabled = $canOperate
    $script:ScopeComboBox.IsEnabled = $canOperate

    switch ($NewState) {
        'Starting' {
            $script:IntervalStatusText.Text = '准备中'
            $script:IntervalStatusText.Foreground = [Windows.Media.Brushes]::Aquamarine
        }
        'Measuring' {
            $script:IntervalStatusText.Text = '计算中'
            $script:IntervalStatusText.Foreground = [Windows.Media.Brushes]::Aquamarine
        }
        'Stopping' {
            $script:IntervalStatusText.Text = '冻结中'
            $script:IntervalStatusText.Foreground = [Windows.Media.Brushes]::LightSkyBlue
        }
        'ComputingFinal' {
            $script:IntervalStatusText.Text = '结算中'
            $script:IntervalStatusText.Foreground = [Windows.Media.Brushes]::LightSkyBlue
        }
        'Ready' {
            $script:IntervalStatusText.Text = '已完成'
            $script:IntervalStatusText.Foreground = [Windows.Media.Brushes]::LightSkyBlue
        }
        'Error' {
            $script:IntervalStatusText.Text = '失败'
            $script:IntervalStatusText.Foreground = [Windows.Media.Brushes]::Salmon
        }
        'Closing' {
            $script:IntervalStatusText.Text = '正在关闭'
            $script:IntervalStatusText.Foreground = [Windows.Media.Brushes]::Gray
        }
    }
    if (-not [string]::IsNullOrWhiteSpace($StatusMessage)) { $script:StatusText.Text = $StatusMessage }
}

function Get-TokenRaderCallbackContextValue {
    param($Context, [Parameter(Mandatory = $true)][string]$Name, $Default = $null)
    if ($null -eq $Context) { return $Default }
    if ($Context -is [System.Collections.IDictionary]) {
        if ($Context.Contains($Name)) { return $Context[$Name] }
        return $Default
    }
    $property = $Context.PSObject.Properties[$Name]
    if ($null -ne $property) { return $property.Value }
    return $Default
}

function Get-TokenRaderBackgroundErrorMessage {
    param($Worker, $Exception)
    $messages = New-Object System.Collections.Generic.List[string]
    $pending = New-Object System.Collections.Generic.List[object]
    $seen = New-Object System.Collections.Generic.List[object]
    $sawLockTimeout = $false
    $sawAccessFailure = $false
    $sawLockContext = $false

    if ($null -ne $Worker) {
        try {
            foreach ($record in @($Worker.Streams.Error)) {
                if ($null -ne $record) { [void]$pending.Add($record) }
            }
        } catch {
            # A worker can already be disposed while its completion is being
            # reported. The exception passed by EndInvoke is still inspected.
        }
    }

    if ($null -ne $Exception) { [void]$pending.Add($Exception) }
    $pendingIndex = 0
    while ($pendingIndex -lt $pending.Count) {
        $current = $pending[$pendingIndex]
        $pendingIndex++
        if ($null -eq $current) { continue }

        $alreadySeen = $false
        foreach ($seenItem in $seen) {
            if ([object]::ReferenceEquals($seenItem, $current)) { $alreadySeen = $true; break }
        }
        if ($alreadySeen) { continue }
        [void]$seen.Add($current)

        if ($current -is [System.Management.Automation.ErrorRecord]) {
            $candidate = $null
            try {
                if ($null -ne $current.ErrorDetails -and
                    -not [string]::IsNullOrWhiteSpace([string]$current.ErrorDetails.Message)) {
                    $candidate = [string]$current.ErrorDetails.Message
                }
            } catch { }
            if (-not [string]::IsNullOrWhiteSpace($candidate)) {
                if ($candidate -match 'Timed out waiting for the Token Radar index lock') { $sawLockTimeout = $true }
                if ($candidate -match 'Access.{0,80}denied|Permission.{0,80}denied|拒绝访问|权限不足') { $sawAccessFailure = $true }
                if ($candidate -match 'Token Radar index lock|索引锁|\.lock\b') { $sawLockContext = $true }
                if ($candidate -notmatch 'EndInvoke' -and -not $messages.Contains($candidate)) { [void]$messages.Add($candidate) }
            }
            try {
                if ($null -ne $current.Exception) { [void]$pending.Add($current.Exception) }
            } catch { }
            continue
        }

        if ($current -is [System.Exception]) {
            $candidate = [string]$current.Message
            if ($current -is [System.TimeoutException] -and
                $candidate -match 'Timed out waiting for the Token Radar index lock') {
                $sawLockTimeout = $true
            }
            if ($current -is [System.UnauthorizedAccessException] -or
                $candidate -match 'Access.{0,80}denied|Permission.{0,80}denied|拒绝访问|权限不足') {
                $sawAccessFailure = $true
            }
            if ($candidate -match 'Token Radar index lock|索引锁|\.lock\b') { $sawLockContext = $true }
            if (-not [string]::IsNullOrWhiteSpace($candidate) -and
                $candidate -notmatch 'EndInvoke' -and -not $messages.Contains($candidate)) {
                [void]$messages.Add($candidate)
            }
            try {
                if ($null -ne $current.InnerException) { [void]$pending.Add($current.InnerException) }
            } catch { }
            # PowerShell RuntimeException can carry the originating ErrorRecord
            # separately from InnerException. Inspect it without assuming every
            # exception type exposes that property.
            try {
                $errorRecordProperty = $current.PSObject.Properties['ErrorRecord']
                if ($null -ne $errorRecordProperty -and
                    $errorRecordProperty.Value -is [System.Management.Automation.ErrorRecord]) {
                    [void]$pending.Add($errorRecordProperty.Value)
                }
            } catch { }
            continue
        }

        # Be tolerant of stream implementations that expose an ErrorRecord-like
        # object rather than the concrete PowerShell type.
        try {
            $recordProperty = $current.PSObject.Properties['ErrorRecord']
            if ($null -ne $recordProperty -and
                $recordProperty.Value -is [System.Management.Automation.ErrorRecord]) {
                [void]$pending.Add($recordProperty.Value)
            }
        } catch { }
    }

    if ($sawLockTimeout -and $sawAccessFailure) {
        return '等待 Token Radar 索引锁时权限被拒绝，无法访问锁文件。'
    }
    if ($sawLockContext -and $sawAccessFailure) {
        return '无法访问 Token Radar 索引锁文件：权限不足。'
    }
    if ($sawAccessFailure) {
        return '后台任务因权限不足，无法访问所需文件或目录。'
    }
    if ($sawLockTimeout) {
        return '等待 Token Radar 索引锁超时；可能有另一个后台任务或程序实例正在使用索引。'
    }
    if ($messages.Count -eq 0) { return '后台任务失败，但未返回详细错误。' }
    return ($messages -join '；')
}

function Reset-TokenRaderBackgroundFailureState {
    param([Parameter(Mandatory = $true)][string]$Message)
    Set-TokenRaderLastFailureInfo -Message $Message
    $script:State.MeasurementGeneration = [Int64]$script:State.MeasurementGeneration + 1L
    $script:State.IndexSyncing = $false
    $script:State.IndexSyncRequestId = 0L
    $script:State.BaselineRequestId = 0L
    $script:State.EndCaptureRequestId = 0L
    $script:State.IntervalComputeRequestId = 0L
    $script:State.IntervalComputing = $false
    $script:State.IntervalComputeStopping = $false
    $script:State.IntervalActiveScanRateLimits = $false
    $script:State.IntervalComputePending = $false
    $script:State.IntervalComputePendingRequest = $null
    $script:State.UsageHistoryRefreshing = $false
    $script:State.UsageHistoryStopping = $false
    $script:State.UsageHistoryRequestId = 0L
    $script:State.UsageHistoryPending = $false
    $script:State.UsageHistoryPendingRequest = $null
    $script:State.ToolBackfillRunning = $false
    $script:State.ToolBackfillRequestId = 0L
    $script:State.PendingMeasurementStart = $false
    $script:State.QuotaCalibrationMessage = $Message
    # A dispatcher/worker failure is transient with respect to a still-valid
    # quota cycle.  Keep same-cycle estimates when the current window and
    # account still match; Retain-... clears expired or account-mismatched
    # values, so failure handling never turns an old account into a new one.
    try {
        Retain-TokenRaderQuotaEstimatesForCurrentWindow `
            -RateLimits $(if ($script:State.ContainsKey('RateLimits')) { $script:State.RateLimits } else { $null }) `
            -AccountIdentity $(if ($script:State.ContainsKey('AccountIdentity')) { [string]$script:State.AccountIdentity } else { '' })
        try { Mark-TokenRaderQuotaEstimatesRetainedAfterFailure } catch { }
    } catch {
        $script:State.QuotaEstimates = $null
        $script:State.QuotaEstimateAccountIdentity = ''
        if ($script:State.ContainsKey('QuotaDiagnostics')) { $script:State.QuotaDiagnostics = $null }
    }
    try {
        Set-TokenRaderUiState -NewState 'Error' -StatusMessage $Message
    } catch {
        # State is already unlocked above. Preserve a retryable state even if
        # an individual WPF control failed while rendering the error.
        $script:State.UiState = 'Error'
        try { $script:StartMeasureButton.IsEnabled = $true } catch { }
        try { $script:StopMeasureButton.IsEnabled = $false } catch { }
    }
    try { Update-QuotaCards } catch { }
}

function Resolve-TokenRaderBackgroundCallbackFailure {
    param([Parameter(Mandatory = $true)]$Job, [Parameter(Mandatory = $true)][string]$Message)
    # Index/history failures belong to their own task, not the measurement.
    # Keep writer gates until the old worker really exits.
    if ([string]$Job.Kind -eq 'IndexSync') {
        try { Fail-TokenRaderIndexSyncJob $Message ([Int64]$Job.Generation) ([Int64]$Job.RequestId) 'IndexSync' $Job.CallbackContext } catch { }
        return
    }
    if ([string]$Job.Kind -eq 'HistoryBackfill') {
        try { Fail-TokenRaderHistoryBackfillJob $Message ([Int64]$Job.Generation) ([Int64]$Job.RequestId) 'HistoryBackfill' $Job.CallbackContext } catch { }
        return
    }
    if ([string]$Job.Kind -in @('MeasurementBaseline', 'MeasurementEnd')) {
        # Late boundary callbacks must pass the same generation/request guards
        # as ordinary failures, never reset a newer measurement globally.
        $handler = if ([string]$Job.Kind -eq 'MeasurementBaseline') {
            'Fail-TokenRaderMeasurementBaselineJob'
        } else { 'Fail-TokenRaderMeasurementEndJob' }
        try { & $handler $Message ([Int64]$Job.Generation) ([Int64]$Job.RequestId) ([string]$Job.Kind) $Job.CallbackContext } catch { }
        return
    }
    if ([string]$Job.Kind -ne 'UsageHistory') {
        Reset-TokenRaderBackgroundFailureState -Message $Message
        return
    }
    # The rolling-history card is auxiliary. Its callback cannot invalidate
    # the measurement generation, baseline, frozen end or quota evidence.
    if ($script:WindowClosing -or [Int64]$script:State.UsageHistoryRequestId -ne [Int64]$Job.RequestId) { return }
    $stopPending = $null -ne $Job.PSObject.Properties['CallbackContext'] -and
        [bool](Get-TokenRaderCallbackContextValue -Context $Job.CallbackContext -Name 'StopPending' -Default $false)
    $script:State.UsageHistoryPending = $false
    $script:State.UsageHistoryPendingRequest = $null
    $script:State.UsageHistoryStopping = $stopPending
    $script:State.UsageHistoryRefreshing = $stopPending
    if (-not $stopPending) { $script:State.UsageHistoryRequestId = 0L }
    $failureMessage = $Message + ' 主测量不受影响，可重新查询周期用量。'
    Set-TokenRaderLastFailureInfo -Message $failureMessage
    try { $script:UsageHistoryStatusText.Text = $failureMessage } catch { }
    try { Update-TokenRaderToolBackfillButton } catch { }
}

function Invoke-TokenRaderBackgroundHandler {
    param(
        [Parameter(Mandatory = $true)][string]$HandlerName,
        $Value,
        [Parameter(Mandatory = $true)]$Job
    )
    if ($script:State.ContainsKey('CloseRequested') -and [bool]$script:State.CloseRequested) { return }
    if ([string]::IsNullOrWhiteSpace($HandlerName)) { throw '后台任务缺少处理函数名称。' }
    & $HandlerName $Value ([Int64]$Job.Generation) ([Int64]$Job.RequestId) ([string]$Job.Kind) $Job.CallbackContext
}

function Request-TokenRaderBackgroundStop {
    param([Parameter(Mandatory = $true)]$Job)
    if ($null -ne $Job.StopAsyncResult) { return }
    $Job.CompletionDelivered = $true
    if ($Job.CallbackContext -is [System.Collections.IDictionary]) { $Job.CallbackContext['StopPending'] = $true }
    if ($null -ne $Job.CancellationSource) {
        try { $Job.CancellationSource.Cancel() } catch { }
    }
    try {
        # BeginStop is asynchronous: cancellation and timeout never block WPF.
        $Job.StopAsyncResult = $Job.PowerShell.BeginStop([System.AsyncCallback]$null, $null)
    } catch {
        # BeginStop failure is not proof that the worker has exited. Wait for
        # its invocation to finish before disposing or releasing the gate.
        $Job.StopViaInvoke = $true
        $Job.StopAsyncResult = $Job.AsyncResult
    }
}

function Start-TokenRaderBackgroundPoller {
    if ($script:WindowClosing) { return }

    if ($null -eq $script:BackgroundPollTimer) {
        $script:BackgroundPollTimer = New-Object Windows.Threading.DispatcherTimer
        $script:BackgroundPollTimer.Interval = [TimeSpan]::FromMilliseconds(50)
        $script:BackgroundPollTimer.Add_Tick({
            if ($script:WindowClosing) {
                $script:BackgroundPollTimer.Stop()
                return
            }

            $now = [DateTimeOffset]::Now
            foreach ($requestId in @($script:State.BackgroundJobs.Keys)) {
                if (-not $script:State.BackgroundJobs.ContainsKey($requestId)) { continue }
                $job = $script:State.BackgroundJobs[$requestId]

                if ($null -ne $job.StopAsyncResult) {
                    if ($job.StopAsyncResult.IsCompleted) {
                        try {
                            if ($null -ne $job.PSObject.Properties['StopViaInvoke'] -and [bool]$job.StopViaInvoke) {
                                $job.PowerShell.EndInvoke($job.StopAsyncResult) | Out-Null
                            } else { $job.PowerShell.EndStop($job.StopAsyncResult) }
                        } catch { }
                        try { $job.PowerShell.Dispose() } catch { }
                        try { if ($null -ne $job.CancellationSource) { $job.CancellationSource.Dispose() } } catch { }
                        [void]$script:State.BackgroundJobs.Remove($requestId)
                        if ($job.CallbackContext -is [System.Collections.IDictionary]) { $job.CallbackContext['StopPending'] = $false }
                        if (-not [string]::IsNullOrWhiteSpace([string]$job.StopCompletionHandler)) {
                            try {
                                Invoke-TokenRaderBackgroundHandler -HandlerName ([string]$job.StopCompletionHandler) -Value $null -Job $job
                            } catch {
                                Resolve-TokenRaderBackgroundCallbackFailure -Job $job -Message ('后台停止回调失败：' + $_.Exception.Message)
                            }
                        }
                    }
                    continue
                }

                if ($null -ne $job.AsyncResult -and $job.AsyncResult.IsCompleted) {
                    [void]$script:State.BackgroundJobs.Remove($requestId)
                    $payload = $null
                    $errorMessage = ''
                    try {
                        $output = @($job.PowerShell.EndInvoke($job.AsyncResult))
                        if ($output.Count -gt 0) { $payload = $output[0] }
                    } catch {
                        $errorMessage = Get-TokenRaderBackgroundErrorMessage -Worker $job.PowerShell -Exception $_.Exception
                    } finally {
                        try { $job.PowerShell.Dispose() } catch { }
                        try { if ($null -ne $job.CancellationSource) { $job.CancellationSource.Dispose() } } catch { }
                    }

                    if (-not [bool]$job.CompletionDelivered) {
                        $job.CompletionDelivered = $true
                        try {
                            if ([string]::IsNullOrWhiteSpace($errorMessage)) {
                                Invoke-TokenRaderBackgroundHandler -HandlerName ([string]$job.CompletionHandler) -Value $payload -Job $job
                            } else {
                                Invoke-TokenRaderBackgroundHandler -HandlerName ([string]$job.FailureHandler) -Value $errorMessage -Job $job
                            }
                        } catch {
                            Resolve-TokenRaderBackgroundCallbackFailure -Job $job -Message ('后台任务回调失败：' + $_.Exception.Message)
                        }
                    }
                    continue
                }

                $elapsed = $now - [DateTimeOffset]$job.StartedAt
                if ([string]$job.Kind -eq 'MeasurementBaseline' -and
                    [Int64]$script:State.MeasurementGeneration -eq [Int64]$job.Generation -and
                    [Int64]$script:State.BaselineRequestId -eq [Int64]$job.RequestId -and
                    [string]$script:State.UiState -eq 'Starting' -and
                    ($now - [DateTimeOffset]$job.LastProgressUiAt).TotalMilliseconds -ge 500) {
                    $job.LastProgressUiAt = $now
                    $stage = [string](Get-TokenRaderCallbackContextValue -Context $job.ProgressState -Name 'Stage' -Default '核对最近24小时已有进度')
                    if ($stage -in @('HistoryBackfill', 'RecentHistoryBackfill')) { $stage = '分批补齐最近24小时日志' }
                    if ($stage -eq 'FastStart') { $stage = '核对最近24小时已有进度' }
                    $processedBytes = [Int64](Get-TokenRaderCallbackContextValue -Context $job.ProgressState -Name 'HistoryProcessedBytes' -Default 0L)
                    $remainingFiles = [Int64](Get-TokenRaderCallbackContextValue -Context $job.ProgressState -Name 'RemainingFiles' -Default 0L)
                    $remainingBytes = [Int64](Get-TokenRaderCallbackContextValue -Context $job.ProgressState -Name 'RemainingBytes' -Default 0L)
                    $script:StatusText.Text = ('准备中：{0} · 已处理 {1:N1} MB · 剩余 {2:N0} 个文件 / {3:N1} MB · {4:0} 秒 · 尚未开始计时，可取消' -f
                        $stage, ($processedBytes / 1MB), $remainingFiles, ($remainingBytes / 1MB), $elapsed.TotalSeconds)
                }
                if ([string]$job.Kind -eq 'IndexSync' -and $null -ne $job.ProgressState -and
                    ($now - [DateTimeOffset]$job.LastProgressUiAt).TotalMilliseconds -ge 500) {
                    $job.LastProgressUiAt = $now
                    $stage = [string](Get-TokenRaderCallbackContextValue -Context $job.ProgressState -Name 'Stage' -Default '准备索引')
                    $processed = [int](Get-TokenRaderCallbackContextValue -Context $job.ProgressState -Name 'ProcessedFiles' -Default 0)
                    $total = [int](Get-TokenRaderCallbackContextValue -Context $job.ProgressState -Name 'TotalFiles' -Default 0)
                    $countText = if ($total -gt 0) { '，{0}/{1} 个文件' -f $processed, $total } else { '' }
                    $prefix = if ([bool](Get-TokenRaderCallbackContextValue -Context $job.CallbackContext -Name 'Startup' -Default $false)) { '快速启动登记' } else { '索引同步' }
                    $script:StatusText.Text = ('{0}：{1}{2}，已用 {3:0.0} 秒…' -f $prefix, $stage, $countText, $elapsed.TotalSeconds)
                }
                if ([string]$job.Kind -eq 'IntervalCompute' -and
                    [Int64]$script:State.IntervalComputeRequestId -eq [Int64]$job.RequestId -and
                    ($now - [DateTimeOffset]$job.LastProgressUiAt).TotalMilliseconds -ge 1000) {
                    $job.LastProgressUiAt = $now
                    $isFinalCompute = [bool](Get-TokenRaderCallbackContextValue -Context $job.CallbackContext -Name 'Final' -Default $false)
                    $stage = [string](Get-TokenRaderCallbackContextValue -Context $job.ProgressState -Name 'Stage' -Default '计算时间段消耗')
                    $processedRows = [Int64](Get-TokenRaderCallbackContextValue -Context $job.ProgressState -Name 'ProcessedRows' -Default 0L)
                    $slow = ([int]$job.SoftWarningSeconds -gt 0 -and $elapsed.TotalSeconds -ge [int]$job.SoftWarningSeconds)
                    $detail = if ($processedRows -gt 0) { '，已处理 {0:N0} 条记录' -f $processedRows } else { '' }
                    $script:StatusText.Text = if ($isFinalCompute) {
                        '正在后台结算冻结时间段：{0}{1}，计算用时 {2:0} 秒{3}' -f $stage, $detail, $elapsed.TotalSeconds, $(if ($slow) { '（数据量较大）' } else { '' })
                    } elseif ($null -ne $script:State.IntervalResult) {
                        '正在后台更新：{0}{1}；当前保留上一次结果，计算用时 {2:0} 秒{3}' -f $stage, $detail, $elapsed.TotalSeconds, $(if ($slow) { '（数据量较大）' } else { '' })
                    } else {
                        '正在后台计算：{0}{1}，计算用时 {2:0} 秒{3}' -f $stage, $detail, $elapsed.TotalSeconds, $(if ($slow) { '（数据量较大）' } else { '' })
                    }
                }
                if ([string]$job.Kind -eq 'UsageHistory' -and
                    [Int64]$script:State.UsageHistoryRequestId -eq [Int64]$job.RequestId -and
                    ($now - [DateTimeOffset]$job.LastProgressUiAt).TotalMilliseconds -ge 1000) {
                    $job.LastProgressUiAt = $now
                    $stage = [string](Get-TokenRaderCallbackContextValue -Context $job.ProgressState -Name 'Stage' -Default '读取24小时磁盘用量')
                    $processedRows = [Int64](Get-TokenRaderCallbackContextValue -Context $job.ProgressState -Name 'ProcessedRows' -Default 0L)
                    $detail = if ($processedRows -gt 0) { ' · {0:N0} 条记录' -f $processedRows } else { '' }
                    $script:UsageHistoryStatusText.Text = ('{0}{1} · {2:0} 秒' -f $stage, $detail, $elapsed.TotalSeconds)
                }
                if ([string]$job.Kind -eq 'ToolBackfill' -and
                    [Int64]$script:State.ToolBackfillRequestId -eq [Int64]$job.RequestId -and
                    ($now - [DateTimeOffset]$job.LastProgressUiAt).TotalMilliseconds -ge 500) {
                    $job.LastProgressUiAt = $now
                    $stage = [string](Get-TokenRaderCallbackContextValue -Context $job.ProgressState -Name 'Stage' -Default '回填工具元数据')
                    $processed = [int](Get-TokenRaderCallbackContextValue -Context $job.ProgressState -Name 'ProcessedFiles' -Default 0)
                    $total = [int](Get-TokenRaderCallbackContextValue -Context $job.ProgressState -Name 'TotalFiles' -Default 0)
                    $detected = [Int64](Get-TokenRaderCallbackContextValue -Context $job.ProgressState -Name 'DetectedRecords' -Default 0L)
                    $script:ToolUsageStatusText.Text = ('{0} · {1}/{2} 个文件 · {3:N0} 条元数据 · {4:0} 秒' -f
                        $stage, $processed, $total, $detected, $elapsed.TotalSeconds)
                }
                if ([string]$job.Kind -eq 'HistoryBackfill' -and
                    [Int64]$script:State.HistoryBackfillRequestId -eq [Int64]$job.RequestId -and
                    ($now - [DateTimeOffset]$job.LastProgressUiAt).TotalMilliseconds -ge 500) {
                    $job.LastProgressUiAt = $now
                    $remainingFiles = [Int64](Get-TokenRaderCallbackContextValue -Context $job.ProgressState -Name 'RemainingFiles' -Default 0L)
                    $remainingBytes = [Int64](Get-TokenRaderCallbackContextValue -Context $job.ProgressState -Name 'RemainingBytes' -Default 0L)
                    $stage = [string](Get-TokenRaderCallbackContextValue -Context $job.ProgressState -Name 'Stage' -Default '分批补齐历史')
                    $script:HistoryBackfillStatusText.Text = ('{0} · 剩余 {1:N0} 个文件 / {2:N1} MB · 可取消后继续' -f
                        $stage, $remainingFiles, ($remainingBytes / 1MB))
                }

                $totalTimedOut = ([int]$job.TimeoutSeconds -gt 0 -and $elapsed.TotalSeconds -ge [int]$job.TimeoutSeconds)
                $lastProgressAt = [DateTimeOffset]$job.StartedAt
                if ($null -ne $job.ProgressState) {
                    try { $lastProgressAt = [DateTimeOffset](Get-TokenRaderCallbackContextValue -Context $job.ProgressState -Name 'LastProgressAt' -Default $job.StartedAt) } catch { }
                }
                $stalled = ([int]$job.StallTimeoutSeconds -gt 0 -and ($now - $lastProgressAt).TotalSeconds -ge [int]$job.StallTimeoutSeconds)
                if (($totalTimedOut -or $stalled) -and -not [bool]$job.CompletionDelivered) {
                    $job.CompletionDelivered = $true
                    if ($job.CallbackContext -is [System.Collections.IDictionary]) { $job.CallbackContext['StopPending'] = $true }
                    $timeoutMessage = if ($stalled) {
                        '后台任务长时间没有进度，正在停止；旧线程退出后可重试。'
                    } else { '后台任务超过限定时间，正在停止；旧线程退出后可重试。' }
                    try {
                        Invoke-TokenRaderBackgroundHandler -HandlerName ([string]$job.FailureHandler) -Value $timeoutMessage -Job $job
                    } catch {
                        Resolve-TokenRaderBackgroundCallbackFailure -Job $job -Message ('后台任务超时处理失败：' + $_.Exception.Message)
                    }
                    Request-TokenRaderBackgroundStop -Job $job
                }
            }

            if ($script:State.BackgroundJobs.Count -eq 0) {
                $script:BackgroundPollTimer.Stop()
                if ($script:State.ContainsKey('CloseRequested') -and [bool]$script:State.CloseRequested) {
                    Try-TokenRaderFinishWindowClose
                }
            }
        })
    }

    if (-not $script:BackgroundPollTimer.IsEnabled) { $script:BackgroundPollTimer.Start() }
}

function Start-TokenRaderBackgroundJob {
    param(
        [Parameter(Mandatory = $true)][scriptblock]$ScriptBlock,
        [hashtable]$Parameters = @{},
        [Parameter(Mandatory = $true)][string]$Kind,
        [Int64]$Generation = 0,
        [Parameter(Mandatory = $true)][Int64]$RequestId,
        [Parameter(Mandatory = $true)][string]$CompletionHandler,
        [Parameter(Mandatory = $true)][string]$FailureHandler,
        $CallbackContext = $null,
        [int]$TimeoutSeconds = 0,
        [int]$SoftWarningSeconds = 0,
        [int]$StallTimeoutSeconds = 0,
        [hashtable]$ProgressState = $null,
        [Threading.CancellationTokenSource]$CancellationSource = $null,
        [string]$StopCompletionHandler = ''
    )

    if ($script:WindowClosing -or ($script:State.ContainsKey('CloseRequested') -and [bool]$script:State.CloseRequested)) { return $false }
    $worker = [PowerShell]::Create()
    try {
        [void]$worker.AddScript($ScriptBlock.ToString())
        foreach ($key in @($Parameters.Keys)) { [void]$worker.AddParameter([string]$key, $Parameters[$key]) }
        $asyncResult = $worker.BeginInvoke()
        $startedAt = [DateTimeOffset]::Now
        $script:State.BackgroundJobs[$RequestId] = [pscustomobject]@{
            Kind = $Kind
            Generation = $Generation
            RequestId = $RequestId
            PowerShell = $worker
            AsyncResult = $asyncResult
            CompletionHandler = $CompletionHandler
            FailureHandler = $FailureHandler
            CallbackContext = $CallbackContext
            StartedAt = $startedAt
            TimeoutSeconds = $TimeoutSeconds
            SoftWarningSeconds = $SoftWarningSeconds
            StallTimeoutSeconds = $StallTimeoutSeconds
            ProgressState = $ProgressState
            CancellationSource = $CancellationSource
            StopCompletionHandler = $StopCompletionHandler
            CompletionDelivered = $false
            StopAsyncResult = $null
            StopViaInvoke = $false
            LastProgressUiAt = $startedAt
        }
        Start-TokenRaderBackgroundPoller
        return $true
    } catch {
        try { $worker.Dispose() } catch { }
        try { if ($null -ne $CancellationSource) { $CancellationSource.Dispose() } } catch { }
        if ($script:State.BackgroundJobs.ContainsKey($RequestId)) { [void]$script:State.BackgroundJobs.Remove($RequestId) }
        $failedJob = [pscustomobject]@{
            Generation = $Generation; RequestId = $RequestId; Kind = $Kind; CallbackContext = $CallbackContext
        }
        try {
            Invoke-TokenRaderBackgroundHandler -HandlerName $FailureHandler -Value $_.Exception.Message -Job $failedJob
        } catch {
            Resolve-TokenRaderBackgroundCallbackFailure -Job $failedJob -Message ('后台任务启动失败：' + $_.Exception.Message)
        }
        return $false
    }
}

function Stop-TokenRaderBackgroundJobs {
    if ($null -ne $script:BackgroundPollTimer) {
        $script:BackgroundPollTimer.Stop()
    }
    foreach ($job in @($script:State.BackgroundJobs.Values)) {
        try { if ($null -ne $job.CancellationSource) { $job.CancellationSource.Cancel() } } catch { }
        try { $job.PowerShell.Stop() } catch { }
        try { $job.PowerShell.Dispose() } catch { }
        try { if ($null -ne $job.CancellationSource) { $job.CancellationSource.Dispose() } } catch { }
    }
    $script:State.BackgroundJobs.Clear()
}

function Complete-TokenRaderMeasurementBaselineJob {
    param($Baseline, [Int64]$Generation, [Int64]$RequestId, [string]$Kind, $Context)
    Complete-TokenRaderMeasurementBaseline -Baseline $Baseline -Generation $Generation -RequestId $RequestId
}

function Fail-TokenRaderMeasurementBaselineJob {
    param($ErrorMessage, [Int64]$Generation, [Int64]$RequestId, [string]$Kind, $Context)
    Fail-TokenRaderMeasurementRequest -Generation $Generation -RequestId $RequestId -Final $false `
        -Message ('开始计算准备失败：' + [string]$ErrorMessage)
}

function Complete-TokenRaderMeasurementEndJob {
    param($Ending, [Int64]$Generation, [Int64]$RequestId, [string]$Kind, $Context)
    Complete-TokenRaderMeasurementEnd -Ending $Ending -Generation $Generation -RequestId $RequestId
}

function Fail-TokenRaderMeasurementEndJob {
    param($ErrorMessage, [Int64]$Generation, [Int64]$RequestId, [string]$Kind, $Context)
    Fail-TokenRaderMeasurementRequest -Generation $Generation -RequestId $RequestId -Final $true `
        -Message ('结束计算冻结失败：' + [string]$ErrorMessage)
}

function Complete-TokenRaderIndexSyncJob {
    param($Payload, [Int64]$Generation, [Int64]$RequestId, [string]$Kind, $Context)
    if ($script:WindowClosing -or [Int64]$script:State.IndexSyncRequestId -ne $RequestId) { return }
    $startup = [bool](Get-TokenRaderCallbackContextValue -Context $Context -Name 'Startup' -Default $false)
    $displayFailures = New-Object System.Collections.Generic.List[string]
    $script:State.IndexSyncing = $false
    $script:State.IndexSyncStopping = $false
    if ($null -ne $Payload -and $null -ne $Payload.PSObject.Properties['HistoryCoverage']) {
        try { Set-TokenRaderHistoryCoverage -Coverage $Payload.HistoryCoverage }
        catch { [void]$displayFailures.Add('历史覆盖显示失败：' + $_.Exception.Message) }
    }
    if ($script:WindowClosing -or [Int64]$script:State.IndexSyncRequestId -ne $RequestId) { return }
    # The worker has already created/migrated the schema. A UI connection must
    # not reacquire its writer lock while another background task is running.
    if ($null -ne $Payload -and $null -ne $Payload.PSObject.Properties['SchemaInitialized'] -and [bool]$Payload.SchemaInitialized) {
        Open-TokenRaderIndex -SessionsRoot $script:Paths.SessionsRoot -SchemaReady | Out-Null
    }
    $script:State.IndexReady = $true
    $script:State.IndexCatalogAvailable = $true
    $script:State.ProjectCache = @{}
    $script:State.RateLimitSnapshotCache = @{}
    try { Update-TokenRaderToolBackfillButton }
    catch { [void]$displayFailures.Add('工具按钮显示失败：' + $_.Exception.Message) }
    if ($script:WindowClosing -or [Int64]$script:State.IndexSyncRequestId -ne $RequestId) { return }
    if ($null -ne $Payload -and $null -ne $Payload.PSObject.Properties['LatestRateLimits']) {
        try { Merge-LatestRateLimits -Candidate $Payload.LatestRateLimits }
        catch { [void]$displayFailures.Add('额度快照合并失败：' + $_.Exception.Message) }
    }
    if ($script:WindowClosing -or [Int64]$script:State.IndexSyncRequestId -ne $RequestId) { return }
    if ([bool]$script:State.PendingMeasurementStart -and [string]$script:State.UiState -eq 'Starting' -and
        [Int64]$script:State.BaselineRequestId -gt 0) {
        $baselineRequestId = [Int64]$script:State.BaselineRequestId
        $baselineGeneration = [Int64]$script:State.MeasurementGeneration
        try { Set-TokenRaderUiState -NewState 'Starting' -StatusMessage '核对最近24小时已有进度，仅补齐缺少内容；完成后开始计时，可取消…' }
        catch { [void]$displayFailures.Add('准备状态显示失败：' + $_.Exception.Message) }
        if ($script:WindowClosing -or [Int64]$script:State.IndexSyncRequestId -ne $RequestId -or
            [Int64]$script:State.BaselineRequestId -ne $baselineRequestId -or
            [Int64]$script:State.MeasurementGeneration -ne $baselineGeneration) { return }
        # Keep both request identities until launch returns. A real index-open
        # or launch exception must still reach its guarded failure callback.
        Start-TokenRaderMeasurementBaselineAsync `
            -Generation $baselineGeneration -RequestId $baselineRequestId
        if ($script:WindowClosing -or [Int64]$script:State.IndexSyncRequestId -ne $RequestId -or
            [Int64]$script:State.MeasurementGeneration -ne $baselineGeneration) { return }
        # BeginInvoke failures are handled synchronously by the baseline
        # helper. Do not overwrite its real error with auxiliary diagnostics.
        if ([string]$script:State.UiState -eq 'Error' -and [Int64]$script:State.BaselineRequestId -eq 0) {
            $script:State.IndexSyncRequestId = 0L
            return
        }
        if ([Int64]$script:State.BaselineRequestId -ne $baselineRequestId -or
            [Int64]$script:State.MeasurementGeneration -ne $baselineGeneration) { return }
        $script:State.PendingMeasurementStart = $false
    } else {
        try { Refresh-Application }
        catch { [void]$displayFailures.Add('索引结果显示失败：' + $_.Exception.Message) }
        if ($script:WindowClosing -or [Int64]$script:State.IndexSyncRequestId -ne $RequestId) { return }
        try {
            Set-TokenRaderUiState -NewState ([string]$script:State.UiState) -StatusMessage $(if ($startup) {
                '后台索引准备完成，可以开始计算。'
            } else { '新增或修改日志已更新。' })
        } catch { [void]$displayFailures.Add('索引状态显示失败：' + $_.Exception.Message) }
        if ($script:WindowClosing -or [Int64]$script:State.IndexSyncRequestId -ne $RequestId) { return }
        Start-TokenRaderUsageHistoryRefresh
    }
    if ($script:WindowClosing -or [Int64]$script:State.IndexSyncRequestId -ne $RequestId) { return }
    $script:State.IndexSyncRequestId = 0L
    if ($displayFailures.Count -gt 0) {
        $message = ($displayFailures -join '；') + ' 后台索引已完成，准备任务或现有测量不受影响，可重试显示。'
        try { Set-TokenRaderLastFailureInfo -Message $message } catch { }
        try { $script:StatusText.Text = $message } catch { }
    }
}

function Fail-TokenRaderIndexSyncJob {
    param($ErrorMessage, [Int64]$Generation, [Int64]$RequestId, [string]$Kind, $Context)
    if ($script:WindowClosing -or [Int64]$script:State.IndexSyncRequestId -ne $RequestId) { return }
    $measurementGeneration = [Int64]$script:State.MeasurementGeneration
    $coldStart = [bool](Get-TokenRaderCallbackContextValue -Context $Context -Name 'ColdStart' -Default $false)
    $stopPending = [bool](Get-TokenRaderCallbackContextValue -Context $Context -Name 'StopPending' -Default $false)
    $script:State.IndexSyncStopping = $stopPending
    $script:State.IndexSyncing = $stopPending
    if ($coldStart) { $script:State.IndexReady = $false }
    if ([bool]$script:State.PendingMeasurementStart) {
        $script:State.PendingMeasurementStart = $false
        $script:State.BaselineRequestId = 0L
    }
    $script:State.QuotaCalibrationMessage = [string]$ErrorMessage
    $nextState = if ([string]$script:State.UiState -in @('Measuring','Stopping','ComputingFinal','Ready')) {
        [string]$script:State.UiState
    } else { 'Error' }
    # Restore the owned task before drawing quota/status controls. Rendering
    # must not leave Starting after the worker has actually failed or stopped.
    $script:State.UiState = $nextState
    $script:State.IsMeasuring = ($nextState -eq 'Measuring')
    if (-not $stopPending) { $script:State.IndexSyncRequestId = 0L }
    $ownedRequestId = if ($stopPending) { $RequestId } else { 0L }
    $displayFailures = New-Object System.Collections.Generic.List[string]
    # Index availability does not invalidate already priced, frozen evidence.
    # Reuse it only after the normal account/cycle validation.
    try { Retain-TokenRaderQuotaEstimatesForCurrentWindow }
    catch { [void]$displayFailures.Add('额度结果保留失败：' + $_.Exception.Message) }
    if ($script:WindowClosing -or [Int64]$script:State.IndexSyncRequestId -ne $ownedRequestId -or
        [Int64]$script:State.MeasurementGeneration -ne $measurementGeneration) { return }
    try { Mark-TokenRaderQuotaEstimatesRetainedAfterFailure }
    catch { [void]$displayFailures.Add('额度诊断显示失败：' + $_.Exception.Message) }
    if ($script:WindowClosing -or [Int64]$script:State.IndexSyncRequestId -ne $ownedRequestId -or
        [Int64]$script:State.MeasurementGeneration -ne $measurementGeneration) { return }
    $statusMessage = '后台索引同步失败：' + [string]$ErrorMessage + $(if ($stopPending) { ' 正在停止，退出前不能重新同步。' } else { '' })
    try { Set-TokenRaderUiState -NewState $nextState -StatusMessage $statusMessage }
    catch { [void]$displayFailures.Add('索引失败状态显示失败：' + $_.Exception.Message) }
    if ($script:WindowClosing -or [Int64]$script:State.IndexSyncRequestId -ne $ownedRequestId -or
        [Int64]$script:State.MeasurementGeneration -ne $measurementGeneration) { return }
    try { Update-QuotaCards }
    catch { [void]$displayFailures.Add('额度卡显示失败：' + $_.Exception.Message) }
    if ($script:WindowClosing -or [Int64]$script:State.IndexSyncRequestId -ne $ownedRequestId -or
        [Int64]$script:State.MeasurementGeneration -ne $measurementGeneration) { return }
    if ($displayFailures.Count -gt 0) { $statusMessage += ' ' + ($displayFailures -join '；') }
    try { Set-TokenRaderLastFailureInfo -Message $statusMessage } catch { }
    try { $script:StatusText.Text = $statusMessage } catch { }
}

function Complete-TokenRaderIndexSyncStopJob {
    param($Payload, [Int64]$Generation, [Int64]$RequestId, [string]$Kind, $Context)
    if ($script:WindowClosing -or [Int64]$script:State.IndexSyncRequestId -ne $RequestId) { return }
    $script:State.IndexSyncing = $false
    $script:State.IndexSyncStopping = $false
    $script:State.IndexSyncRequestId = 0L
    if ([bool]$script:State.PendingMeasurementStart -and [string]$script:State.UiState -eq 'Starting') {
        # A new click during cancellation waits for this worker, then retries
        # preparation without recapturing an already-running measurement.
        Set-TokenRaderUiState -NewState 'Idle'
        Start-TokenRaderIndexSyncAsync -Startup (-not [bool]$script:State.IndexReady)
        Set-TokenRaderUiState -NewState 'Starting' -StatusMessage '旧索引线程已停止；正在重新准备索引…'
        return
    }
    Set-TokenRaderUiState -NewState ([string]$script:State.UiState) -StatusMessage '后台索引线程已停止；保留已有结果，可重新刷新。'
}

function Set-TokenRaderHistoryCoverage {
    param($Coverage)
    if ($null -eq $Coverage) { return }
    $script:State.HistoryCoverage = $Coverage
    $complete = [bool](Get-TokenRaderCallbackContextValue -Context $Coverage -Name 'HistoryComplete' -Default $false)
    $recentComplete = [bool](Get-TokenRaderCallbackContextValue -Context $Coverage -Name 'RecentHistoryComplete' -Default $false)
    $start = Get-TokenRaderCallbackContextValue -Context $Coverage -Name 'CoverageStart'
    $label = if ($complete) { '历史已补齐' } elseif ($recentComplete) {
        '最近24小时已补齐；更早历史未完整'
    } else { '历史未补齐；历史汇总仅含已导入记录' }
    if (-not $complete -and $null -ne $start) {
        try { $label += (' · 当前起点 {0:MM-dd HH:mm}' -f ([DateTimeOffset]$start).ToLocalTime()) } catch { }
    }
    $script:HistoryCoverageText.Text = $label
    $script:UsageHistoryCoverageText.Text = $label
    Update-TokenRaderHistoryBackfillButton
}

function Update-TokenRaderHistoryBackfillButton {
    if ($null -eq $script:HistoryBackfillButton) { return }
    $running = [bool]$script:State.HistoryBackfillRunning
    $stopping = [bool]$script:State.HistoryBackfillStopping
    $complete = $null -ne $script:State.HistoryCoverage -and
        [bool](Get-TokenRaderCallbackContextValue -Context $script:State.HistoryCoverage -Name 'HistoryComplete' -Default $false)
    $script:HistoryBackfillButton.Content = if ($stopping) { '正在停止历史补齐…' } elseif ($running) {
        '取消历史补齐'
    } elseif ($complete) { '历史日志已补齐' } else { '补齐历史日志' }
    $script:HistoryBackfillButton.IsEnabled = if ($running) { -not $stopping } else {
        -not $complete -and [bool]$script:State.IndexReady -and -not [bool]$script:State.IndexSyncing -and
        -not [bool]$script:State.ToolBackfillRunning -and -not [bool]$script:State.UsageHistoryRefreshing -and
        [string]$script:State.UiState -in @('Idle', 'Ready', 'Error') -and $script:State.BackgroundJobs.Count -eq 0
    }
}

function Complete-TokenRaderHistoryBackfillJob {
    param($Payload, [Int64]$Generation, [Int64]$RequestId, [string]$Kind, $Context)
    if ($script:WindowClosing -or [Int64]$script:State.HistoryBackfillRequestId -ne $RequestId) { return }
    $script:State.HistoryBackfillRunning = $false
    $script:State.HistoryBackfillStopping = $false
    $script:State.HistoryBackfillRequestId = 0L
    if ($null -ne $Payload) { Set-TokenRaderHistoryCoverage -Coverage $Payload.HistoryCoverage }
    $script:State.ProjectCache = @{}
    $script:HistoryBackfillStatusText.Text = if ($null -ne $Payload -and -not [bool]$Payload.Completed) {
        '历史补齐已暂停：剩余 {0:N0} 个文件，{1:N0} 个暂时不可读取；已提交批次保留，可稍后继续。' -f [Int64]$Payload.RemainingFiles, [Int64]$Payload.BlockedFiles
    } else { '历史日志已分批补齐；测量边界和已有额度结果保持不变。' }
    Set-TokenRaderUiState -NewState ([string]$script:State.UiState)
    Refresh-Application
    Start-TokenRaderUsageHistoryRefresh -ForceRefresh $true
}

function Fail-TokenRaderHistoryBackfillJob {
    param($ErrorMessage, [Int64]$Generation, [Int64]$RequestId, [string]$Kind, $Context)
    if ($script:WindowClosing -or [Int64]$script:State.HistoryBackfillRequestId -ne $RequestId) { return }
    $stopPending = [bool](Get-TokenRaderCallbackContextValue -Context $Context -Name 'StopPending' -Default $false)
    $script:State.HistoryBackfillStopping = $stopPending
    $script:State.HistoryBackfillRunning = $stopPending
    if (-not $stopPending) { $script:State.HistoryBackfillRequestId = 0L }
    $failureMessage = '历史补齐未完成：' + [string]$ErrorMessage + ' 已提交批次保留，可稍后继续；已有结果保持不变。'
    Set-TokenRaderLastFailureInfo -Message $failureMessage
    $script:HistoryBackfillStatusText.Text = $failureMessage
    Set-TokenRaderUiState -NewState ([string]$script:State.UiState)
}

function Complete-TokenRaderHistoryBackfillStopJob {
    param($Payload, [Int64]$Generation, [Int64]$RequestId, [string]$Kind, $Context)
    if ($script:WindowClosing -or [Int64]$script:State.HistoryBackfillRequestId -ne $RequestId) { return }
    $script:State.HistoryBackfillRunning = $false
    $script:State.HistoryBackfillStopping = $false
    $script:State.HistoryBackfillRequestId = 0L
    $script:State.ProjectCache = @{}
    $script:HistoryBackfillStatusText.Text = '历史补齐已停止；已提交批次保留，点击“补齐历史日志”继续。'
    Set-TokenRaderUiState -NewState ([string]$script:State.UiState)
}

function Start-TokenRaderHistoryBackfill {
    if ($script:WindowClosing -or [bool]$script:State.HistoryBackfillRunning -or
        -not [bool]$script:State.IndexReady -or [bool]$script:State.IndexSyncing -or
        [bool]$script:State.UsageHistoryRefreshing -or [bool]$script:State.ToolBackfillRunning -or
        $script:State.BackgroundJobs.Count -gt 0 -or [string]$script:State.UiState -notin @('Idle', 'Ready', 'Error')) { return }
    $requestId = New-TokenRaderRequestId
    $script:State.HistoryBackfillRequestId = $requestId
    $script:State.HistoryBackfillRunning = $true
    $script:State.HistoryBackfillStopping = $false
    $progressState = [hashtable]::Synchronized(@{
        Stage = '分批补齐历史'; ProcessedBytes = [Int64]0; RemainingFiles = [Int64]0
        RemainingBytes = [Int64]0; LastProgressAt = [DateTimeOffset]::Now
    })
    $cancellationSource = [Threading.CancellationTokenSource]::new()
    $script:HistoryBackfillStatusText.Text = '正在分批补齐历史；每批最多8 MB，目标2秒，支持取消后继续。'
    Set-TokenRaderUiState -NewState ([string]$script:State.UiState)
    [void](Start-TokenRaderBackgroundJob -ScriptBlock $script:HistoryBackfillScript -Parameters @{
        SessionsRoot = $script:Paths.SessionsRoot; ModulePath = (Join-Path $PSScriptRoot 'TokenRader.Core.psm1')
        CancellationToken = $cancellationSource.Token; ProgressState = $progressState
    } -Kind 'HistoryBackfill' -RequestId $requestId -CompletionHandler 'Complete-TokenRaderHistoryBackfillJob' `
        -FailureHandler 'Fail-TokenRaderHistoryBackfillJob' -CallbackContext @{} -StallTimeoutSeconds 60 `
        -ProgressState $progressState -CancellationSource $cancellationSource `
        -StopCompletionHandler 'Complete-TokenRaderHistoryBackfillStopJob')
}

function Stop-TokenRaderHistoryBackfill {
    if (-not [bool]$script:State.HistoryBackfillRunning -or [bool]$script:State.HistoryBackfillStopping) { return }
    $script:State.HistoryBackfillStopping = $true
    $script:HistoryBackfillStatusText.Text = '正在停止历史补齐；旧线程退出前不启动新任务。'
    Update-TokenRaderHistoryBackfillButton
    $requestId = [Int64]$script:State.HistoryBackfillRequestId
    if ($script:State.BackgroundJobs.ContainsKey($requestId)) {
        Request-TokenRaderBackgroundStop -Job $script:State.BackgroundJobs[$requestId]
    }
}

function Show-TokenRaderUsageHistoryResult {
    param([Parameter(Mandatory = $true)]$Result)
    $start = ([DateTimeOffset]$Result.WindowStart).ToLocalTime()
    $end = ([DateTimeOffset]$Result.WindowEnd).ToLocalTime()
    $script:UsageHistoryTokenText.Text = Format-TokenRaderNumber ([Int64]$Result.Usage.Total)
    $costText = Format-TokenRaderUsd ([double]$Result.TotalCost)
    $script:UsageHistoryUsdText.Text = if ([bool]$Result.PricingComplete) { $costText } else { $costText + '（部分）' }
    $script:UsageHistoryWindowText.Text = ('{0:MM-dd HH:mm} — {1:MM-dd HH:mm}' -f $start, $end)
    $script:UsageHistoryModelText.Text = ('{0} · {1:N0} 次调用' -f [string]$Result.ModelDisplay, [Int64]$Result.CountedEvents)
    $sourceLabel = if ([bool]$Result.FromCache) { '读取磁盘缓存' } else { '已更新磁盘缓存' }
    $script:UsageHistoryStatusText.Text = $sourceLabel
    if ($null -ne $Result.PSObject.Properties['HistoryComplete']) {
        Set-TokenRaderHistoryCoverage -Coverage $Result
    }
    $rows = foreach ($modelResult in @($Result.ModelBreakdown | Sort-Object Model)) {
        [pscustomobject]@{
            Model = ([string]$modelResult.Model) + ' · ' + (Get-ServiceTierLabel $(if ($null -ne $modelResult.PSObject.Properties['ServiceTier']) { [string]$modelResult.ServiceTier } else { '' }))
            Cached = Format-TokenRaderNumber ([Int64]$modelResult.Usage.Cached)
            Uncached = Format-TokenRaderNumber ([Int64]$modelResult.Usage.Uncached)
            Output = Format-TokenRaderNumber ([Int64]$modelResult.Usage.Output)
            Total = Format-TokenRaderNumber ([Int64]$modelResult.Usage.Total)
            Cost = $(if ([bool]$modelResult.PricingComplete) {
                Format-TokenRaderUsd ([double]$modelResult.TotalCost)
            } else { (Format-TokenRaderUsd ([double]$modelResult.TotalCost)) + '（部分）' })
        }
    }
    $rows = @($rows) + @([pscustomobject]@{
        Model = '总计'
        Cached = Format-TokenRaderNumber ([Int64]$Result.Usage.Cached)
        Uncached = Format-TokenRaderNumber ([Int64]$Result.Usage.Uncached)
        Output = Format-TokenRaderNumber ([Int64]$Result.Usage.Output)
        Total = Format-TokenRaderNumber ([Int64]$Result.Usage.Total)
        Cost = $(if ([bool]$Result.PricingComplete) { Format-TokenRaderUsd ([double]$Result.TotalCost) } else { (Format-TokenRaderUsd ([double]$Result.TotalCost)) + '（部分）' })
    })
    $script:UsageHistoryModelGrid.ItemsSource = $null
    $script:UsageHistoryModelGrid.ItemsSource = $rows

    $toolUsage = if ($null -ne $Result.PSObject.Properties['ToolUsage']) { $Result.ToolUsage } else { $null }
    $script:ToolCallCountText.Text = Format-TokenRaderNumber $(if ($null -ne $toolUsage) { [Int64]$toolUsage.TotalToolCalls } else { 0L })
    $script:InputImageCountText.Text = Format-TokenRaderNumber $(if ($null -ne $toolUsage) { [Int64]$toolUsage.InputImages } else { 0L })
    $script:GeneratedImageCountText.Text = Format-TokenRaderNumber $(if ($null -ne $toolUsage) { [Int64]$toolUsage.GeneratedImages } else { 0L })
    $script:ComputerScreenshotCountText.Text = Format-TokenRaderNumber $(if ($null -ne $toolUsage) { [Int64]$toolUsage.ComputerScreenshots } else { 0L })
    $script:UnpricedUsageText.Text = ('未单独计价：工具 {0:N0} 次 · 输入图片 {1:N0} 张 · 生成图片 {2:N0} 张' -f
        $(if ($null -ne $toolUsage) { [Int64]$toolUsage.TotalToolCalls } else { 0L }),
        $(if ($null -ne $toolUsage) { [Int64]$toolUsage.InputImages } else { 0L }),
        $(if ($null -ne $toolUsage) { [Int64]$toolUsage.GeneratedImages } else { 0L }))
    $toolRows = foreach ($item in @($(if ($null -ne $toolUsage) { $toolUsage.Items } else { @() }))) {
        $kindLabel = switch ([string]$item.EventKind) {
            'tool_call' { '工具'; break }
            'image_generation' { '图片生成'; break }
            'image_input' { '输入图片'; break }
            'computer_screenshot' { '电脑截图'; break }
            default { [string]$item.EventKind }
        }
        [pscustomobject]@{
            Kind = $kindLabel
            Tool = [string]$item.ToolName
            Calls = Format-TokenRaderNumber ([Int64]$item.Calls)
            Completed = Format-TokenRaderNumber ([Int64]$item.Completed)
            Failed = Format-TokenRaderNumber ([Int64]$item.Failed)
        }
    }
    $script:ToolUsageGrid.ItemsSource = $null
    $script:ToolUsageGrid.ItemsSource = @($toolRows)
    if (-not [bool]$script:State.ToolBackfillCompleted) {
        $script:ToolUsageStatusText.Text = '新日志已增量识别；旧日志需点击一次“回填最近7天工具记录”。'
    } elseif ($null -ne $toolUsage) {
        $script:ToolUsageStatusText.Text = ('本窗口工具调用 {0:N0} 次，完成 {1:N0}、失败 {2:N0}；仅统计本地可观察元数据，不并入美元总额。' -f
            [Int64]$toolUsage.TotalToolCalls, [Int64]$toolUsage.CompletedToolCalls, [Int64]$toolUsage.FailedToolCalls)
    }
}

function Start-TokenRaderPendingUsageHistory {
    if (-not [bool]$script:State.UsageHistoryPending -or $null -eq $script:State.UsageHistoryPendingRequest) { return $false }
    $pending = $script:State.UsageHistoryPendingRequest
    $script:State.UsageHistoryPending = $false
    $script:State.UsageHistoryPendingRequest = $null
    try {
        Start-TokenRaderUsageHistoryRefresh `
            -DayOffset ([int]$pending.DayOffset) `
            -ForceRefresh ([bool]$pending.ForceRefresh) `
            -PurgeExpired ([bool]$pending.PurgeExpired)
    } catch {
        Resolve-TokenRaderBackgroundCallbackFailure -Job ([pscustomobject]@{
            Kind = 'UsageHistory'; RequestId = [Int64]$script:State.UsageHistoryRequestId
        }) -Message ('周期用量重试失败：' + $_.Exception.Message)
        return $false
    }
    return $true
}

function Complete-TokenRaderUsageHistoryJob {
    param($Payload, [Int64]$Generation, [Int64]$RequestId, [string]$Kind, $Context)
    if ($script:WindowClosing -or [Int64]$script:State.UsageHistoryRequestId -ne $RequestId) { return }
    if ($null -ne $Payload) { Show-TokenRaderUsageHistoryResult -Result $Payload }
    # Preserve callback ownership until all potentially throwing UI work ends.
    # The poller can then recover only this request if rendering fails.
    if ($null -ne $Payload) { $script:State.UsageHistoryResult = $Payload }
    $script:State.UsageHistoryRefreshing = $false
    $script:State.UsageHistoryStopping = $false
    Update-TokenRaderToolBackfillButton
    $script:State.UsageHistoryRequestId = 0L
    [void](Start-TokenRaderPendingUsageHistory)
}

function Fail-TokenRaderUsageHistoryJob {
    param($ErrorMessage, [Int64]$Generation, [Int64]$RequestId, [string]$Kind, $Context)
    if ($script:WindowClosing -or [Int64]$script:State.UsageHistoryRequestId -ne $RequestId) { return }
    $stopPending = [bool](Get-TokenRaderCallbackContextValue -Context $Context -Name 'StopPending' -Default $false)
    $failureMessage = '汇总失败：' + [string]$ErrorMessage
    Set-TokenRaderLastFailureInfo -Message $failureMessage
    $script:UsageHistoryStatusText.Text = $failureMessage
    if ($stopPending) {
        $script:State.UsageHistoryStopping = $true
        return
    }
    $script:State.UsageHistoryRefreshing = $false
    $script:State.UsageHistoryStopping = $false
    Update-TokenRaderToolBackfillButton
    $script:State.UsageHistoryRequestId = 0L
    [void](Start-TokenRaderPendingUsageHistory)
}

function Complete-TokenRaderUsageHistoryStopJob {
    param($Payload, [Int64]$Generation, [Int64]$RequestId, [string]$Kind, $Context)
    if ($script:WindowClosing -or [Int64]$script:State.UsageHistoryRequestId -ne $RequestId) { return }
    $script:State.UsageHistoryRefreshing = $false
    $script:State.UsageHistoryStopping = $false
    Update-TokenRaderToolBackfillButton
    $script:State.UsageHistoryRequestId = 0L
    [void](Start-TokenRaderPendingUsageHistory)
}

function Start-TokenRaderUsageHistoryRefresh {
    param(
        [int]$DayOffset = -1,
        [bool]$ForceRefresh = $false,
        [bool]$PurgeExpired = $false
    )
    if ($script:WindowClosing -or -not [bool]$script:State.IndexCatalogAvailable -or
        [string]$script:State.UiState -eq 'Starting' -or
        @($script:State.BackgroundJobs.Values | Where-Object { [string]$_.Kind -eq 'MeasurementBaseline' }).Count -gt 0 -or
        ($script:State.ContainsKey('HistoryBackfillRunning') -and [bool]$script:State.HistoryBackfillRunning)) { return }
    $ownedRequestId = 0L
    try {
        $selectedOffset = if ($DayOffset -ge 0) { $DayOffset } else { Get-SelectedUsageHistoryDayOffset }
        if ([bool]$script:State.UsageHistoryRefreshing) {
            $previous = $script:State.UsageHistoryPendingRequest
            $pendingRequest = [pscustomobject]@{
                DayOffset = $selectedOffset
                ForceRefresh = ($ForceRefresh -or ($null -ne $previous -and [bool]$previous.ForceRefresh))
                PurgeExpired = ($PurgeExpired -or ($null -ne $previous -and [bool]$previous.PurgeExpired))
            }
            $script:State.UsageHistoryPending = $true
            $script:State.UsageHistoryPendingRequest = $pendingRequest
            return
        }

        $requestId = New-TokenRaderRequestId
        $ownedRequestId = $requestId
        $script:State.UsageHistoryRequestId = $requestId
        $script:State.UsageHistoryRefreshing = $true
        $script:State.UsageHistoryStopping = $false
        if ($script:State.ContainsKey('HistoryBackfillRunning')) { Update-TokenRaderHistoryBackfillButton }
        $script:BackfillToolUsageButton.IsEnabled = $false
        $script:UsageHistoryStatusText.Text = '正在读取磁盘汇总…'
        $progressState = [hashtable]::Synchronized(@{
            Stage = '打开24小时磁盘数据'
            ProcessedRows = [Int64]0
            LastProgressAt = [DateTimeOffset]::Now
        })
        $cancellationSource = [Threading.CancellationTokenSource]::new()
        [void](Start-TokenRaderBackgroundJob `
            -ScriptBlock $script:UsageHistoryScript `
            -Parameters @{
                SessionsRoot = $script:Paths.SessionsRoot
                PricingPath = $script:Paths.PricingPath
                ModulePath = (Join-Path $PSScriptRoot 'TokenRader.Core.psm1')
                DayOffset = $selectedOffset
                ForceRefresh = $ForceRefresh
                PurgeExpired = $PurgeExpired
                CancellationToken = $cancellationSource.Token
                ProgressState = $progressState
            } `
            -Kind 'UsageHistory' `
            -RequestId $requestId `
            -CompletionHandler 'Complete-TokenRaderUsageHistoryJob' `
            -FailureHandler 'Fail-TokenRaderUsageHistoryJob' `
            -CallbackContext @{} `
            -TimeoutSeconds 60 `
            -SoftWarningSeconds 3 `
            -ProgressState $progressState `
            -CancellationSource $cancellationSource `
            -StopCompletionHandler 'Complete-TokenRaderUsageHistoryStopJob')
    } catch {
        $message = '周期用量启动失败：' + $_.Exception.Message
        if ($ownedRequestId -gt 0) {
            Resolve-TokenRaderBackgroundCallbackFailure -Job ([pscustomobject]@{
                Kind = 'UsageHistory'; RequestId = $ownedRequestId
            }) -Message $message
        } else {
            # A selector/coalescing failure did not start a job. In particular,
            # do not release another, still-running history request's slot.
            try { $script:UsageHistoryStatusText.Text = $message } catch { }
        }
    }
}

function Update-TokenRaderToolBackfillButton {
    if (-not [bool]$script:State.IndexCatalogAvailable) { return }
    try {
        $status = Get-TokenRaderToolBackfillStatus -SessionsRoot $script:Paths.SessionsRoot
        $script:State.ToolBackfillCompleted = [bool]$status.Completed
    } catch {
        $script:State.ToolBackfillCompleted = $false
    }
    $script:BackfillToolUsageButton.Content = if ([bool]$script:State.ToolBackfillCompleted) {
        '最近7天工具记录已回填'
    } else { '回填最近7天工具记录' }
    $canOperate = [string]$script:State.UiState -in @('Idle', 'Ready', 'Error')
    $boundaryBusy = @($script:State.BackgroundJobs.Values | Where-Object { [string]$_.Kind -in @('MeasurementBaseline', 'MeasurementEnd') }).Count -gt 0
    # History launch/finish already calls this helper; refresh the Start gate
    # here too so a completed auxiliary query cannot leave it disabled.
    $script:StartMeasureButton.IsEnabled = ($canOperate -and -not $boundaryBusy -and
        -not [bool]$script:State.HistoryBackfillRunning -and -not [bool]$script:State.ToolBackfillRunning -and
        -not [bool]$script:State.UsageHistoryRefreshing)
    $script:BackfillToolUsageButton.IsEnabled = ($canOperate -and [bool]$script:State.IndexReady -and -not $boundaryBusy -and
        -not [bool]$script:State.ToolBackfillRunning -and -not [bool]$script:State.ToolBackfillCompleted -and
        -not [bool]$script:State.UsageHistoryRefreshing -and -not [bool]$script:State.IndexSyncing -and
        -not [bool]$script:State.HistoryBackfillRunning)
    Update-TokenRaderHistoryBackfillButton
}

function Complete-TokenRaderToolBackfillJob {
    param($Payload, [Int64]$Generation, [Int64]$RequestId, [string]$Kind, $Context)
    if ($script:WindowClosing -or [Int64]$script:State.ToolBackfillRequestId -ne $RequestId) { return }
    $script:State.ToolBackfillRequestId = 0L
    $script:State.ToolBackfillRunning = $false
    $script:State.ToolBackfillCompleted = $true
    Set-TokenRaderUiState -NewState ([string]$script:State.UiState)
    $script:BackfillToolUsageButton.Content = '最近7天工具记录已回填'
    $script:BackfillToolUsageButton.IsEnabled = $false
    if ($null -ne $Payload -and [bool]$Payload.AlreadyCompleted) {
        $script:ToolUsageStatusText.Text = '最近7天工具元数据此前已经回填。'
    } elseif ($null -ne $Payload) {
        $script:ToolUsageStatusText.Text = ('回填完成：扫描 {0}/{1} 个文件，识别 {2:N0} 条工具/图片元数据。' -f
            [int]$Payload.ProcessedFiles, [int]$Payload.CandidateFiles, [Int64]$Payload.DetectedRecords)
    }
    Start-TokenRaderUsageHistoryRefresh -ForceRefresh $true
}

function Fail-TokenRaderToolBackfillJob {
    param($ErrorMessage, [Int64]$Generation, [Int64]$RequestId, [string]$Kind, $Context)
    if ($script:WindowClosing -or [Int64]$script:State.ToolBackfillRequestId -ne $RequestId) { return }
    $stopPending = [bool](Get-TokenRaderCallbackContextValue -Context $Context -Name 'StopPending' -Default $false)
    $failureMessage = '工具元数据回填失败：' + [string]$ErrorMessage
    Set-TokenRaderLastFailureInfo -Message $failureMessage
    $script:ToolUsageStatusText.Text = $failureMessage
    if ($stopPending) { return }
    $script:State.ToolBackfillRequestId = 0L
    $script:State.ToolBackfillRunning = $false
    Set-TokenRaderUiState -NewState ([string]$script:State.UiState)
    Update-TokenRaderToolBackfillButton
}

function Complete-TokenRaderToolBackfillStopJob {
    param($Payload, [Int64]$Generation, [Int64]$RequestId, [string]$Kind, $Context)
    if ($script:WindowClosing -or [Int64]$script:State.ToolBackfillRequestId -ne $RequestId) { return }
    $script:State.ToolBackfillRequestId = 0L
    $script:State.ToolBackfillRunning = $false
    Set-TokenRaderUiState -NewState ([string]$script:State.UiState)
    Update-TokenRaderToolBackfillButton
}

function Start-TokenRaderToolBackfill {
    if ($script:WindowClosing -or [bool]$script:State.ToolBackfillRunning -or
        [bool]$script:State.ToolBackfillCompleted -or -not [bool]$script:State.IndexReady -or
        [bool]$script:State.UsageHistoryRefreshing -or [bool]$script:State.IndexSyncing -or
        [bool]$script:State.HistoryBackfillRunning -or
        @($script:State.BackgroundJobs.Values | Where-Object { [string]$_.Kind -eq 'MeasurementBaseline' }).Count -gt 0 -or
        [string]$script:State.UiState -notin @('Idle', 'Ready', 'Error')) { return }
    $requestId = New-TokenRaderRequestId
    $script:State.ToolBackfillRequestId = $requestId
    $script:State.ToolBackfillRunning = $true
    Update-TokenRaderHistoryBackfillButton
    $script:BackfillToolUsageButton.IsEnabled = $false
    $script:StartMeasureButton.IsEnabled = $false
    $script:RefreshButton.IsEnabled = $false
    $script:RebuildIndexButton.IsEnabled = $false
    $script:PurgeOldIndexButton.IsEnabled = $false
    $script:UsageHistoryRangeComboBox.IsEnabled = $false
    $script:ToolUsageStatusText.Text = '正在后台回填最近7天工具元数据；不会保存参数、图片或输出正文…'
    $progressState = [hashtable]::Synchronized(@{
        Stage = '准备最近7天工具元数据回填'
        ProcessedFiles = 0
        TotalFiles = 0
        DetectedRecords = [Int64]0
        LastProgressAt = [DateTimeOffset]::Now
    })
    $cancellationSource = [Threading.CancellationTokenSource]::new()
    [void](Start-TokenRaderBackgroundJob `
        -ScriptBlock $script:ToolBackfillScript `
        -Parameters @{
            SessionsRoot = $script:Paths.SessionsRoot
            ModulePath = (Join-Path $PSScriptRoot 'TokenRader.Core.psm1')
            CancellationToken = $cancellationSource.Token
            ProgressState = $progressState
        } `
        -Kind 'ToolBackfill' `
        -RequestId $requestId `
        -CompletionHandler 'Complete-TokenRaderToolBackfillJob' `
        -FailureHandler 'Fail-TokenRaderToolBackfillJob' `
        -CallbackContext @{} `
        -StallTimeoutSeconds 300 `
        -ProgressState $progressState `
        -CancellationSource $cancellationSource `
        -StopCompletionHandler 'Complete-TokenRaderToolBackfillStopJob')
}

function Complete-TokenRaderIntervalComputeJob {
    param($Payload, [Int64]$Generation, [Int64]$RequestId, [string]$Kind, $Context)
    $baselineStartedAt = [DateTimeOffset](Get-TokenRaderCallbackContextValue -Context $Context -Name 'BaselineStartedAt')
    $final = [bool](Get-TokenRaderCallbackContextValue -Context $Context -Name 'Final' -Default $false)
    $scanRateLimits = [bool](Get-TokenRaderCallbackContextValue -Context $Context -Name 'ScanRateLimits' -Default $true)
    # Older core modules may not yet stamp AccountIdentity on the result.  The
    # worker context is the captured non-secret runtime tag, so attach it only
    # when the result has no property at all; a present value (including empty)
    # remains authoritative for exact boundary checking.
    $workerAccount = [string](Get-TokenRaderCallbackContextValue -Context $Context -Name 'AccountIdentity' -Default '')
    if ($null -ne $Payload -and $null -ne $Payload.PSObject.Properties['Result'] -and
        $null -ne $Payload.Result -and -not [string]::IsNullOrWhiteSpace($workerAccount) -and
        $null -eq $Payload.Result.PSObject.Properties['AccountIdentity']) {
        Add-Member -InputObject $Payload.Result -NotePropertyName AccountIdentity -NotePropertyValue $workerAccount -Force
    }
    Complete-TokenRaderIntervalCompute -BaselineStartedAt $baselineStartedAt -Payload $Payload -Final $final `
        -ScanRateLimits $scanRateLimits -Generation $Generation -RequestId $RequestId
}

function New-TokenRaderFinalRetryState {
    param([Int64]$Generation, $Context)
    return [pscustomobject]@{
        Generation = $Generation
        BaselineStartedAt = Get-TokenRaderCallbackContextValue -Context $Context -Name 'BaselineStartedAt'
        EndOffsets = Get-TokenRaderCallbackContextValue -Context $Context -Name 'EndOffsets'
        EndRevision = Get-TokenRaderCallbackContextValue -Context $Context -Name 'EndRevision'
        EndedAt = Get-TokenRaderCallbackContextValue -Context $Context -Name 'EndedAt'
        ScanRateLimits = [bool](Get-TokenRaderCallbackContextValue -Context $Context -Name 'ScanRateLimits' -Default $true)
    }
}

function Start-TokenRaderPendingIntervalCompute {
    param($PendingRequest, [Int64]$Generation)
    if ($null -eq $PendingRequest -or [Int64]$PendingRequest.Generation -ne $Generation -or
        $null -eq $script:State.IntervalBaseline) { return $false }
    if ([bool]$PendingRequest.Final) {
        Set-TokenRaderUiState -NewState 'ComputingFinal' -StatusMessage '实时预览已停止，正在使用冻结边界完成最终结算…'
    } else {
        $script:StatusText.Text = '前一后台请求已结束，正在执行合并后的手动刷新…'
    }
    $pendingEndOffsets = if ($null -eq $PendingRequest.EndOffsets) {
        $null
    } else {
        ConvertTo-TokenRaderOffsetHashtable -Value $PendingRequest.EndOffsets
    }
    Start-TokenRaderIntervalComputeAsync `
        -Baseline $script:State.IntervalBaseline `
        -EndOffsets $pendingEndOffsets `
        -EndRevision $PendingRequest.EndRevision `
        -EndedAt $PendingRequest.EndedAt `
        -Final ([bool]$PendingRequest.Final) `
        -ScanRateLimits ([bool]$PendingRequest.ScanRateLimits) `
        -Generation $Generation `
        -RequestId ([Int64]$PendingRequest.RequestId)
    return $true
}

function Fail-TokenRaderIntervalComputeJob {
    param($ErrorMessage, [Int64]$Generation, [Int64]$RequestId, [string]$Kind, $Context)
    $final = [bool](Get-TokenRaderCallbackContextValue -Context $Context -Name 'Final' -Default $false)
    if ($script:WindowClosing -or [Int64]$script:State.MeasurementGeneration -ne $Generation -or
        [Int64]$script:State.IntervalComputeRequestId -ne $RequestId) { return }

    $message = '时间段后台计算失败：' + [string]$ErrorMessage
    Set-TokenRaderLastFailureInfo -Message $message
    $stopPending = [bool](Get-TokenRaderCallbackContextValue -Context $Context -Name 'StopPending' -Default $false)
    $script:State.IntervalLastError = $message

    if ($final) {
        # EndOffsets and EndRevision are immutable. Preserve them so a timeout
        # or transient SQLite lock can be retried without losing the completed
        # measurement or accidentally including later log writes.
        $script:State.IntervalFinalRetry = New-TokenRaderFinalRetryState -Generation $Generation -Context $Context
    }

    if ($stopPending) {
        # Do not unlock or launch a replacement until CancellationToken and
        # BeginStop have both completed. This prevents a timed-out native query
        # from becoming a hidden CPU-consuming zombie beside the next request.
        $script:State.IntervalComputeStopping = $true
        $script:StatusText.Text = if ($final) {
            $message + ' 正在取消过慢的最终查询；冻结边界已保留…'
        } elseif ([string]$script:State.UiState -eq 'Stopping') {
            $message + ' 正在取消实时预览；结束边界仍在冻结…'
        } else {
            $message + ' 正在取消过慢查询；测量仍然有效…'
        }
        return
    }

    $pendingRequest = if ([bool]$script:State.IntervalComputePending) { $script:State.IntervalComputePendingRequest } else { $null }
    $script:State.IntervalComputeRequestId = 0L
    $script:State.IntervalComputing = $false
    $script:State.IntervalComputeStopping = $false
    $script:State.IntervalActiveScanRateLimits = $false
    $script:State.IntervalComputePending = $false
    $script:State.IntervalComputePendingRequest = $null

    if ($final) {
        Set-TokenRaderUiState -NewState 'Ready' -StatusMessage ($message + ' 已保留冻结边界；点击“查看结果”可重试。')
        return
    }

    # A live preview is advisory. Its failure must not invalidate the frozen
    # baseline, the current measurement, or the last successfully shown result.
    if (Start-TokenRaderPendingIntervalCompute -PendingRequest $pendingRequest -Generation $Generation) { return }

    if ([string]$script:State.UiState -eq 'Measuring') {
        Set-TokenRaderUiState -NewState 'Measuring' -StatusMessage ($message + ' 测量仍然有效，可稍后再次查看。')
    } elseif ([string]$script:State.UiState -eq 'Stopping') {
        $script:StatusText.Text = $message + ' 正在继续冻结结束边界…'
    }
}

function Complete-TokenRaderIntervalStopJob {
    param($Payload, [Int64]$Generation, [Int64]$RequestId, [string]$Kind, $Context)
    if ($script:WindowClosing -or [Int64]$script:State.MeasurementGeneration -ne $Generation -or
        [Int64]$script:State.IntervalComputeRequestId -ne $RequestId) { return }

    $final = [bool](Get-TokenRaderCallbackContextValue -Context $Context -Name 'Final' -Default $false)
    $pendingRequest = if ([bool]$script:State.IntervalComputePending) { $script:State.IntervalComputePendingRequest } else { $null }
    $message = [string]$script:State.IntervalLastError
    $script:State.IntervalComputeRequestId = 0L
    $script:State.IntervalComputing = $false
    $script:State.IntervalComputeStopping = $false
    $script:State.IntervalActiveScanRateLimits = $false
    $script:State.IntervalComputePending = $false
    $script:State.IntervalComputePendingRequest = $null

    if (Start-TokenRaderPendingIntervalCompute -PendingRequest $pendingRequest -Generation $Generation) { return }
    if ($final) {
        Set-TokenRaderUiState -NewState 'Ready' -StatusMessage ($message + ' 已停止过慢查询并保留冻结边界；点击“查看结果”可重试。')
    } elseif ([string]$script:State.UiState -eq 'Measuring') {
        Set-TokenRaderUiState -NewState 'Measuring' -StatusMessage ($message + ' 已停止过慢查询；测量仍然有效，可再次查看。')
    } elseif ([string]$script:State.UiState -eq 'Stopping') {
        $script:StatusText.Text = $message + ' 已停止实时预览；正在继续冻结结束边界…'
    }
}

function Start-TokenRaderMeasurementBaselineAsync {
    param(
        [Parameter(Mandatory = $true)][Int64]$Generation,
        [Parameter(Mandatory = $true)][Int64]$RequestId
    )
    $cancellationSource = [Threading.CancellationTokenSource]::new()
    $progressState = [hashtable]::Synchronized(@{
        Stage = '核对最近24小时已有进度'; HistoryProcessedBytes = [Int64]0
        RemainingFiles = [Int64]0; RemainingBytes = [Int64]0; LastProgressAt = [DateTimeOffset]::Now
    })
    [void](Start-TokenRaderBackgroundJob `
        -ScriptBlock $script:MeasurementBaselineScript `
        -Parameters @{
            SessionsRoot = [string]$script:Paths.SessionsRoot
            PricingPath = [string]$script:Paths.PricingPath
            ModulePath = [string](Join-Path $PSScriptRoot 'TokenRader.Core.psm1')
            AccountIdentity = [string]$script:State.AccountIdentity
            CancellationToken = $cancellationSource.Token
            ProgressState = $progressState
        } `
        -Kind 'MeasurementBaseline' `
        -Generation $Generation `
        -RequestId $RequestId `
        -CompletionHandler 'Complete-TokenRaderMeasurementBaselineJob' `
        -FailureHandler 'Fail-TokenRaderMeasurementBaselineJob' `
        -TimeoutSeconds 0 -StallTimeoutSeconds 60 -ProgressState $progressState -CancellationSource $cancellationSource `
        -StopCompletionHandler 'Complete-TokenRaderBoundaryStopJob')
}

function Start-TokenRaderMeasurementEndAsync {
    param(
        [Parameter(Mandatory = $true)]$Baseline,
        [Parameter(Mandatory = $true)][Int64]$Generation,
        [Parameter(Mandatory = $true)][Int64]$RequestId
    )
    $cancellationSource = [Threading.CancellationTokenSource]::new()
    [void](Start-TokenRaderBackgroundJob `
        -ScriptBlock $script:MeasurementEndScript `
        -Parameters @{
            Baseline = $Baseline
            SessionsRoot = [string]$script:Paths.SessionsRoot
            ModulePath = [string](Join-Path $PSScriptRoot 'TokenRader.Core.psm1')
            CancellationToken = $cancellationSource.Token
        } `
        -Kind 'MeasurementEnd' `
        -Generation $Generation `
        -RequestId $RequestId `
        -CompletionHandler 'Complete-TokenRaderMeasurementEndJob' `
        -FailureHandler 'Fail-TokenRaderMeasurementEndJob' `
        -TimeoutSeconds 30 -CancellationSource $cancellationSource `
        -StopCompletionHandler 'Complete-TokenRaderBoundaryStopJob')
}

function Complete-TokenRaderBoundaryStopJob {
    param($Payload, [Int64]$Generation, [Int64]$RequestId, [string]$Kind, $Context)
    if ($script:WindowClosing) { return }
    Set-TokenRaderUiState -NewState ([string]$script:State.UiState)
}

function Try-TokenRaderFinishWindowClose {
    if ($script:WindowClosing -or -not [bool]$script:State.CloseRequested -or
        [bool]$script:State.CloseDispatchPending -or $script:State.BackgroundJobs.Count -gt 0) { return }
    if ($null -ne $script:Explorer -and $null -ne $script:Explorer.Job) { return }
    $script:State.CloseDispatchPending = $true
    [void]$script:Window.Dispatcher.BeginInvoke([Action]{
        $script:State.CloseDispatchPending = $false
        if (-not $script:WindowClosing -and [bool]$script:State.CloseRequested -and
            $script:State.BackgroundJobs.Count -eq 0) { $script:Window.Close() }
    })
}

function Request-TokenRaderWindowClose {
    param([Parameter(Mandatory = $true)]$EventArgs)
    $script:State.CloseRequested = $true
    $script:Timer.Stop()
    $explorerBusy = $null -ne $script:Explorer -and $null -ne $script:Explorer.Job
    if ($explorerBusy -or $script:State.BackgroundJobs.Count -gt 0) {
        $EventArgs.Cancel = $true
        $script:State.UiState = 'Closing'
        try { Set-TokenRaderUiState -NewState 'Closing' -StatusMessage '正在取消后台任务；等待线程退出后关闭，不会阻塞界面…' } catch { }
        try { if ($null -ne $script:Window.Content) { $script:Window.Content.IsEnabled = $false } } catch { }
        if ($explorerBusy) {
            $script:Explorer.CloseOwner = $true
            try { if ($null -ne $script:Explorer.Window.Content) { $script:Explorer.Window.Content.IsEnabled = $false } } catch { }
            try { Stop-ExplorerWork } catch { }
        }
        foreach ($job in @($script:State.BackgroundJobs.Values)) { Request-TokenRaderBackgroundStop -Job $job }
        if ($script:State.BackgroundJobs.Count -gt 0) { Start-TokenRaderBackgroundPoller }
        else { Try-TokenRaderFinishWindowClose }
        return
    }
    # Worker objects are disposed by EndStop/EndInvoke in the poller. The
    # final Closing event reaches this path only once no worker remains.
    $script:WindowClosing = $true
    if ($null -ne $script:BackgroundPollTimer) { $script:BackgroundPollTimer.Stop() }
    Reset-TokenRaderComputeHost
    Close-TokenRaderIndex
}

function Start-TokenRaderIndexSyncAsync {
    param(
        [bool]$FullReconcile = $false,
        [bool]$Startup = $false
    )
    if ($script:WindowClosing -or [bool]$script:State.IndexSyncing -or
        [bool]$script:State.HistoryBackfillRunning -or [bool]$script:State.ToolBackfillRunning -or
        @($script:State.BackgroundJobs.Values | Where-Object { [string]$_.Kind -eq 'MeasurementBaseline' }).Count -gt 0 -or
        [string]$script:State.UiState -notin @('Idle', 'Ready', 'Error')) { return }
    $requestId = New-TokenRaderRequestId
    $script:State.IndexSyncing = $true
    $script:State.IndexSyncStopping = $false
    $script:State.IndexSyncRequestId = $requestId
    $measurementGeneration = [Int64]$script:State.MeasurementGeneration
    $displayFailure = ''
    try {
        Set-TokenRaderUiState -NewState ([string]$script:State.UiState) -StatusMessage $(if ($Startup) {
            '正在冻结当前日志位置；历史内容不会自动扫描，可稍后手动补齐…'
        } elseif ($FullReconcile) {
            '正在后台核对日志目录；当前界面仍显示已有索引结果…'
        } else { '正在后台读取新增或修改日志；当前界面仍显示上一次结果…' })
    } catch { $displayFailure = '索引准备状态显示失败：' + $_.Exception.GetType().Name }
    if ($script:WindowClosing -or [Int64]$script:State.IndexSyncRequestId -ne $requestId -or
        [Int64]$script:State.MeasurementGeneration -ne $measurementGeneration) { return }

    $coldStart = -not [bool]$script:State.IndexCatalogAvailable
    $progressState = [hashtable]::Synchronized(@{
        Stage = if ($Startup) { '冻结当前位置' } else { '准备索引' }
        ProcessedFiles = 0
        TotalFiles = 0
        LastProgressAt = [DateTimeOffset]::Now
    })
    $cancellationSource = [Threading.CancellationTokenSource]::new()
    try {
    $launched = [bool](Start-TokenRaderBackgroundJob `
        -ScriptBlock $script:IndexSyncScript `
        -Parameters @{
            SessionsRoot = [string]$script:Paths.SessionsRoot
            ModulePath = [string](Join-Path $PSScriptRoot 'TokenRader.Core.psm1')
            FullReconcile = $FullReconcile
            Startup = $Startup
            CancellationToken = $cancellationSource.Token
            ProgressState = $progressState
        } `
        -Kind 'IndexSync' `
        -Generation 0 `
        -RequestId $requestId `
        -CompletionHandler 'Complete-TokenRaderIndexSyncJob' `
        -FailureHandler 'Fail-TokenRaderIndexSyncJob' `
        -CallbackContext @{ Startup = $Startup; ColdStart = $coldStart } `
        -TimeoutSeconds $(if ($coldStart) { 0 } else { 60 }) `
        -StallTimeoutSeconds $(if ($coldStart) { 300 } else { 60 }) `
        -ProgressState $progressState `
        -CancellationSource $cancellationSource `
        -StopCompletionHandler 'Complete-TokenRaderIndexSyncStopJob')
    } catch {
        $launchError = '后台索引启动失败：' + $_.Exception.GetType().Name
        if ($script:WindowClosing -or [Int64]$script:State.IndexSyncRequestId -ne $requestId -or
            [Int64]$script:State.MeasurementGeneration -ne $measurementGeneration) { return }
        $stopPending = $script:State.BackgroundJobs.ContainsKey($requestId)
        if ($stopPending) {
            Request-TokenRaderBackgroundStop -Job $script:State.BackgroundJobs[$requestId]
        } else { try { $cancellationSource.Dispose() } catch { } }
        if ($script:WindowClosing -or [Int64]$script:State.IndexSyncRequestId -ne $requestId -or
            [Int64]$script:State.MeasurementGeneration -ne $measurementGeneration) { return }
        Fail-TokenRaderIndexSyncJob -ErrorMessage $launchError -Generation 0L -RequestId $requestId -Kind 'IndexSync' `
            -Context @{ Startup = $Startup; ColdStart = $coldStart; StopPending = $stopPending }
        return
    }
    if ($script:WindowClosing -or [Int64]$script:State.IndexSyncRequestId -ne $requestId -or
        [Int64]$script:State.MeasurementGeneration -ne $measurementGeneration) { return }
    if ($launched -and -not [string]::IsNullOrWhiteSpace($displayFailure)) {
        $message = $displayFailure + ' 后台索引准备已启动，可重试显示。'
        try { Set-TokenRaderLastFailureInfo -Message $message } catch { }
        if ($script:WindowClosing -or [Int64]$script:State.IndexSyncRequestId -ne $requestId -or
            [Int64]$script:State.MeasurementGeneration -ne $measurementGeneration) { return }
        try { $script:StatusText.Text = $message } catch { }
    }
}

function Set-EmptyMetrics {
    param([string]$Message = '等待日志数据')
    $script:ModelMetricText.Text = '—'
    $script:CachedMetricText.Text = '0'
    $script:UncachedMetricText.Text = '0'
    $script:OutputMetricText.Text = '0'
    $script:TotalMetricText.Text = '0'
    $script:HitRateMetricText.Text = '0.0%'
    $script:HitRateProgress.Value = 0
    $script:UsdCostText.Text = '—'
    $script:CostBreakdownText.Text = $Message
    $script:LongContextText.Text = '等待可计价记录'
    $script:InputPriceText.Text = '—'
    $script:CachedPriceText.Text = '—'
    $script:OutputPriceText.Text = '—'
    $script:OpenPricingButton.IsEnabled = $false
    $script:State.CurrentPriceUrl = ''
    Update-QuotaCards
}

function Set-UsageMetrics {
    param([Parameter(Mandatory = $true)]$Usage, [Parameter(Mandatory = $true)][string]$Model)
    $script:ModelMetricText.Text = $Model
    $script:CachedMetricText.Text = Format-TokenRaderNumber ([Int64]$Usage.Cached)
    $script:UncachedMetricText.Text = Format-TokenRaderNumber ([Int64]$Usage.Uncached)
    $script:OutputMetricText.Text = Format-TokenRaderNumber ([Int64]$Usage.Output)
    $script:TotalMetricText.Text = Format-TokenRaderNumber ([Int64]$Usage.Total)
    $script:HitRateMetricText.Text = ('{0:0.0}%' -f [double]$Usage.CacheHitRate)
    $script:HitRateProgress.Value = [Math]::Max(0, [Math]::Min(100, [double]$Usage.CacheHitRate))
}

function Format-IntervalDuration {
    param([Parameter(Mandatory = $true)][TimeSpan]$Duration)
    if ($Duration.TotalHours -ge 1) { return ('{0} 小时 {1} 分 {2} 秒' -f [int]$Duration.TotalHours, $Duration.Minutes, $Duration.Seconds) }
    if ($Duration.TotalMinutes -ge 1) { return ('{0} 分 {1} 秒' -f [int]$Duration.TotalMinutes, $Duration.Seconds) }
    return ('{0} 秒' -f [Math]::Max(0, [int]$Duration.TotalSeconds))
}

function Merge-LatestRateLimits {
    param($Candidate)
    if ($null -eq $Candidate) { return }
    # These cards represent the regular Codex pool, not model-specific pools.
    $Candidate=if ($null -ne $Candidate.PSObject.Properties['QuotaPlanOriginal'] -and $null -ne $Candidate.QuotaPlanOriginal) {
        $Candidate.QuotaPlanOriginal.PSObject.Copy()
    } else { $Candidate.PSObject.Copy() }
    $Candidate.PSObject.Properties.Remove('QuotaPlanOriginal')
    foreach ($kind in @('FiveHour','Weekly')) {
        $window=$Candidate.$kind
        if ($null -eq $window) { continue }
        $pool=if ($null -ne $window.PSObject.Properties['LimitId']) { [string]$window.LimitId }
              elseif ($null -ne $Candidate.PSObject.Properties['LimitId']) { [string]$Candidate.LimitId } else { '' }
        if ($pool -and $pool -ine 'codex') { $Candidate.$kind=$null }
    }
    if ($null -eq $Candidate.FiveHour -and $null -eq $Candidate.Weekly) { return }
    if ($script:State.ContainsKey('QuotaPlanSelection') -and -not [string]::IsNullOrWhiteSpace([string]$script:State.QuotaPlanSelection)) {
        $Candidate = Select-TokenRaderQuotaPlan -RateLimits $Candidate -PlanType ([string]$script:State.QuotaPlanSelection)
    }
    $current = $script:State.RateLimits
    if ($null -ne $current) {
        $current=$current.PSObject.Copy()
        foreach ($kind in @('FiveHour','Weekly')) {
            $w=$current.$kind
            if ($null -ne $w -and $null -ne $w.PSObject.Properties['LimitId'] -and
                [string]$w.LimitId -and [string]$w.LimitId -ine 'codex') { $current.$kind=$null }
        }
    }
    if ($null -eq $current) {
        $script:State.RateLimits = $Candidate
        return
    }
    $candidateFiveObserved = if ($null -ne $Candidate.FiveHour -and $null -ne $Candidate.FiveHour.PSObject.Properties['ObservedAt']) { [DateTimeOffset]$Candidate.FiveHour.ObservedAt } else { [DateTimeOffset]$Candidate.ObservedAt }
    $currentFiveObserved = if ($null -ne $current.FiveHour -and $null -ne $current.FiveHour.PSObject.Properties['ObservedAt']) { [DateTimeOffset]$current.FiveHour.ObservedAt } else { [DateTimeOffset]$current.ObservedAt }
    $candidateWeeklyObserved = if ($null -ne $Candidate.Weekly -and $null -ne $Candidate.Weekly.PSObject.Properties['ObservedAt']) { [DateTimeOffset]$Candidate.Weekly.ObservedAt } else { [DateTimeOffset]$Candidate.ObservedAt }
    $currentWeeklyObserved = if ($null -ne $current.Weekly -and $null -ne $current.Weekly.PSObject.Properties['ObservedAt']) { [DateTimeOffset]$current.Weekly.ObservedAt } else { [DateTimeOffset]$current.ObservedAt }
    $useCandidateFive = ($null -ne $Candidate.FiveHour -and ($null -eq $current.FiveHour -or $candidateFiveObserved -ge $currentFiveObserved))
    $useCandidateWeekly = ($null -ne $Candidate.Weekly -and ($null -eq $current.Weekly -or $candidateWeeklyObserved -ge $currentWeeklyObserved))
    # A conflict describes the candidate set, not merely its latest row.
    # Never let a larger percentage from an older single source hide it.
    if ($null -ne $Candidate.FiveHour -and $null -ne $Candidate.FiveHour.PSObject.Properties['ScopeConflict'] -and $Candidate.FiveHour.ScopeConflict) { $useCandidateFive = $true }
    if ($null -ne $Candidate.Weekly -and $null -ne $Candidate.Weekly.PSObject.Properties['ScopeConflict'] -and $Candidate.Weekly.ScopeConflict) { $useCandidateWeekly = $true }
    foreach ($windowName in @('FiveHour', 'Weekly')) {
        $oldWindow = $current.$windowName
        $newWindow = $Candidate.$windowName
        if ($null -eq $oldWindow -or $null -eq $newWindow -or $null -eq $oldWindow.ResetsAt -or $null -eq $newWindow.ResetsAt) { continue }
        if ($null -ne $newWindow.PSObject.Properties['ScopeConflict'] -and $newWindow.ScopeConflict) { continue }
        $sameReset = (Get-TokenRaderResetIdentity -WindowMinutes $oldWindow.WindowMinutes -ResetsAt $oldWindow.ResetsAt) -eq
            (Get-TokenRaderResetIdentity -WindowMinutes $newWindow.WindowMinutes -ResetsAt $newWindow.ResetsAt)
        $oldPlan = if ($null -ne $oldWindow.PSObject.Properties['PlanType']) { [string]$oldWindow.PlanType } else { '' }
        $newPlan = if ($null -ne $newWindow.PSObject.Properties['PlanType']) { [string]$newWindow.PlanType } else { '' }
        $samePlan = [string]::IsNullOrWhiteSpace($oldPlan) -or [string]::IsNullOrWhiteSpace($newPlan) -or
            [string]::Equals($oldPlan, $newPlan, [StringComparison]::OrdinalIgnoreCase)
        $oldLimitId = if ($null -ne $oldWindow.PSObject.Properties['LimitId']) { [string]$oldWindow.LimitId } else { '' }
        $newLimitId = if ($null -ne $newWindow.PSObject.Properties['LimitId']) { [string]$newWindow.LimitId } else { '' }
        $sameLimitId = [string]::IsNullOrWhiteSpace($oldLimitId) -or [string]::IsNullOrWhiteSpace($newLimitId) -or
            [string]::Equals($oldLimitId, $newLimitId, [StringComparison]::OrdinalIgnoreCase)
        if ($sameReset -and $samePlan -and $sameLimitId -and [double]$newWindow.UsedPercent -lt [double]$oldWindow.UsedPercent) {
            # Keep the entire earlier observation, not its percentage grafted
            # onto a later timestamp: cost/percentage boundaries stay paired.
            if ($windowName -eq 'FiveHour') { $useCandidateFive = $false } else { $useCandidateWeekly = $false }
        }
    }
    $fiveHour = if ($useCandidateFive) { $Candidate.FiveHour } else { $current.FiveHour }
    $weekly = if ($useCandidateWeekly) { $Candidate.Weekly } else { $current.Weekly }
    $fiveObserved = if ($null -ne $fiveHour -and $null -ne $fiveHour.PSObject.Properties['ObservedAt']) { [DateTimeOffset]$fiveHour.ObservedAt } else { [DateTimeOffset]::MinValue }
    $weeklyObserved = if ($null -ne $weekly -and $null -ne $weekly.PSObject.Properties['ObservedAt']) { [DateTimeOffset]$weekly.ObservedAt } else { [DateTimeOffset]::MinValue }
    $fivePlanType = if ($null -ne $fiveHour -and $null -ne $fiveHour.PSObject.Properties['PlanType']) { [string]$fiveHour.PlanType } else { '' }
    $weeklyPlanType = if ($null -ne $weekly -and $null -ne $weekly.PSObject.Properties['PlanType']) { [string]$weekly.PlanType } else { '' }
    $planType = if ($fiveObserved -ge $weeklyObserved -and -not [string]::IsNullOrWhiteSpace($fivePlanType)) {
        $fivePlanType
    } elseif (-not [string]::IsNullOrWhiteSpace($weeklyPlanType)) {
        $weeklyPlanType
    } elseif (-not [string]::IsNullOrWhiteSpace([string]$Candidate.PlanType)) { [string]$Candidate.PlanType } else { [string]$current.PlanType }
    $script:State.RateLimits = [pscustomobject]@{
        ObservedAt = if ($fiveObserved -gt $weeklyObserved) { $fiveObserved } else { $weeklyObserved }
        PlanType = $planType
        FiveHour = $fiveHour
        Weekly = $weekly
    }
    if ($null -ne $Candidate.PSObject.Properties['QuotaPlanOriginal'] -or
        $null -ne $current.PSObject.Properties['QuotaPlanOriginal']) {
        # Retained display windows and their selection sources must advance
        # together. A rejected candidate cannot become a future plan source.
        $oldRaw = if ($null -ne $current.PSObject.Properties['QuotaPlanOriginal'] -and $null -ne $current.QuotaPlanOriginal) { $current.QuotaPlanOriginal } else { $current }
        $newRaw = if ($null -ne $Candidate.PSObject.Properties['QuotaPlanOriginal'] -and $null -ne $Candidate.QuotaPlanOriginal) { $Candidate.QuotaPlanOriginal } else { $Candidate }
        $mergedRaw = $newRaw.PSObject.Copy()
        $mergedRaw.PSObject.Properties.Remove('QuotaPlanOriginal')
        $mergedRaw.FiveHour = if ($null -eq $fiveHour) { $null } elseif ($useCandidateFive) { $newRaw.FiveHour } else { $oldRaw.FiveHour }
        $mergedRaw.Weekly = if ($null -eq $weekly) { $null } elseif ($useCandidateWeekly) { $newRaw.Weekly } else { $oldRaw.Weekly }
        $mergedRaw.ObservedAt = $script:State.RateLimits.ObservedAt
        $script:State.RateLimits | Add-Member -NotePropertyName QuotaPlanOriginal -NotePropertyValue $mergedRaw -Force
    }
}

function Get-TokenRaderQuotaDiagnostic {
    param($Diagnostics, [Parameter(Mandatory = $true)][string]$WindowName)
    if ($null -eq $Diagnostics) { return $null }
    if ($Diagnostics -is [System.Collections.IDictionary]) {
        if ($Diagnostics.Contains($WindowName)) { return $Diagnostics[$WindowName] }
        return $null
    }
    $property = $Diagnostics.PSObject.Properties[$WindowName]
    if ($null -ne $property) { return $property.Value }
    return $null
}

function Get-TokenRaderQuotaDiagnosticValue {
    param($Diagnostic, [Parameter(Mandatory = $true)][string]$Name, $Default = $null)
    if ($null -eq $Diagnostic) { return $Default }
    if ($Diagnostic -is [System.Collections.IDictionary]) {
        if ($Diagnostic.Contains($Name) -and $null -ne $Diagnostic[$Name]) { return $Diagnostic[$Name] }
        return $Default
    }
    $property = $Diagnostic.PSObject.Properties[$Name]
    if ($null -ne $property -and $null -ne $property.Value) { return $property.Value }
    return $Default
}

function Get-TokenRaderQuotaDiagnosticMessage {
    param($Diagnostic, [string]$Fallback = '')
    $message = [string](Get-TokenRaderQuotaDiagnosticValue -Diagnostic $Diagnostic -Name 'Message' -Default '')
    if (-not [string]::IsNullOrWhiteSpace($message)) { return $message }
    $reasonCode = ([string](Get-TokenRaderQuotaDiagnosticValue -Diagnostic $Diagnostic -Name 'ReasonCode' -Default '')).ToLowerInvariant()
    switch -Regex ($reasonCode) {
        'account|identity|boundary' { return '账号边界不一致，本次不估算' }
        'expired|reset_expired' { return '额度窗口已过期' }
        'window|missing_window' { return '没有可用的额度窗口证据' }
        'pricing|cost' { return '计价证据不完整，暂不可估' }
        'failure|error|exception|timeout' { return '本次更新失败，暂无可用结果' }
        'evidence|delta|calibrat|attribution' { return '缺少可靠的额度变化证据，暂不可估' }
    }
    if (-not [string]::IsNullOrWhiteSpace($Fallback)) { return $Fallback }
    return '缺少可靠证据，暂不可估'
}

function Test-TokenRaderQuotaDiagnosticRetained {
    param($Diagnostic)
    if ($null -eq $Diagnostic) { return $false }
    $retained = Get-TokenRaderQuotaDiagnosticValue -Diagnostic $Diagnostic -Name 'Retained' -Default $false
    if ([bool]$retained) { return $true }
    return ([string](Get-TokenRaderQuotaDiagnosticValue -Diagnostic $Diagnostic -Name 'Status' -Default '') -match '(?i)retain|reuse|沿用')
}

function Get-TokenRaderQuotaDiagnosticAccountIdentity {
    param($Diagnostic, $Result)
    foreach ($candidate in @(
            (Get-TokenRaderQuotaDiagnosticValue -Diagnostic $Diagnostic -Name 'AccountIdentity' -Default ''),
            (Get-TokenRaderQuotaDiagnosticValue -Diagnostic (Get-TokenRaderQuotaDiagnosticValue -Diagnostic $Diagnostic -Name 'Estimate' -Default $null) -Name 'AccountIdentity' -Default ''),
            (Get-TokenRaderQuotaDiagnosticValue -Diagnostic (Get-TokenRaderQuotaDiagnosticValue -Diagnostic $Diagnostic -Name 'Evidence' -Default $null) -Name 'AccountIdentity' -Default ''),
            $(if ($null -ne $Result -and $null -ne $Result.PSObject.Properties['AccountIdentity']) { [string]$Result.AccountIdentity } else { '' })
        )) {
        if (-not [string]::IsNullOrWhiteSpace([string]$candidate)) { return [string]$candidate }
    }
    return ''
}

function Set-QuotaWindowCard {
    param(
        $Window,
        $Estimate,
        [Parameter(Mandatory = $true)]$UsageText,
        [Parameter(Mandatory = $true)]$Progress,
        [Parameter(Mandatory = $true)]$DollarText,
        [Parameter(Mandatory = $true)]$ResetText,
        # Optional for compatibility with existing callers and synthetic UI
        # tests.  The core supplies one diagnostic object per quota window.
        $Diagnostic = $null,
        $WeeklyReference = $null,
        [switch]$NotApplicable
    )

    $referenceText = ''
    $preferReference = $false
    # A failed strict calibration is not evidence that consumption was 1%.
    # Defend at display time too, so an older cached reference cannot leak back.
    $fullStepObserved = $null -ne $WeeklyReference -and
        $null -ne $WeeklyReference.PSObject.Properties['FullStepObserved'] -and [bool]$WeeklyReference.FullStepObserved
    $referenceDelta = $null
    if ($null -ne $WeeklyReference -and $null -ne $WeeklyReference.PSObject.Properties['ActualDeltaPercent'] -and
        $null -ne $WeeklyReference.ActualDeltaPercent) {
        try {
            $referenceDelta = [double]$WeeklyReference.ActualDeltaPercent
            $fullStepObserved = $fullStepObserved -or (-not [double]::IsNaN($referenceDelta) -and -not [double]::IsInfinity($referenceDelta) -and $referenceDelta -ge 1.0)
        } catch { }
    }
    $knownSubPercent = $null -ne $referenceDelta -and -not [double]::IsNaN($referenceDelta) -and
        -not [double]::IsInfinity($referenceDelta) -and $referenceDelta -ge 0 -and $referenceDelta -lt 1.0
    $assumedPercent = $null -ne $WeeklyReference -and
        $null -ne $WeeklyReference.PSObject.Properties['ReferenceAssumptionApplied'] -and
        [bool]$WeeklyReference.ReferenceAssumptionApplied -and $null -eq $referenceDelta
    if ($assumedPercent) {
        # A provisional reference belongs only to the accepted frozen cycle.
        # Never let it survive a newer incompatible display window.
        $referenceWindow = if ($null -ne $WeeklyReference.PSObject.Properties['CycleWindow']) { $WeeklyReference.CycleWindow } else { $null }
        try {
            $assumedPercent = $null -ne $Window -and $null -ne $referenceWindow -and
                [DateTimeOffset]$referenceWindow.ResetsAt -gt [DateTimeOffset]::Now -and
                [string]$WeeklyReference.AccountIdentity -eq [string]$script:State.AccountIdentity -and
                $null -ne $Window.UsedPercent -and $Window.UsedPercent -isnot [bool] -and
                -not [string]::IsNullOrWhiteSpace([string]$Window.UsedPercent) -and
                -not [double]::IsNaN([double]$Window.UsedPercent) -and -not [double]::IsInfinity([double]$Window.UsedPercent) -and
                [double]$Window.UsedPercent -ge [double]$referenceWindow.UsedPercent -and [double]$Window.UsedPercent -le 100 -and
                [string]$referenceWindow.PlanType -eq [string]$Window.PlanType -and
                [int]$referenceWindow.WindowMinutes -eq [int]$Window.WindowMinutes -and
                [string]$referenceWindow.LimitId -eq [string]$Window.LimitId -and
                (Get-TokenRaderResetIdentity -WindowMinutes $referenceWindow.WindowMinutes -ResetsAt $referenceWindow.ResetsAt) -eq
                (Get-TokenRaderResetIdentity -WindowMinutes $Window.WindowMinutes -ResetsAt $Window.ResetsAt) -and
                ($null -eq $Window.PSObject.Properties['ScopeConflict'] -or -not [bool]$Window.ScopeConflict)
        } catch { $assumedPercent = $false }
    }
    if (-not $fullStepObserved -and ($knownSubPercent -or $assumedPercent) -and $null -ne $WeeklyReference -and $null -ne $WeeklyReference.PSObject.Properties['TotalUsd'] -and
        -not [double]::IsNaN([double]$WeeklyReference.TotalUsd) -and
        -not [double]::IsInfinity([double]$WeeklyReference.TotalUsd) -and [double]$WeeklyReference.TotalUsd -gt 0) {
        $referenceText = '周总额度参考≈' + (Format-TokenRaderUsd ([double]$WeeklyReference.TotalUsd)) +
            ' · 本次API消耗×100（按1%折算）'
        if ($null -ne $WeeklyReference.PSObject.Properties['QuotaPricingBasis'] -and
            [string]$WeeklyReference.QuotaPricingBasis -eq 'plan_standard_api_reference') {
            $referenceText = '周套餐折算总额度参考≈' + (Format-TokenRaderUsd ([double]$WeeklyReference.TotalUsd)) +
                ' · 本次套餐折算消耗×100（按1%折算，非账单）'
        }
        if ($assumedPercent) {
            $referenceText = $referenceText.Replace('总额度参考≈', '总额度假设参考≈').Replace('按1%折算', '假设1%折算') +
                ' · 起点缺失，尚未校准；实际百分比增量未知'
        }
        if ([bool]$WeeklyReference.PricingIncomplete) { $referenceText += ' · 计价不完整（部分参考）' }
        $referenceTimes = @('未提供','未提供')
        $referenceTimeFields = @('MeasurementStartedAt','MeasurementEndedAt')
        for ($i = 0; $i -lt 2; $i++) {
            $field = $referenceTimeFields[$i]
            if ($null -ne $WeeklyReference.PSObject.Properties[$field] -and $null -ne $WeeklyReference.$field) {
                try { $referenceTimes[$i] = '{0:MM-dd HH:mm:ss}' -f ([DateTimeOffset]$WeeklyReference.$field).ToLocalTime() } catch { }
            }
        }
        $referenceText += ' · 参考成本统计区间（本地时间） {0} → {1}' -f $referenceTimes[0], $referenceTimes[1]
        $preferReference = $null -ne $WeeklyReference.PSObject.Properties['ActualDeltaPercent'] -and
            $null -ne $WeeklyReference.ActualDeltaPercent -and [double]$WeeklyReference.ActualDeltaPercent -lt 1.0
    }
    $measurementRangeText = ''
    if ($null -ne $WeeklyReference) {
        $measurementRangeText = '本次用量区间：未提供有效起止快照'
        if ($null -ne $referenceDelta -and -not [double]::IsNaN($referenceDelta) -and -not [double]::IsInfinity($referenceDelta) -and $referenceDelta -ge 0 -and
            $null -ne $WeeklyReference.PSObject.Properties['MeasurementStartUsedPercent'] -and $null -ne $WeeklyReference.MeasurementStartUsedPercent -and
            $null -ne $WeeklyReference.PSObject.Properties['MeasurementEndUsedPercent'] -and $null -ne $WeeklyReference.MeasurementEndUsedPercent) {
            $measurementRangeText = '本次用量区间 {0:0.####}% → {1:0.####}% · 区间 {2:0.####}%' -f
                ([double]$WeeklyReference.MeasurementStartUsedPercent), ([double]$WeeklyReference.MeasurementEndUsedPercent), $referenceDelta
        }
    }

    if ($NotApplicable) {
        $UsageText.Text = '不适用'
        $Progress.Value = 0
        $DollarText.Text = '本账号无 5 小时限制（人工确认）'
        $ResetText.Text = ''
        return
    }

    if ($null -ne $Window -and $null -ne $Window.PSObject.Properties['LimitId'] -and
        [string]$Window.LimitId -and [string]$Window.LimitId -ine 'codex') {
        $Window=$null
        $Estimate=$null
    }
    if ($null -ne $Window -and $null -ne $Window.PSObject.Properties['ScopeConflict'] -and [bool]$Window.ScopeConflict) {
        $selectionMissing = $null -ne $Window.PSObject.Properties['ScopeConflictReason'] -and [string]$Window.ScopeConflictReason -eq 'selected_plan_missing'
        $UsageText.Text = if ($selectionMissing) { '暂无' } else { '来源冲突' }
        $Progress.Value = 0
        $detail = if ($null -ne $Window.PSObject.Properties['ConflictDescription']) { [string]$Window.ConflictDescription } else { '检测到多个计划的额度快照，无法确认当前来源' }
        $DollarText.Text = if ($referenceText) { $referenceText + ' · 严格校准：不可估 · ' + $detail } else { '美金额度：不可估 · ' + $detail }
        $ResetText.Text = if ($selectionMissing) { '未提供所选套餐窗口' } elseif ($null -ne $Window.ResetsAt) { '重置 {0:MM-dd HH:mm}' -f $Window.ResetsAt } else { '' }
        return
    }
    $usingPreviousSnapshot = $false
    if ($null -eq $Window -and $null -ne $Estimate -and
        $null -ne $Estimate.PSObject.Properties['EndUsedPercent'] -and
        $null -ne $Estimate.PSObject.Properties['ResetsAt'] -and $null -ne $Estimate.ResetsAt -and
        [DateTimeOffset]$Estimate.ResetsAt -gt [DateTimeOffset]::Now) {
        # A missing refresh snapshot must not hide a retained, unexpired estimate.
        $Window = [pscustomobject]@{UsedPercent=$Estimate.EndUsedPercent;ResetsAt=$Estimate.ResetsAt;WindowMinutes=$Estimate.WindowMinutes}
        $usingPreviousSnapshot = $true
    }
    $windowExpired = $null -ne $Window -and $null -ne $Window.ResetsAt -and
        [DateTimeOffset]$Window.ResetsAt -le [DateTimeOffset]::Now
    if ($null -eq $Window -or $windowExpired) {
        $UsageText.Text = '暂无'
        $Progress.Value = 0
        $reason = Get-TokenRaderQuotaDiagnosticMessage -Diagnostic $Diagnostic -Fallback '暂无当前窗口'
        $DollarText.Text = if ($referenceText) { $referenceText + ' · 严格校准：不可估 · ' + $reason } else { '美金额度：不可估 · ' + $reason }
        $ResetText.Text = '暂无当前窗口'
        return
    }
    $validPercent = $null -ne $Window.PSObject.Properties['UsedPercent'] -and $null -ne $Window.UsedPercent
    if ($validPercent) {
        try { $percentValue = [double]$Window.UsedPercent; $validPercent = -not [double]::IsNaN($percentValue) -and -not [double]::IsInfinity($percentValue) -and $percentValue -ge 0 -and $percentValue -le 100 }
        catch { $validPercent = $false }
    }
    if (-not $validPercent) {
        $UsageText.Text = '暂无'
        $Progress.Value = 0
        $DollarText.Text = if ($referenceText) { $referenceText + ' · 严格校准：不可估 · 当前窗口缺少有效百分比' } else { '美金额度：不可估 · 当前窗口缺少有效百分比' }
        $ResetText.Text = if ($null -ne $Window.ResetsAt) { ('重置 {0:MM-dd HH:mm}' -f $Window.ResetsAt) } else { '暂无当前窗口' }
        return
    }
    $UsageText.Text = ('{0:0.####}%' -f $percentValue)
    $Progress.Value = [Math]::Max(0, [Math]::Min(100, [double]$Window.UsedPercent))
    $ResetText.Text = if ($null -ne $Window.ResetsAt) { ('重置 {0:MM-dd HH:mm}' -f $Window.ResetsAt) } else { ('{0} 分钟窗口' -f $Window.WindowMinutes) }
    if ($null -ne $Estimate -and -not $preferReference) {
        $currentPercent = [double]$Window.UsedPercent
        $sourceLabel = if ([string]$Estimate.EstimateSource -eq 'snapshot_delta_usd_estimate') { '快照区间API成本/实际用量增量' } else { '额度快照API成本/用量增量' }
        $planReference = $null -ne $Estimate.PSObject.Properties['QuotaPricingBasis'] -and
            [string]$Estimate.QuotaPricingBasis -eq 'plan_standard_api_reference'
        if ($planReference) { $sourceLabel = '快照区间套餐折算成本/实际用量增量（非账单）' }
        $identityLabel = if ([bool]$Estimate.IdentityComplete) { '' } else { ' · 请求级去重不完整' }
        # This is the frozen calibration range, not the newer card percentage.
        $calibrationPercents = @('未提供','未提供')
        $calibrationPercentFields = @('StartUsedPercent','CalibrationEndUsedPercent')
        for ($i = 0; $i -lt 2; $i++) {
            $field = $calibrationPercentFields[$i]
            if ($null -ne $Estimate.PSObject.Properties[$field] -and $null -ne $Estimate.$field) {
                try {
                    $value = [double]$Estimate.$field
                    if (-not [double]::IsNaN($value) -and -not [double]::IsInfinity($value) -and $value -ge 0 -and $value -le 100) {
                        $calibrationPercents[$i] = '{0:0.####}%' -f $value
                    }
                } catch { }
            }
        }
        $startLabel = ' · 校准区间 {0} → {1} · 校准增量 +{2:0.####}%' -f $calibrationPercents[0], $calibrationPercents[1], ([double]$Estimate.EffectiveDeltaPercent)
        $historyLabel = if ($null -ne $Estimate.PSObject.Properties['HistoryLookbackApplied'] -and [bool]$Estimate.HistoryLookbackApplied) { ' · 已回查本窗口历史完整步长' } else { '' }
        if ($null -ne $Estimate.PSObject.Properties['ManualServiceTierApplied'] -and [bool]$Estimate.ManualServiceTierApplied) {
            $historyLabel += ' · 模式经人工确认'
        }
        if ($null -ne $Estimate.PSObject.Properties['ReferencePricingApplied'] -and [bool]$Estimate.ReferencePricingApplied) {
            $historyLabel += ' · 未知模式按普通价参考'
        }
        $estimateStateLabel = if (Test-TokenRaderQuotaDiagnosticRetained -Diagnostic $Diagnostic) {
            '沿用上次结果'
        } else { '本次更新' }
        $diagnosticMessage = [string](Get-TokenRaderQuotaDiagnosticValue -Diagnostic $Diagnostic -Name 'Message' -Default '')
        $diagnosticLabel = if ([string]::IsNullOrWhiteSpace($diagnosticMessage)) {
            ' · ' + $estimateStateLabel
        } elseif ($diagnosticMessage -eq $estimateStateLabel) {
            ' · ' + $estimateStateLabel
        } else {
            ' · ' + $estimateStateLabel + ' · ' + $diagnosticMessage
        }
        $DollarText.Text = ('当前用量 {0:0.####}% · 反推总额度≈{1} · 比例外推已用≈{2} · 比例外推剩余≈{3}{4}{5} · 来源：{6}{7}' -f
            $currentPercent,
            (Format-TokenRaderUsd ([double]$Estimate.TotalUsd)),
            (Format-TokenRaderUsd ([double]$Estimate.TotalUsd * $currentPercent / 100.0)),
            (Format-TokenRaderUsd ([double]$Estimate.TotalUsd * [Math]::Max(0.0, 100.0 - $currentPercent) / 100.0)),
            $startLabel,
            $historyLabel,
            $sourceLabel,
            ($identityLabel + $diagnosticLabel))
        if ($planReference) { $DollarText.Text = $DollarText.Text.Replace('反推总额度≈', '套餐折算总额度参考≈') }
        if ($usingPreviousSnapshot) { $DollarText.Text += ' · 沿用最近有效快照，正在更新' }
        $calibrationTimes = @('未提供','未提供')
        $calibrationTimeFields = @('CalibrationStartObservedAt','CalibrationEndObservedAt')
        for ($i = 0; $i -lt 2; $i++) {
            $field = $calibrationTimeFields[$i]
            if ($null -ne $Estimate.PSObject.Properties[$field] -and $null -ne $Estimate.$field) {
                try { $calibrationTimes[$i] = '{0:MM-dd HH:mm:ss}' -f ([DateTimeOffset]$Estimate.$field).ToLocalTime() } catch { }
            }
        }
        $DollarText.Text += ' · 统计区间（本地时间，起点不含/终点包含） {0} → {1}' -f $calibrationTimes[0], $calibrationTimes[1]
        if ($null -ne $Window.PSObject.Properties['PlanSelectionApplied'] -and [bool]$Window.PlanSelectionApplied) {
            $DollarText.Text += ' · 已确认套餐：' + [string]$Window.PlanType
        }
    } else {
        if ($referenceText -and $preferReference -and $null -ne $Estimate) {
            $DollarText.Text = $referenceText + ' · 本次周增量不足1个百分点；既有冻结校准未用于此参考'
        } else {
            $reason = Get-TokenRaderQuotaDiagnosticMessage -Diagnostic $Diagnostic -Fallback '尚无有效估算结果'
            if ($fullStepObserved) {
                $stepText = if ($null -ne $referenceDelta -and $referenceDelta -ge 1.0) { '本次周增量已达 {0:0.####}%' -f $referenceDelta } else { '本次已观察到完整周增量' }
                $reason = $stepText + '；等待同边界校准，不再按1%折算 · ' + $reason
            }
            $DollarText.Text = if ($referenceText) { $referenceText + ' · 严格校准：不可估 · ' + $reason } else { '美金额度：不可估 · ' + $reason }
        }
    }
    if ($measurementRangeText) { $DollarText.Text += ' · ' + $measurementRangeText }
}

function Update-TokenRaderQuotaPlanLabel {
    # Automatic plan identification is presentation-only.  Trust only the
    # already accepted regular-pool windows in State.RateLimits; never look up
    # auth/account data or infer a plan from model names or timestamps.
    if ($null -eq $script:QuotaPlanButton) { return }

    $manualPlan = if ($script:State -is [System.Collections.IDictionary] -and $script:State.Contains('QuotaPlanSelection')) {
        [string]$script:State['QuotaPlanSelection']
    } elseif ($null -ne $script:State.PSObject.Properties['QuotaPlanSelection']) {
        [string]$script:State.QuotaPlanSelection
    } else { '' }
    if (-not [string]::IsNullOrWhiteSpace($manualPlan)) {
        # Keep the existing confirmed-selection label exactly as before.
        $script:QuotaPlanButton.Content = '当前套餐：' + $manualPlan + '（已确认）…'
        return
    }

    $rateLimits = if ($script:State -is [System.Collections.IDictionary] -and $script:State.Contains('RateLimits')) {
        $script:State['RateLimits']
    } elseif ($null -ne $script:State.PSObject.Properties['RateLimits']) {
        $script:State.RateLimits
    } else { $null }
    if ($null -eq $rateLimits) {
        $script:QuotaPlanButton.Content = '当前套餐：自动识别（暂无有效窗口）'
        return
    }

    $acceptedWindows = New-Object System.Collections.ArrayList
    foreach ($windowName in @('FiveHour', 'Weekly')) {
        if ($windowName -eq 'FiveHour' -and $script:State.ContainsKey('FiveHourNotApplicable') -and $script:State.FiveHourNotApplicable) { continue }
        $windowProperty = $rateLimits.PSObject.Properties[$windowName]
        if ($null -eq $windowProperty -or $null -eq $windowProperty.Value) { continue }
        $window = $windowProperty.Value

        # Older accepted snapshots may omit LimitId; if present, the window
        # (or its parent metadata) must identify the regular Codex pool.
        $limitId = if ($null -ne $window.PSObject.Properties['LimitId'] -and
            -not [string]::IsNullOrWhiteSpace([string]$window.LimitId)) {
            [string]$window.LimitId
        } elseif ($null -ne $rateLimits.PSObject.Properties['LimitId']) {
            [string]$rateLimits.LimitId
        } else { '' }
        if (-not [string]::IsNullOrWhiteSpace($limitId) -and $limitId -ine 'codex') { continue }

        # A window without a verifiable active reset boundary is not enough to
        # identify today's plan. Expired and malformed windows are ignored.
        $resetProperty = $window.PSObject.Properties['ResetsAt']
        if ($null -eq $resetProperty -or $null -eq $resetProperty.Value) { continue }
        try { if ([DateTimeOffset]$resetProperty.Value -le [DateTimeOffset]::Now) { continue } }
        catch { continue }
        [void]$acceptedWindows.Add([pscustomobject]@{
            Window = $window
            WindowName = $windowName
            LimitId = $limitId
        })
    }

    if ($acceptedWindows.Count -eq 0) {
        $script:QuotaPlanButton.Content = '当前套餐：自动识别（暂无有效窗口）'
        return
    }

    $planNames = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    $windowPlanNames = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    $hasConflict = $false
    foreach ($acceptedEntry in @($acceptedWindows.ToArray())) {
        $window = $acceptedEntry.Window
        $windowPlan = if ($null -ne $window.PSObject.Properties['PlanType']) { ([string]$window.PlanType).Trim() } else { '' }
        if (-not [string]::IsNullOrWhiteSpace($windowPlan)) {
            [void]$planNames.Add($windowPlan)
            [void]$windowPlanNames.Add($windowPlan)
        }

        if ($null -ne $window.PSObject.Properties['ScopeConflict'] -and [bool]$window.ScopeConflict) {
            $hasConflict = $true
            if ($null -ne $window.PSObject.Properties['ConflictPlans']) {
                foreach ($conflictPlan in @($window.ConflictPlans)) {
                    $name = ([string]$conflictPlan -replace '[\r\n\t]+', ' ').Trim()
                    if ($name.Length -gt 48) { $name = $name.Substring(0, 47) + '…' }
                    if (-not [string]::IsNullOrWhiteSpace($name)) { [void]$planNames.Add($name) }
                }
            }
            # ConflictPlans is the production summary.  Older/synthetic
            # snapshots may carry only ScopeCandidates, so use candidates in
            # the same window, cycle and pool as an explicit conflict source.
            if ($null -ne $window.PSObject.Properties['ScopeCandidates']) {
                foreach ($candidate in @($window.ScopeCandidates)) {
                    if ($null -eq $candidate) { continue }
                    $candidateKind = if ($null -ne $candidate.PSObject.Properties['WindowKind']) { [string]$candidate.WindowKind } else { '' }
                    if ($candidateKind -and $candidateKind -ine [string]$acceptedEntry.WindowName) { continue }
                    $candidatePool = if ($null -ne $candidate.PSObject.Properties['LimitId']) { [string]$candidate.LimitId } else { [string]$acceptedEntry.LimitId }
                    if ($candidatePool -and $candidatePool -ine 'codex') { continue }
                    $baseResetIdentity = if ($null -ne $window.PSObject.Properties['ResetIdentity']) { [string]$window.ResetIdentity } else { '' }
                    $candidateResetIdentity = if ($null -ne $candidate.PSObject.Properties['ResetIdentity']) { [string]$candidate.ResetIdentity } else { '' }
                    if ($baseResetIdentity -and $candidateResetIdentity -and $baseResetIdentity -ne $candidateResetIdentity) { continue }
                    $baseMinutes = if ($null -ne $window.PSObject.Properties['WindowMinutes']) { [int]$window.WindowMinutes } else { 0 }
                    if ($baseMinutes -gt 0 -and $null -ne $candidate.PSObject.Properties['WindowMinutes'] -and
                        [int]$candidate.WindowMinutes -ne $baseMinutes) { continue }
                    $candidatePlan = if ($null -ne $candidate.PSObject.Properties['PlanType']) { ([string]$candidate.PlanType).Trim() } else { '' }
                    if (-not [string]::IsNullOrWhiteSpace($candidatePlan)) {
                        $candidatePlan = $candidatePlan -replace '[\r\n\t]+', ' '
                        if ($candidatePlan.Length -gt 48) { $candidatePlan = $candidatePlan.Substring(0, 47) + '…' }
                        [void]$planNames.Add($candidatePlan)
                    }
                }
            }
        }
    }

    # Different accepted windows can straddle a plan transition even when
    # neither individual window reports a same-cycle conflict.  Do not pick
    # whichever observation happens to be newest and call it the account plan.
    if ($windowPlanNames.Count -gt 1) { $hasConflict = $true }
    $plans = @($planNames | Sort-Object)
    if ($hasConflict) {
        $conflictLabel = if ($plans.Count -gt 0) { '（自动：' + ($plans -join ' / ') + '）' } else { '（自动）' }
        $script:QuotaPlanButton.Content = '当前套餐：识别冲突' + $conflictLabel
        return
    }
    if ($plans.Count -eq 0) {
        $script:QuotaPlanButton.Content = '当前套餐：自动识别（套餐标识缺失）'
        return
    }

    $rawPlan = ($plans[0] -replace '[\r\n\t]+', ' ').Trim()
    if ($rawPlan.Length -gt 48) { $rawPlan = $rawPlan.Substring(0, 47) + '…' }
    $displayPlan = switch ($rawPlan.ToLowerInvariant()) {
        'free' { 'Free（free，自动）' }
        'go' { 'Go（go，自动）' }
        'plus' { 'Plus（plus，自动）' }
        'team' { 'Business（team，自动）' }
        'business' { 'Business（business，自动）' }
        'enterprise' { 'Enterprise（enterprise，自动）' }
        'edu' { 'Education（edu，自动）' }
        'pro' { 'Pro（pro；档位未提供，自动）' }
        default { $rawPlan + '（自动）' }
    }
    $script:QuotaPlanButton.Content = '当前套餐：' + $displayPlan
}

function Update-QuotaCards {
    param([switch]$DisplayOnly)
    $rateLimits = $script:State.RateLimits
    Update-TokenRaderQuotaPlanLabel
    # Keep state aligned with what is rendered: an expired estimate must not
    # remain available for a later transient refresh or account switch. A
    # display-only choice leaves all frozen evidence untouched.
    if (-not $DisplayOnly) {
        try {
            Retain-TokenRaderQuotaEstimatesForCurrentWindow `
                -RateLimits $rateLimits `
                -AccountIdentity $(if ($script:State.ContainsKey('AccountIdentity')) { [string]$script:State.AccountIdentity } else { '' })
        } catch { }
    }
    $estimates = $script:State.QuotaEstimates
    $diagnostics = if ($script:State.ContainsKey('QuotaDiagnostics')) { $script:State.QuotaDiagnostics } else { $null }
    $fiveWindow = if ($null -ne $rateLimits) { $rateLimits.FiveHour } else { $null }
    $weeklyWindow = if ($null -ne $rateLimits) { $rateLimits.Weekly } else { $null }
    $fiveEstimate = if ($null -ne $estimates -and
        (Test-TokenRaderQuotaEstimateMatchesWindow -Estimate $estimates.FiveHour -Window $fiveWindow)) {
        $estimates.FiveHour
    } else { $null }
    $weeklyEstimate = if ($null -ne $estimates -and
        (Test-TokenRaderQuotaEstimateMatchesWindow -Estimate $estimates.Weekly -Window $weeklyWindow)) {
        $estimates.Weekly
    } else { $null }
    Set-QuotaWindowCard -Window $fiveWindow -Estimate $fiveEstimate -Diagnostic (Get-TokenRaderQuotaDiagnostic -Diagnostics $diagnostics -WindowName 'FiveHour') `
        -NotApplicable:($script:State.ContainsKey('FiveHourNotApplicable') -and [bool]$script:State.FiveHourNotApplicable) `
        -UsageText $script:FiveHourUsageText -Progress $script:FiveHourProgress -DollarText $script:FiveHourDollarText -ResetText $script:FiveHourResetText
    $weeklyReference = if ($script:State.ContainsKey('WeeklyReferenceEstimate')) { $script:State.WeeklyReferenceEstimate } else { $null }
    Set-QuotaWindowCard -Window $weeklyWindow -Estimate $weeklyEstimate -WeeklyReference $weeklyReference -Diagnostic (Get-TokenRaderQuotaDiagnostic -Diagnostics $diagnostics -WindowName 'Weekly') `
        -UsageText $script:WeeklyUsageText -Progress $script:WeeklyProgress -DollarText $script:WeeklyDollarText -ResetText $script:WeeklyResetText
    $script:QuotaEstimateHintText.Text = [string]$script:State.QuotaCalibrationMessage
    if ($script:State.ContainsKey('FiveHourNotApplicable') -and $script:State.FiveHourNotApplicable) {
        $script:QuotaEstimateHintText.Text = '5 小时限制已按人工确认设为不适用。' + (Get-TokenRaderQuotaDiagnosticMessage -Diagnostic (Get-TokenRaderQuotaDiagnostic -Diagnostics $diagnostics -WindowName 'Weekly') -Fallback '周额度仍按实际日志证据计算。')
    }
}

function Update-TokenRaderWeeklyReferenceFromResult {
    param([Parameter(Mandatory = $true)]$Result)
    # This is a display-only 1% yardstick for the current measurement. It is
    # never placed in QuotaEstimates or used as a frozen calibration endpoint.
    # Once a full step is observed, retain the delta for diagnostics, not a
    # fabricated 1% dollar value. Strict failure must not reopen that fallback.
    # With explicit user approval, a missing START may show a labelled
    # hypothesis, never a measured delta or a replacement for strict evidence.
    if ($null -eq $script:State.IntervalBaseline) { return }
    $currentAccount = if ($script:State.ContainsKey('AccountIdentity')) { [string]$script:State.AccountIdentity } else { '' }
    $baselineAccount = if ($null -ne $script:State.IntervalBaseline.PSObject.Properties['AccountIdentity']) {
        [string]$script:State.IntervalBaseline.AccountIdentity
    } else { '' }
    if ($null -ne $Result.PSObject.Properties['AccountIdentity']) {
        if (-not [string]::Equals([string]$Result.AccountIdentity, $currentAccount, [StringComparison]::Ordinal) -or
            (-not [string]::IsNullOrWhiteSpace($baselineAccount) -and
                [string]::IsNullOrWhiteSpace($currentAccount) -and [string]::IsNullOrWhiteSpace([string]$Result.AccountIdentity))) { return }
    } elseif (-not [string]::Equals($baselineAccount, $currentAccount, [StringComparison]::Ordinal)) { return }

    # Account ownership is checked before ANY mutation, including rejecting a
    # zero/invalid cost. A late foreign result cannot erase the current value.
    $priorFullStepReference = $null
    if ($script:State.ContainsKey('WeeklyReferenceEstimate') -and $null -ne $script:State.WeeklyReferenceEstimate) {
        $prior = $script:State.WeeklyReferenceEstimate
        if ($null -ne $prior.PSObject.Properties['FullStepObserved'] -and [bool]$prior.FullStepObserved -and
            [string]$prior.AccountIdentity -eq $currentAccount) { $priorFullStepReference = $prior }
    }
    if ($null -eq $Result.PSObject.Properties['TotalCost'] -or
        $null -eq $Result.TotalCost) { $script:State.WeeklyReferenceEstimate = $priorFullStepReference; return }
    try { $cost = [double]$Result.TotalCost } catch { $script:State.WeeklyReferenceEstimate = $priorFullStepReference; return }
    $quotaBasis = if ($null -ne $Result.PSObject.Properties['QuotaPricingBasis']) { [string]$Result.QuotaPricingBasis } else { 'api_equivalent' }
    if ($quotaBasis -eq 'plan_standard_api_reference') {
        if ($null -eq $Result.PSObject.Properties['PlanNormalizedTotalCost'] -or
            $null -eq $Result.PlanNormalizedTotalCost) { $script:State.WeeklyReferenceEstimate = $priorFullStepReference; return }
        try { $cost = [double]$Result.PlanNormalizedTotalCost } catch { $script:State.WeeklyReferenceEstimate = $priorFullStepReference; return }
    }
    if ([double]::IsNaN($cost) -or [double]::IsInfinity($cost) -or $cost -le 0 -or
        [double]::IsInfinity($cost * 100.0)) { $script:State.WeeklyReferenceEstimate = $priorFullStepReference; return }

    $startLimits = if ($null -ne $Result.PSObject.Properties['StartRateLimits']) { $Result.StartRateLimits } else { $null }
    if ($null -eq $startLimits -and [string]::Equals($baselineAccount,$currentAccount,[StringComparison]::Ordinal)) {
        # A present-but-null result property must not mask a frozen baseline.
        # Do not substitute live UI snapshots or an explicitly rejected window.
        $startLimits = if ($null -ne $script:State.IntervalBaseline.PSObject.Properties['StartRateLimits']) { $script:State.IntervalBaseline.StartRateLimits } else { $null }
        if ($null -eq $startLimits -and $null -ne $script:State.IntervalBaseline.PSObject.Properties['RateLimits']) { $startLimits = $script:State.IntervalBaseline.RateLimits }
    }
    $endLimits = if ($null -ne $Result.PSObject.Properties['EndRateLimits']) { $Result.EndRateLimits } else { $null }
    if ($null -eq $endLimits -and $null -ne $Result.PSObject.Properties['RateLimits']) { $endLimits = $Result.RateLimits }
    $start = if ($null -ne $startLimits -and $null -ne $startLimits.PSObject.Properties['Weekly']) { $startLimits.Weekly } else { $null }
    $end = if ($null -ne $endLimits -and $null -ne $endLimits.PSObject.Properties['Weekly']) { $endLimits.Weekly } else { $null }
    $delta = $null
    $startPercent = $null
    $endPercent = $null
    $sameReset = $false
    if ($null -ne $start -and $null -ne $end -and
        $null -ne $start.PSObject.Properties['ResetsAt'] -and $null -ne $end.PSObject.Properties['ResetsAt'] -and
        $null -ne $start.ResetsAt -and $null -ne $end.ResetsAt -and
        $null -ne $start.PSObject.Properties['WindowMinutes'] -and $null -ne $end.PSObject.Properties['WindowMinutes']) {
        try {
            $startReset = Get-TokenRaderResetIdentity -WindowMinutes ([int]$start.WindowMinutes) -ResetsAt $start.ResetsAt
            $endReset = Get-TokenRaderResetIdentity -WindowMinutes ([int]$end.WindowMinutes) -ResetsAt $end.ResetsAt
            $sameReset = [int]$start.WindowMinutes -ge 9000 -and [int]$start.WindowMinutes -le 11520 -and [int]$end.WindowMinutes -eq [int]$start.WindowMinutes -and
                -not [string]::IsNullOrWhiteSpace($startReset) -and $startReset -eq $endReset
        } catch { }
    }
    if ($null -ne $start -and $null -ne $end -and
        $null -ne $start.PSObject.Properties['UsedPercent'] -and $null -ne $end.PSObject.Properties['UsedPercent'] -and
        $null -ne $start.UsedPercent -and $null -ne $end.UsedPercent -and
        $null -ne $start.PSObject.Properties['ResetsAt'] -and $null -ne $end.PSObject.Properties['ResetsAt'] -and
        $null -ne $start.ResetsAt -and $null -ne $end.ResetsAt -and
        $sameReset -and [string]::Equals($baselineAccount,$currentAccount,[StringComparison]::Ordinal) -and
        ($null -ne $start.PSObject.Properties['PlanType'] -and $null -ne $end.PSObject.Properties['PlanType'] -and
            -not [string]::IsNullOrWhiteSpace([string]$start.PlanType) -and [string]$start.PlanType -eq [string]$end.PlanType) -and
        ($null -eq $start.PSObject.Properties['ScopeConflict'] -or -not [bool]$start.ScopeConflict) -and
        ($null -eq $end.PSObject.Properties['ScopeConflict'] -or -not [bool]$end.ScopeConflict) -and
        ($null -eq $start.PSObject.Properties['LimitId'] -or [string]::IsNullOrWhiteSpace([string]$start.LimitId) -or [string]$start.LimitId -ieq 'codex') -and
        ($null -eq $end.PSObject.Properties['LimitId'] -or [string]::IsNullOrWhiteSpace([string]$end.LimitId) -or [string]$end.LimitId -ieq 'codex') -and
        ($(if ($null -ne $start.PSObject.Properties['LimitId']) { [string]$start.LimitId } else { '' }) -eq
            $(if ($null -ne $end.PSObject.Properties['LimitId']) { [string]$end.LimitId } else { '' }))) {
        try {
            if ($start.UsedPercent -is [bool] -or $end.UsedPercent -is [bool] -or
                [string]::IsNullOrWhiteSpace([string]$start.UsedPercent) -or [string]::IsNullOrWhiteSpace([string]$end.UsedPercent)) { throw 'Invalid percentage' }
            $startPercent = [double]$start.UsedPercent
            $endPercent = [double]$end.UsedPercent
            if (-not [double]::IsNaN($startPercent) -and -not [double]::IsInfinity($startPercent) -and
                -not [double]::IsNaN($endPercent) -and -not [double]::IsInfinity($endPercent) -and
                $startPercent -ge 0 -and $startPercent -le 100 -and $endPercent -ge 0 -and $endPercent -le 100 -and $endPercent -ge $startPercent) {
                $delta = $endPercent - $startPercent
            }
        } catch { }
    }
    $pricingComplete = if ($null -ne $Result.PSObject.Properties['PricingComplete']) { [bool]$Result.PricingComplete } elseif ($null -ne $Result.PSObject.Properties['CostComplete']) { [bool]$Result.CostComplete } else { $false }
    if ($quotaBasis -eq 'plan_standard_api_reference') {
        $pricingComplete = $null -ne $Result.PSObject.Properties['PlanPricingComplete'] -and [bool]$Result.PlanPricingComplete
    }
    $fullStepObserved = $null -ne $delta -and $delta -ge 1.0
    $previousReference = if ($script:State.ContainsKey('WeeklyReferenceEstimate')) { $script:State.WeeklyReferenceEstimate } else { $null }
    # A transient omitted snapshot must not reopen the 1% fallback after a
    # complete step. Only explicit cycle changes or a new measurement reset it.
    $cycleWindow = $end
    if ($null -ne $previousReference -and $null -ne $previousReference.PSObject.Properties['FullStepObserved'] -and
        [bool]$previousReference.FullStepObserved -and [string]$previousReference.AccountIdentity -eq $currentAccount -and
        [string]$previousReference.QuotaPricingBasis -eq $quotaBasis) {
        $sameCycle = $true
        $priorWindow = if ($null -ne $previousReference.PSObject.Properties['CycleWindow']) { $previousReference.CycleWindow } else { $null }
        if ($null -ne $priorWindow -and $null -ne $end) {
            foreach ($field in @('ResetsAt','PlanType','WindowMinutes','LimitId')) {
                if ($null -ne $priorWindow.PSObject.Properties[$field] -and $null -ne $end.PSObject.Properties[$field] -and
                    $null -ne $priorWindow.$field -and $null -ne $end.$field -and $priorWindow.$field -ne $end.$field) {
                    $sameCycle = $false; break
                }
            }
        }
        if ($sameCycle) {
            $fullStepObserved = $true
            if ($null -eq $cycleWindow) { $cycleWindow = $priorWindow }
        }
    }
    $referenceAssumptionApplied = $false
    if (-not $fullStepObserved -and $null -eq $delta -and $null -eq $start -and $null -ne $end -and
        [string]::Equals($baselineAccount,$currentAccount,[StringComparison]::Ordinal)) {
        # Missing data is not contradictory data. Only a valid current regular
        # window permits this hypothesis; never relax plan/pool/reset conflicts.
        try {
            $referenceAssumptionApplied = $null -ne $end.UsedPercent -and $end.UsedPercent -isnot [bool] -and
                -not [string]::IsNullOrWhiteSpace([string]$end.UsedPercent) -and
                -not [double]::IsNaN([double]$end.UsedPercent) -and -not [double]::IsInfinity([double]$end.UsedPercent) -and
                [double]$end.UsedPercent -ge 0 -and [double]$end.UsedPercent -le 100 -and
                [int]$end.WindowMinutes -ge 9000 -and [int]$end.WindowMinutes -le 11520 -and
                -not [string]::IsNullOrWhiteSpace([string]$end.PlanType) -and [string]$end.LimitId -ieq 'codex' -and
                $null -ne $end.ObservedAt -and $null -ne $end.ResetsAt -and
                [DateTimeOffset]$end.ResetsAt -gt [DateTimeOffset]::Now -and
                [DateTimeOffset]$end.ResetsAt -gt [DateTimeOffset]$end.ObservedAt -and
                ($null -eq $end.PSObject.Properties['ScopeConflict'] -or -not [bool]$end.ScopeConflict)
        } catch { $referenceAssumptionApplied = $false }
    }
    $script:State.WeeklyReferenceEstimate = [pscustomobject]@{
        TotalUsd = if ($fullStepObserved -or ($null -eq $delta -and -not $referenceAssumptionApplied)) { $null } else { $cost * 100.0 }
        ReferenceAssumptionApplied = $referenceAssumptionApplied
        ActualDeltaPercent = $delta
        MeasurementStartUsedPercent = if ($null -ne $delta) { $startPercent } else { $null }
        MeasurementEndUsedPercent = if ($null -ne $delta) { $endPercent } else { $null }
        FullStepObserved = $fullStepObserved
        CycleWindow = $cycleWindow
        PricingIncomplete = -not $pricingComplete
        AccountIdentity = $currentAccount
        QuotaPricingBasis = $quotaBasis
        MeasurementStartedAt = if ($null -ne $Result.PSObject.Properties['StartedAt']) { $Result.StartedAt } elseif ($null -ne $script:State.IntervalBaseline.PSObject.Properties['StartedAt']) { $script:State.IntervalBaseline.StartedAt } else { $null }
        MeasurementEndedAt = if ($null -ne $Result.PSObject.Properties['EndedAt']) { $Result.EndedAt } else { $null }
    }
}

function Test-TokenRaderQuotaEstimateMatchesWindow {
    param($Estimate, $Window)
    if ($null -ne $Estimate -and $null -ne $Estimate.PSObject.Properties['LimitId'] -and
        [string]$Estimate.LimitId -and [string]$Estimate.LimitId -ine 'codex') { return $false }
    if ($null -ne $Window -and $null -ne $Window.PSObject.Properties['ScopeConflict'] -and [bool]$Window.ScopeConflict) { return $false }
    if ($null -eq $Estimate) { return $false }
    if ($null -ne $Estimate.PSObject.Properties['ResetsAt'] -and $null -ne $Estimate.ResetsAt -and
        [DateTimeOffset]$Estimate.ResetsAt -le [DateTimeOffset]::Now) { return $false }
    # A transient result may omit rate_limits entirely. The estimate belongs
    # to the current measurement generation, so retain it until a concrete
    # incompatible window is observed.
    if ($null -eq $Window) { return $true }
    if ($null -ne $Window.ResetsAt -and [DateTimeOffset]$Window.ResetsAt -le [DateTimeOffset]::Now) { return $false }
    if ($null -ne $Estimate.PSObject.Properties['WindowMinutes'] -and
        [int]$Estimate.WindowMinutes -ne [int]$Window.WindowMinutes) { return $false }
    if ($null -ne $Estimate.PSObject.Properties['LimitId'] -and
        $null -ne $Window.PSObject.Properties['LimitId'] -and
        -not [string]::IsNullOrWhiteSpace([string]$Estimate.LimitId) -and
        -not [string]::IsNullOrWhiteSpace([string]$Window.LimitId) -and
        -not [string]::Equals([string]$Estimate.LimitId, [string]$Window.LimitId, [StringComparison]::OrdinalIgnoreCase)) {
        return $false
    }
    if ($null -ne $Estimate.PSObject.Properties['PlanType'] -and
        -not [string]::IsNullOrWhiteSpace([string]$Estimate.PlanType) -and
        $null -ne $Window.PSObject.Properties['PlanType'] -and
        -not [string]::IsNullOrWhiteSpace([string]$Window.PlanType) -and
        -not [string]::Equals([string]$Estimate.PlanType, [string]$Window.PlanType, [StringComparison]::OrdinalIgnoreCase)) {
        return $false
    }
    if ($null -ne $Estimate.PSObject.Properties['ResetsAt'] -and $null -ne $Estimate.ResetsAt -and
        $null -ne $Window.ResetsAt) {
        $estimateReset = Get-TokenRaderResetIdentity -WindowMinutes ([int]$Estimate.WindowMinutes) -ResetsAt $Estimate.ResetsAt
        $windowReset = Get-TokenRaderResetIdentity -WindowMinutes ([int]$Window.WindowMinutes) -ResetsAt $Window.ResetsAt
        if ([string]::IsNullOrWhiteSpace($estimateReset) -or $estimateReset -ne $windowReset) { return $false }
    }
    # A later observation in the same reset cycle does not invalidate an
    # already aligned calibration. The card uses the current percentage to
    # recompute used/remaining dollars rather than reusing stale amounts.
    return $true
}

function Retain-TokenRaderQuotaEstimatesForCurrentWindow {
    param(
        $RateLimits = $null,
        [string]$AccountIdentity = ''
    )
    if ($null -eq $RateLimits -and $script:State -is [System.Collections.IDictionary] -and $script:State.ContainsKey('RateLimits')) {
        $RateLimits = $script:State['RateLimits']
    } elseif ($null -eq $RateLimits -and $null -ne $script:State.PSObject.Properties['RateLimits']) {
        $RateLimits = $script:State.RateLimits
    }
    if ([string]::IsNullOrWhiteSpace($AccountIdentity)) {
        if ($script:State -is [System.Collections.IDictionary] -and $script:State.ContainsKey('AccountIdentity')) {
            $AccountIdentity = [string]$script:State['AccountIdentity']
        } elseif ($null -ne $script:State.PSObject.Properties['AccountIdentity']) {
            $AccountIdentity = [string]$script:State.AccountIdentity
        }
    }
    $estimates = if ($script:State -is [System.Collections.IDictionary] -and $script:State.ContainsKey('QuotaEstimates')) {
        $script:State['QuotaEstimates']
    } elseif ($null -ne $script:State.PSObject.Properties['QuotaEstimates']) {
        $script:State.QuotaEstimates
    } else { $null }
    if ($null -eq $estimates) { return }
    if ($null -eq $estimates.FiveHour -and $null -eq $estimates.Weekly) {
        # No dollars is precisely when the current result's diagnostic matters.
        # QuotaEstimateAccountIdentity is empty when there is no estimate; it
        # cannot be used as the owner of independent failure diagnostics.
        $script:State.QuotaEstimates = $null
        $script:State.QuotaEstimateAccountIdentity = ''
        if ($script:State.ContainsKey('QuotaDiagnostics') -and $null -ne $script:State.QuotaDiagnostics) {
            foreach ($kind in @('FiveHour','Weekly')) {
                $diagnostic = Get-TokenRaderQuotaDiagnostic -Diagnostics $script:State.QuotaDiagnostics -WindowName $kind
                $tag = [string](Get-TokenRaderQuotaDiagnosticValue -Diagnostic $diagnostic -Name 'AccountIdentity' -Default '')
                if (-not [string]::IsNullOrWhiteSpace($tag) -and
                    -not [string]::Equals($tag,$AccountIdentity,[StringComparison]::Ordinal)) {
                    if ($script:State.QuotaDiagnostics -is [System.Collections.IDictionary]) { $script:State.QuotaDiagnostics[$kind]=$null }
                    elseif ($null -ne $script:State.QuotaDiagnostics.PSObject.Properties[$kind]) { $script:State.QuotaDiagnostics.$kind=$null }
                }
            }
        }
        return
    }
    $estimateAccount = if ($script:State -is [System.Collections.IDictionary] -and $script:State.ContainsKey('QuotaEstimateAccountIdentity')) {
        [string]$script:State['QuotaEstimateAccountIdentity']
    } elseif ($null -ne $script:State.PSObject.Properties['QuotaEstimateAccountIdentity']) {
        [string]$script:State.QuotaEstimateAccountIdentity
    } else { '' }
    if (-not [string]::Equals($estimateAccount, $AccountIdentity, [StringComparison]::Ordinal)) {
        $script:State.QuotaEstimates = $null
        $script:State.QuotaEstimateAccountIdentity = ''
        if ($script:State.ContainsKey('QuotaDiagnostics')) { $script:State.QuotaDiagnostics = $null }
        return
    }
    $fiveWindow = if ($null -ne $RateLimits) { $RateLimits.FiveHour } else { $null }
    $weeklyWindow = if ($null -ne $RateLimits) { $RateLimits.Weekly } else { $null }
    $five = if ($null -ne $estimates -and
        (Test-TokenRaderQuotaEstimateMatchesWindow -Estimate $estimates.FiveHour -Window $fiveWindow)) {
        $estimates.FiveHour
    } else { $null }
    $weekly = if ($null -ne $estimates -and
        (Test-TokenRaderQuotaEstimateMatchesWindow -Estimate $estimates.Weekly -Window $weeklyWindow)) {
        $estimates.Weekly
    } else { $null }
    if ($null -eq $five -and $null -eq $weekly) {
        $script:State.QuotaEstimates = $null
        $script:State.QuotaEstimateAccountIdentity = ''
        if ($script:State.ContainsKey('QuotaDiagnostics')) { $script:State.QuotaDiagnostics = $null }
    } else {
        $script:State.QuotaEstimates = [pscustomobject]@{ FiveHour = $five; Weekly = $weekly }
    }
}

function Mark-TokenRaderQuotaEstimatesRetainedAfterFailure {
    # A transient callback/measurement failure should be visible in the same
    # card line while a still-valid estimate is explicitly labelled as reused.
    # This helper never creates an estimate; it only annotates values that
    # Retain-TokenRaderQuotaEstimatesForCurrentWindow left intact.
    if ($null -eq $script:State.QuotaEstimates -or -not $script:State.ContainsKey('QuotaDiagnostics')) { return }
    $diagnostics = $script:State.QuotaDiagnostics
    if ($null -eq $diagnostics) {
        $diagnostics = [pscustomobject]@{ FiveHour = $null; Weekly = $null }
        $script:State.QuotaDiagnostics = $diagnostics
    }
    foreach ($windowName in @('FiveHour', 'Weekly')) {
        $estimate = $script:State.QuotaEstimates.$windowName
        if ($null -eq $estimate) { continue }
        $diagnostic = Get-TokenRaderQuotaDiagnostic -Diagnostics $diagnostics -WindowName $windowName
        if ($null -eq $diagnostic) {
            $diagnostic = [pscustomobject]@{
                Status = 'retained'
                ReasonCode = 'transient_failure'
                Message = '本次更新失败，沿用上次结果'
                Retained = $true
            }
            if ($diagnostics -is [System.Collections.IDictionary]) { $diagnostics[$windowName] = $diagnostic }
            else { Add-Member -InputObject $diagnostics -NotePropertyName $windowName -NotePropertyValue $diagnostic -Force }
        } else {
            if ($null -ne $diagnostic.PSObject.Properties['Status']) { $diagnostic.Status = 'retained' }
            else { Add-Member -InputObject $diagnostic -NotePropertyName Status -NotePropertyValue 'retained' -Force }
            if ($null -ne $diagnostic.PSObject.Properties['ReasonCode']) { $diagnostic.ReasonCode = 'transient_failure' }
            else { Add-Member -InputObject $diagnostic -NotePropertyName ReasonCode -NotePropertyValue 'transient_failure' -Force }
            if ($null -ne $diagnostic.PSObject.Properties['Message']) { $diagnostic.Message = '本次更新失败，沿用上次结果' }
            else { Add-Member -InputObject $diagnostic -NotePropertyName Message -NotePropertyValue '本次更新失败，沿用上次结果' -Force }
            if ($null -ne $diagnostic.PSObject.Properties['Retained']) { $diagnostic.Retained = $true }
            else { Add-Member -InputObject $diagnostic -NotePropertyName Retained -NotePropertyValue $true -Force }
        }
    }
}

function Test-TokenRaderSameQuotaEvidence {
    param($Previous, $Current)
    if ($null -eq $Previous -or $null -eq $Current) { return $false }
    $previousBasis = if ($null -ne $Previous.PSObject.Properties['QuotaPricingBasis']) { [string]$Previous.QuotaPricingBasis } else { 'api_equivalent' }
    $currentBasis = if ($null -ne $Current.PSObject.Properties['QuotaPricingBasis']) { [string]$Current.QuotaPricingBasis } else { 'api_equivalent' }
    if ($previousBasis -ne $currentBasis) { return $false }
    foreach ($name in @('CalibrationStartObservedAt','CalibrationEndObservedAt','StartUsedPercent','CalibrationEndUsedPercent','EvidenceCost','TotalUsd','PlanType','WindowMinutes','ResetsAt','LimitId','AccountIdentity')) {
        if ($null -eq $Previous.PSObject.Properties[$name] -or $null -eq $Current.PSObject.Properties[$name]) { return $false }
        if ($null -eq $Previous.$name -or $null -eq $Current.$name) { return $false }
        if ($Previous.$name -ne $Current.$name) { return $false }
    }
    return $true
}

function Update-QuotaEstimatesFromInterval {
    param(
        [Parameter(Mandatory = $true)]$Result,
        [bool]$Final = $false
    )

    if ($null -eq $script:State.IntervalBaseline -or $null -eq $Result) { return }
    # Account identity is already captured in State by Refresh-Application and
    # (when supported by the core) bound to this worker's result.  Do not read
    # auth/account data again from a callback: a refresh can legitimately have
    # switched accounts while an older worker is still finishing.
    $currentAccount = if ($script:State -is [System.Collections.IDictionary] -and $script:State.ContainsKey('AccountIdentity')) {
        [string]$script:State['AccountIdentity']
    } elseif ($null -ne $script:State.PSObject.Properties['AccountIdentity']) {
        [string]$script:State.AccountIdentity
    } else { '' }
    $baselineAccount = if ($null -ne $script:State.IntervalBaseline.PSObject.Properties['AccountIdentity']) {
        [string]$script:State.IntervalBaseline.AccountIdentity
    } else { '' }
    $resultAccountPropertyPresent = $null -ne $Result.PSObject.Properties['AccountIdentity']
    $resultAccount = if ($resultAccountPropertyPresent) { [string]$Result.AccountIdentity } else { '' }
    $accountUnchanged = [string]::IsNullOrWhiteSpace($baselineAccount) -or
        (-not [string]::IsNullOrWhiteSpace($currentAccount) -and
            [string]::Equals($baselineAccount, $currentAccount, [StringComparison]::Ordinal))
    # A result produced before an account switch is never allowed to contribute
    # quota evidence to the new account.  A new worker result tagged with the
    # current account is accepted even when the frozen measurement baseline has
    # the previous account tag; the core's QuotaNotBefore boundary then keeps
    # the selected calibration pair on the new side of the switch.
    $resultAccountMatchesCurrent = if ($resultAccountPropertyPresent) {
        # A present-but-empty tag is still a bound value; compare it exactly so
        # a stale tagged result cannot pass through an empty current tag (or
        # vice versa).  Older cores with no property use the legacy baseline
        # check below.
        if (-not [string]::IsNullOrWhiteSpace($baselineAccount) -and
            [string]::IsNullOrWhiteSpace($currentAccount) -and
            [string]::IsNullOrWhiteSpace($resultAccount)) {
            $false
        } else {
            [string]::Equals($resultAccount, $currentAccount, [StringComparison]::Ordinal)
        }
    } else { $true }
    $accountBoundaryValid = if ($resultAccountPropertyPresent) {
        $resultAccountMatchesCurrent
    } else {
        # Once the frozen baseline is known to be from another account, an
        # untagged result is not enough to prove that its quota evidence is new.
        $accountUnchanged
    }

    $startRateLimits = if ($null -ne $Result.PSObject.Properties['StartRateLimits']) { $Result.StartRateLimits } else { $script:State.IntervalBaseline.RateLimits }
    $endRateLimits = if ($null -ne $Result.PSObject.Properties['EndRateLimits']) { $Result.EndRateLimits } else { $Result.RateLimits }
    $pricingComplete = if ($null -ne $Result.PSObject.Properties['PricingComplete']) { [bool]$Result.PricingComplete } else { [bool]$Result.CostComplete }
    $quotaModesIncomplete = $null -ne $Result.PSObject.Properties['ServiceTierComplete'] -and -not [bool]$Result.ServiceTierComplete
    if ($null -ne $Result.PSObject.Properties['QuotaEvidence'] -and $null -ne $Result.QuotaEvidence) {
        foreach ($name in @('FiveHour', 'Weekly')) {
            $evidence = $Result.QuotaEvidence.$name
            if ($null -ne $evidence -and $null -ne $evidence.PSObject.Properties['ServiceTierComplete'] -and
                -not [bool]$evidence.ServiceTierComplete) { $quotaModesIncomplete = $true }
        }
    }

    $resultDiagnostics = if ($null -ne $Result.PSObject.Properties['QuotaDiagnostics']) { $Result.QuotaDiagnostics } else { $null }
    $hasDiagnostics = $null -ne $resultDiagnostics
    $diagnosticFive = Get-TokenRaderQuotaDiagnostic -Diagnostics $resultDiagnostics -WindowName 'FiveHour'
    $diagnosticWeekly = Get-TokenRaderQuotaDiagnostic -Diagnostics $resultDiagnostics -WindowName 'Weekly'
    $diagnosticFiveAccount = Get-TokenRaderQuotaDiagnosticAccountIdentity -Diagnostic $diagnosticFive -Result $Result
    $diagnosticWeeklyAccount = Get-TokenRaderQuotaDiagnosticAccountIdentity -Diagnostic $diagnosticWeekly -Result $Result
    $diagnosticFiveAccountValid = [string]::IsNullOrWhiteSpace($diagnosticFiveAccount) -or
        [string]::Equals($diagnosticFiveAccount, $currentAccount, [StringComparison]::Ordinal)
    $diagnosticWeeklyAccountValid = [string]::IsNullOrWhiteSpace($diagnosticWeeklyAccount) -or
        [string]::Equals($diagnosticWeeklyAccount, $currentAccount, [StringComparison]::Ordinal)
    if ($hasDiagnostics -and (-not $diagnosticFiveAccountValid -or -not $diagnosticWeeklyAccountValid)) {
        # Keep an unrelated window's foreign diagnostic out of the current
        # account UI without suppressing valid evidence for the other window.
        if (-not $diagnosticFiveAccountValid) {
            $diagnosticFive = [pscustomobject]@{Status='unavailable';ReasonCode='account_boundary';Message='5 小时诊断不属于当前账号';Retained=$false;AccountIdentity=$currentAccount}
        }
        if (-not $diagnosticWeeklyAccountValid) {
            $diagnosticWeekly = [pscustomobject]@{Status='unavailable';ReasonCode='account_boundary';Message='周诊断不属于当前账号';Retained=$false;AccountIdentity=$currentAccount}
        }
        $resultDiagnostics = [pscustomobject]@{FiveHour=$diagnosticFive;Weekly=$diagnosticWeekly}
    }

    # Diagnostics are status/reason metadata.  The estimate itself remains the
    # core's normal Get-TokenRaderQuotaEstimate result, which consumes the
    # boundary-checked QuotaEvidence supplied by the worker.
    $newEstimates = $null
    if ($accountBoundaryValid) {
        $newEstimates = Get-TokenRaderQuotaEstimate `
            -StartRateLimits $startRateLimits `
            -EndRateLimits $endRateLimits `
            -IntervalCost ([double]$Result.TotalCost) `
            -CostComplete $pricingComplete `
            -StartReferenceAt $script:State.IntervalBaseline.StartedAt `
            -EndReferenceAt $(if ($null -ne $Result.PSObject.Properties['EndedAt']) { $Result.EndedAt } else { [DateTimeOffset]::Now }) `
            -QuotaEvidence $(if ($null -ne $Result.PSObject.Properties['QuotaEvidence']) { $Result.QuotaEvidence } else { $null })
    }
    if ($null -eq $newEstimates) {
        $newEstimates = [pscustomobject]@{ FiveHour = $null; Weekly = $null }
    }
    # A result may contain a current-account weekly window but a foreign
    # five-hour diagnostic (or vice versa). Reject only that window's dollars.
    if (-not $diagnosticFiveAccountValid) { $newEstimates.FiveHour = $null }
    if (-not $diagnosticWeeklyAccountValid) { $newEstimates.Weekly = $null }
    $previousEstimates = $script:State.QuotaEstimates
    $validationRateLimits = if ($null -ne $script:State.RateLimits) { $script:State.RateLimits } else { $endRateLimits }
    # Do not rebind a computed cost to a newer display snapshot. Only estimates
    # using the actually accepted endpoint can replace the retained estimate.
    foreach ($kind in @('FiveHour','Weekly')) {
        $computedWindow = if ($null -ne $endRateLimits) { $endRateLimits.$kind } else { $null }
        $acceptedWindow = if ($null -ne $validationRateLimits) { $validationRateLimits.$kind } else { $null }
        if ($null -ne $newEstimates.$kind -and $null -ne $acceptedWindow -and $null -ne $computedWindow) {
            $endpointAccepted = $true
            foreach ($field in @('ObservedAt','UsedPercent','PlanType','WindowMinutes','ResetsAt','LimitId')) {
                if ($null -ne $computedWindow.PSObject.Properties[$field] -and $null -ne $acceptedWindow.PSObject.Properties[$field] -and
                    $computedWindow.$field -ne $acceptedWindow.$field) { $endpointAccepted = $false; break }
            }
            if (($null -ne $computedWindow.PSObject.Properties['ScopeConflict'] -and [bool]$computedWindow.ScopeConflict) -or
                ($null -ne $acceptedWindow.PSObject.Properties['ScopeConflict'] -and [bool]$acceptedWindow.ScopeConflict)) {
                $endpointAccepted = $false
            }
            if (-not $endpointAccepted -and $accountBoundaryValid -and $resultAccountMatchesCurrent) {
                # A refresh may accept a later observation while this worker is
                # pricing its frozen endpoint. Only carry forward the immutable
                # calibration when both complete window identities match and
                # the later observation is monotonic within that same cycle.
                $completeIdentity = $true
                foreach ($window in @($computedWindow, $acceptedWindow)) {
                    foreach ($field in @('ObservedAt','UsedPercent','PlanType','WindowMinutes','ResetsAt','LimitId')) {
                        if ($null -eq $window.PSObject.Properties[$field] -or $null -eq $window.$field) { $completeIdentity = $false; break }
                    }
                    if (-not $completeIdentity -or [string]::IsNullOrWhiteSpace([string]$window.PlanType) -or
                        [string]::IsNullOrWhiteSpace([string]$window.LimitId) -or [int]$window.WindowMinutes -le 0 -or
                        ($null -ne $window.PSObject.Properties['ScopeConflict'] -and [bool]$window.ScopeConflict)) {
                        $completeIdentity = $false; break
                    }
                }
                if ($completeIdentity) {
                    try {
                        [DateTimeOffset]$computedAt = [DateTimeOffset]$computedWindow.ObservedAt
                        [DateTimeOffset]$acceptedAt = [DateTimeOffset]$acceptedWindow.ObservedAt
                        [double]$computedPercent = [double]$computedWindow.UsedPercent
                        [double]$acceptedPercent = [double]$acceptedWindow.UsedPercent
                        $computedReset = Get-TokenRaderResetIdentity -WindowMinutes ([int]$computedWindow.WindowMinutes) -ResetsAt $computedWindow.ResetsAt
                        $acceptedReset = Get-TokenRaderResetIdentity -WindowMinutes ([int]$acceptedWindow.WindowMinutes) -ResetsAt $acceptedWindow.ResetsAt
                        $endpointAccepted = $acceptedAt -gt $computedAt -and
                            [DateTimeOffset]$acceptedWindow.ResetsAt -gt $acceptedAt -and
                            -not [double]::IsNaN($computedPercent) -and -not [double]::IsInfinity($computedPercent) -and
                            -not [double]::IsNaN($acceptedPercent) -and -not [double]::IsInfinity($acceptedPercent) -and
                            $computedPercent -ge 0 -and $acceptedPercent -le 100 -and $acceptedPercent -ge $computedPercent -and
                            [int]$computedWindow.WindowMinutes -eq [int]$acceptedWindow.WindowMinutes -and
                            [string]::Equals([string]$computedWindow.PlanType,[string]$acceptedWindow.PlanType,[StringComparison]::OrdinalIgnoreCase) -and
                            [string]::Equals([string]$computedWindow.LimitId,[string]$acceptedWindow.LimitId,[StringComparison]::OrdinalIgnoreCase) -and
                            [string]::Equals([string]$computedWindow.LimitId,'codex',[StringComparison]::OrdinalIgnoreCase) -and
                            -not [string]::IsNullOrWhiteSpace($computedReset) -and $computedReset -eq $acceptedReset
                    } catch { $endpointAccepted = $false }
                    if ($endpointAccepted) {
                        $diagnostic = if ($kind -eq 'FiveHour') { $diagnosticFive } else { $diagnosticWeekly }
                        if ($null -ne $diagnostic) {
                            $frozenAt = if ($null -ne $newEstimates.$kind.PSObject.Properties['CalibrationEndObservedAt']) {
                                $newEstimates.$kind.CalibrationEndObservedAt
                            } else { $computedWindow.ObservedAt }
                            foreach ($entry in @(@('Status','updated'),@('ReasonCode','frozen_endpoint_waiting_refresh'),@('Retained',$false),
                                    @('Message',('冻结校准截至 {0:MM-dd HH:mm:ss}；界面已有更新快照，等待新边界复核' -f ([DateTimeOffset]$frozenAt).ToLocalTime())))) {
                                if ($diagnostic -is [System.Collections.IDictionary]) { $diagnostic[$entry[0]]=$entry[1] }
                                else { Add-Member -InputObject $diagnostic -NotePropertyName $entry[0] -NotePropertyValue $entry[1] -Force }
                            }
                        }
                    }
                }
            }
            if (-not $endpointAccepted) { $newEstimates.$kind = $null }
        }
    }
    $validationFive = if ($null -ne $validationRateLimits) { $validationRateLimits.FiveHour } else { $null }
    $validationWeekly = if ($null -ne $validationRateLimits) { $validationRateLimits.Weekly } else { $null }
    $previousFive = if ($null -ne $previousEstimates) { $previousEstimates.FiveHour } else { $null }
    $previousWeekly = if ($null -ne $previousEstimates) { $previousEstimates.Weekly } else { $null }
    $resultBasis = if ($null -ne $Result.PSObject.Properties['QuotaPricingBasis']) { [string]$Result.QuotaPricingBasis } else { 'api_equivalent' }
    if ($null -ne $previousFive) {
        $previousBasis = if ($null -ne $previousFive.PSObject.Properties['QuotaPricingBasis']) { [string]$previousFive.QuotaPricingBasis } else { 'api_equivalent' }
        if ($previousBasis -ne $resultBasis) { $previousFive = $null }
    }
    if ($null -ne $previousWeekly) {
        $previousBasis = if ($null -ne $previousWeekly.PSObject.Properties['QuotaPricingBasis']) { [string]$previousWeekly.QuotaPricingBasis } else { 'api_equivalent' }
        if ($previousBasis -ne $resultBasis) { $previousWeekly = $null }
    }
    # Price incompleteness, transient worker failures, and an absent diagnostic
    # estimate must not erase a valid estimate from the same account/window/
    # reset cycle.  Account switches and explicit boundary failures are the
    # exceptions: those old values are never retained.
    $canRetainPrevious = $accountBoundaryValid -and $resultAccountMatchesCurrent
    $canRetainFive = $canRetainPrevious -and (-not $hasDiagnostics -or $diagnosticFiveAccountValid)
    $canRetainWeekly = $canRetainPrevious -and (-not $hasDiagnostics -or $diagnosticWeeklyAccountValid)
    if (($canRetainFive -or $canRetainWeekly) -and
        [string]::Equals([string]$script:State.QuotaEstimateAccountIdentity,$currentAccount,[StringComparison]::Ordinal)) {
        foreach ($entry in @(
                [pscustomobject]@{Kind='FiveHour'; Previous=$previousFive; Window=$validationFive; Diagnostic=$diagnosticFive; CanRetain=$canRetainFive},
                [pscustomobject]@{Kind='Weekly'; Previous=$previousWeekly; Window=$validationWeekly; Diagnostic=$diagnosticWeekly; CanRetain=$canRetainWeekly})) {
            $incoming = $newEstimates.($entry.Kind)
            if (-not $entry.CanRetain -or $null -eq $incoming -or $null -eq $entry.Previous -or
                $null -eq $incoming.PSObject.Properties['CalibrationEndObservedAt'] -or
                $null -eq $entry.Previous.PSObject.Properties['CalibrationEndObservedAt'] -or
                $null -eq $incoming.CalibrationEndObservedAt -or $null -eq $entry.Previous.CalibrationEndObservedAt -or
                -not (Test-TokenRaderQuotaEstimateMatchesWindow -Estimate $entry.Previous -Window $entry.Window)) { continue }
            if ([DateTimeOffset]$entry.Previous.CalibrationEndObservedAt -gt [DateTimeOffset]$incoming.CalibrationEndObservedAt) {
                $newEstimates.($entry.Kind) = $null
                if ($null -ne $entry.Diagnostic) {
                    foreach ($field in @(@('Status','retained'),@('ReasonCode','newer_calibration_retained'),
                            @('Message','已有更新的同周期校准，沿用上次结果'))) {
                        if ($entry.Diagnostic -is [System.Collections.IDictionary]) { $entry.Diagnostic[$field[0]]=$field[1] }
                        else { Add-Member -InputObject $entry.Diagnostic -NotePropertyName $field[0] -NotePropertyValue $field[1] -Force }
                    }
                }
            }
        }
    }
    $retainedFive = $false
    $retainedWeekly = $false
    if ($canRetainFive) { $retainedFive = Test-TokenRaderSameQuotaEvidence -Previous $previousFive -Current $newEstimates.FiveHour }
    if ($canRetainWeekly) { $retainedWeekly = Test-TokenRaderSameQuotaEvidence -Previous $previousWeekly -Current $newEstimates.Weekly }
    $effectiveFive = $newEstimates.FiveHour
    if ($null -eq $effectiveFive -and $canRetainFive -and
        (Test-TokenRaderQuotaEstimateMatchesWindow -Estimate $previousFive -Window $validationFive)) {
        $effectiveFive = $previousFive
        $retainedFive = $true
    }
    $effectiveWeekly = $newEstimates.Weekly
    if ($null -eq $effectiveWeekly -and $canRetainWeekly -and
        (Test-TokenRaderQuotaEstimateMatchesWindow -Estimate $previousWeekly -Window $validationWeekly)) {
        $effectiveWeekly = $previousWeekly
        $retainedWeekly = $true
    }

    # Diagnostics are result-scoped.  Keep them even when no estimate exists so
    # the existing dollar line can explain why the window is currently
    # unavailable instead of falling back to a blank or guessed value.  When a
    # legacy core has no diagnostics, synthesize only the UI retention marker;
    # no quota amount or reason is invented here.
    if ($script:State.ContainsKey('QuotaDiagnostics')) {
        if ($hasDiagnostics) {
            foreach ($diagnosticRetention in @(
                    [pscustomobject]@{ Diagnostic = $diagnosticFive; Retained = $retainedFive },
                    [pscustomobject]@{ Diagnostic = $diagnosticWeekly; Retained = $retainedWeekly })) {
                if ($null -eq $diagnosticRetention.Diagnostic) { continue }
                if ($null -ne $diagnosticRetention.Diagnostic.PSObject.Properties['Retained']) {
                    $diagnosticRetention.Diagnostic.Retained = [bool]$diagnosticRetention.Retained
                } else {
                    Add-Member -InputObject $diagnosticRetention.Diagnostic -NotePropertyName Retained -NotePropertyValue ([bool]$diagnosticRetention.Retained) -Force
                }
                if ($diagnosticRetention.Retained -and
                    (Get-TokenRaderQuotaDiagnosticValue -Diagnostic $diagnosticRetention.Diagnostic -Name 'ReasonCode' -Default '') -eq 'ok') {
                    foreach ($entry in @(@('Status','retained'),@('ReasonCode','unchanged_evidence'),@('Message','校准证据未变化，沿用上次结果'))) {
                        if ($diagnosticRetention.Diagnostic -is [System.Collections.IDictionary]) { $diagnosticRetention.Diagnostic[$entry[0]]=$entry[1] }
                        else { Add-Member -InputObject $diagnosticRetention.Diagnostic -NotePropertyName $entry[0] -NotePropertyValue $entry[1] -Force }
                    }
                }
            }
            $script:State.QuotaDiagnostics = $resultDiagnostics
        } elseif ($retainedFive -or $retainedWeekly) {
            $retainedFiveDiagnostic = if ($retainedFive) {
                [pscustomobject]@{ Status = 'retained'; ReasonCode = 'retained_previous'; Message = '沿用上次结果'; Retained = $true }
            } else { $null }
            $retainedWeeklyDiagnostic = if ($retainedWeekly) {
                [pscustomobject]@{ Status = 'retained'; ReasonCode = 'retained_previous'; Message = '沿用上次结果'; Retained = $true }
            } else { $null }
            $script:State.QuotaDiagnostics = [pscustomobject]@{
                FiveHour = $retainedFiveDiagnostic
                Weekly = $retainedWeeklyDiagnostic
            }
        } else {
            $script:State.QuotaDiagnostics = $null
        }
    }
    $script:State.QuotaEstimates = [pscustomobject]@{
        FiveHour = $effectiveFive
        Weekly = $effectiveWeekly
    }
    $script:State.QuotaEstimateAccountIdentity = if ($null -ne $effectiveFive -or $null -ne $effectiveWeekly) {
        if (-not [string]::IsNullOrWhiteSpace($resultAccount) -and $resultAccountMatchesCurrent) {
            $resultAccount
        } else { $currentAccount }
    } else { '' }

    $calibrated = @()
    if ($null -ne $effectiveFive -and -not $retainedFive) {
        $basisLabel = if ($null -ne $effectiveFive.PSObject.Properties['QuotaPricingBasis'] -and [string]$effectiveFive.QuotaPricingBasis -eq 'plan_standard_api_reference') { '套餐折算美元参考' } else { 'API等价美元' }
        $calibrated += ('5 小时 {0}≈{1}' -f $basisLabel, (Format-TokenRaderUsd ([double]$effectiveFive.TotalUsd)))
    }
    if ($null -ne $effectiveWeekly -and -not $retainedWeekly) {
        $basisLabel = if ($null -ne $effectiveWeekly.PSObject.Properties['QuotaPricingBasis'] -and [string]$effectiveWeekly.QuotaPricingBasis -eq 'plan_standard_api_reference') { '套餐折算美元参考' } else { 'API等价美元' }
        $calibrated += ('周 {0}≈{1}' -f $basisLabel, (Format-TokenRaderUsd ([double]$effectiveWeekly.TotalUsd)))
    }
    $retained = @()
    if ($retainedFive -or (Test-TokenRaderQuotaDiagnosticRetained -Diagnostic $diagnosticFive)) { $retained += '5 小时' }
    if ($retainedWeekly -or (Test-TokenRaderQuotaDiagnosticRetained -Diagnostic $diagnosticWeekly)) { $retained += '周' }
    $phase = if ($Final) { '最终' } else { '实时' }
    $diagnosticMessages = @(@(
        [string](Get-TokenRaderQuotaDiagnosticValue -Diagnostic $diagnosticFive -Name 'Message' -Default ''),
        [string](Get-TokenRaderQuotaDiagnosticValue -Diagnostic $diagnosticWeekly -Name 'Message' -Default '')
    ) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -Unique)
    $script:State.QuotaCalibrationMessage = if ($calibrated.Count -gt 0) {
        $retainedSuffix = if ($retained.Count -gt 0) { '；{0}继续显示同一窗口的最近有效结果' -f ($retained -join '、') } else { '' }
        ('{0}额度估算已同步：{1}{2}。' -f $phase, ($calibrated -join '，'), $retainedSuffix)
    } elseif ($retained.Count -gt 0) {
        ('本次查看未形成新的反推基准，{0}继续显示同一额度窗口的最近有效结果。' -f ($retained -join '、'))
    } elseif (-not $accountBoundaryValid -or -not $resultAccountMatchesCurrent -or
              ($hasDiagnostics -and (-not $diagnosticFiveAccountValid -or -not $diagnosticWeeklyAccountValid))) {
        '账号边界发生变化或证据不属于当前账号，本次不估算美金额度。'
    } elseif (-not $pricingComplete) {
        '计价信息不完整，暂不可估；请等待可计价证据或确认本次计价模式。'
    } elseif ($hasDiagnostics -and $diagnosticMessages.Count -gt 0) {
        ($diagnosticMessages -join '；')
    } elseif ($quotaModesIncomplete) {
        '日志未明确提供计价模式；边界有效时直接显示普通价参考额度，也可按模型确认 Fast 后重算。'
    } elseif ([double]$Result.TotalCost -le 0) {
        '当前时间段尚无可计价消耗，点击“查看结果”会再次检查。'
    } else {
        '当前额度窗口缺少可靠的百分比增量或历史完整步长，本次不生成新的美金额度估算。'
    }
    Update-QuotaCards
}

function Show-IntervalResult {
    param(
        [Parameter(Mandatory = $true)]$Result,
        [bool]$Running
    )

    $script:SelectedSessionText.Text = if ($Running) { '全部项目 · 指定时间段消耗（计算中）' } else { '全部项目 · 指定时间段消耗' }
    $script:ScopeBadgeText.Text = if ($Running) { '全部项目实时计算' } else { '全部项目时间段' }
    $duration = $Result.EndedAt - $Result.StartedAt
    $durationText = Format-IntervalDuration $duration
    $processingMilliseconds = if ($null -ne $Result.PSObject.Properties['ProcessingMilliseconds']) { [double]$Result.ProcessingMilliseconds } else { 0.0 }
    $processingText = if ($processingMilliseconds -gt 0) { ' · 本次结果计算 {0:0.00} 秒' -f ($processingMilliseconds / 1000.0) } else { '' }
    $script:UpdatedText.Text = ('{0:HH:mm:ss} → {1:HH:mm:ss} · {2} · {3} 个活跃会话' -f $Result.StartedAt, $Result.EndedAt, $durationText, $Result.ChangedSessions)
    $script:IntervalTimeText.Text = if ($Running) {
        ('开始于 {0:HH:mm:ss} · 测量时长 {1}{2}' -f $Result.StartedAt, $durationText, $processingText)
    } else {
        ('{0:HH:mm:ss} — {1:HH:mm:ss} · 测量时长 {2}{3}' -f $Result.StartedAt, $Result.EndedAt, $durationText, $processingText)
    }

    Set-UsageMetrics -Usage $Result.Usage -Model ([string]$Result.ModelDisplay)
    $costLabel = Format-TokenRaderUsd ([double]$Result.TotalCost)
    $script:UsdCostText.Text = if ($Result.CostComplete) { $costLabel } else { $costLabel + '（部分）' }
    $script:CostBreakdownText.Text = ('未缓存 {0} · 缓存 {1} · 输出 {2}' -f
        (Format-TokenRaderUsd ([double]$Result.InputCost)),
        (Format-TokenRaderUsd ([double]$Result.CachedCost)),
        (Format-TokenRaderUsd ([double]$Result.OutputCost)))
    $script:LongContextText.Text = Get-ResultServiceTierSummary -Result $Result

    Set-ResultPricing -Result $Result
    $script:FormulaText.Text = '时间段始终统计全部项目和全部 Codex 会话，不受项目下拉框影响；区间内同一任务树的复制记录只计算一次。'
    $script:CaveatText.Text = ('项目选择已忽略。已检查 {0:N0} 条记录，计入 {1:N0} 次唯一调用；去除共享重复 {2:N0} 条、基线前继承 {3:N0} 条。每次调用按当时模型及模式计算套餐折算美元参考；非官方美元单价或账单，不含缓存写入溢价。' -f
        [Int64]$Result.RawEvents,
        [Int64]$Result.CountedEvents,
        [Int64]$Result.DuplicateEventsDropped,
        [Int64]$Result.InheritedEventsDropped)
    $script:StatusText.Text = if ($Running) { '已显示本次测量的最新结果；测量仍在继续。' } else { '全部项目的时间段计算已结束，结果已冻结。' }
    Update-QuotaCards
}

function Show-EmptyIntervalMeasurement {
    param([Parameter(Mandatory = $true)]$Baseline)
    $zeroUsage = [pscustomobject]@{
        Input = [Int64]0; Cached = [Int64]0; Uncached = [Int64]0
        Output = [Int64]0; ReasoningOutput = [Int64]0; Total = [Int64]0; CacheHitRate = 0.0
    }
    $script:SelectedSessionText.Text = '全部项目 · 指定时间段消耗（计算中）'
    $script:ScopeBadgeText.Text = '全部项目实时计算'
    $script:UpdatedText.Text = ('开始于 {0:HH:mm:ss} · 等待首次查看结果' -f [DateTimeOffset]$Baseline.StartedAt)
    $script:IntervalTimeText.Text = ('开始于 {0:HH:mm:ss} · 测量时长 0 秒 · 尚未执行结果计算' -f [DateTimeOffset]$Baseline.StartedAt)
    Set-UsageMetrics -Usage $zeroUsage -Model '等待模型调用'
    $script:UsdCostText.Text = Format-TokenRaderUsd 0
    $script:CostBreakdownText.Text = '尚未读取本次测量的新调用'
    $script:LongContextText.Text = '点击“查看结果”后进行精确增量计算'
    $script:InputPriceText.Text = '等待调用'
    $script:CachedPriceText.Text = '等待调用'
    $script:OutputPriceText.Text = '等待调用'
    $script:State.CurrentPriceUrl = ''
    $script:OpenPricingButton.IsEnabled = $false
    $script:FormulaText.Text = '时间段始终统计全部项目和全部 Codex 会话，不受项目下拉框影响。'
    $script:CaveatText.Text = '开始位置已经冻结；尚未运行结果查询，不代表本次消耗为零。'
    Update-QuotaCards
}

function Reset-TokenRaderComputeHost {
    # Kept as a compatibility name for the close handler.  There is no shared
    # PowerShell instance anymore; each request owns and disposes its worker.
    Stop-TokenRaderBackgroundJobs
}

function ConvertTo-TokenRaderOffsetHashtable {
    param($Value)
    $result = @{}
    if ($null -eq $Value) { return $result }
    if ($Value -is [System.Collections.IDictionary]) {
        foreach ($key in @($Value.Keys)) { $result[[string]$key] = [Int64]$Value[$key] }
    } elseif ($null -ne $Value.PSObject) {
        foreach ($property in @($Value.PSObject.Properties)) {
            try { $result[[string]$property.Name] = [Int64]$property.Value } catch { }
        }
    }
    return $result
}

function Complete-TokenRaderMeasurementBaseline {
    param(
        [Parameter(Mandatory = $true)]$Baseline,
        [Parameter(Mandatory = $true)][Int64]$Generation,
        [Parameter(Mandatory = $true)][Int64]$RequestId
    )
    if ($script:WindowClosing -or [Int64]$script:State.MeasurementGeneration -ne $Generation -or
        [string]$script:State.UiState -ne 'Starting' -or [Int64]$script:State.BaselineRequestId -ne $RequestId) { return }
    if ($null -eq $Baseline -or $null -eq $Baseline.PSObject.Properties['StartOffsets'] -or
        $null -eq $Baseline.PSObject.Properties['StartRateLimits']) {
        Fail-TokenRaderMeasurementRequest -Generation $Generation -RequestId $RequestId -Final $false -Message '开始计算准备结果缺少起始偏移或额度快照。'
        return
    }
    $script:State.PendingMeasurementStart = $false
    $script:State.IntervalBaseline = $Baseline
    $script:State.IntervalResult = $null
    $script:State.IntervalEnd = $null
    $script:State.IntervalFinalRetry = $null
    $script:State.WeeklyReferenceEstimate = $null
    $script:State.IntervalCache = $null
    # Commit the valid frozen baseline before auxiliary rendering. A display
    # exception cannot strand Starting after the completed worker was removed.
    # Retain ownership until this state handoff finishes, including a failed
    # control redraw; never clear a newer request from a re-entrant callback.
    $script:State.UiState = 'Measuring'
    $script:State.IsMeasuring = $true
    $displayFailures = New-Object System.Collections.Generic.List[string]
    try {
        Set-TokenRaderUiState -NewState 'Measuring' -StatusMessage '开始位置已冻结，正在等待 Codex 新消耗…'
    } catch {
        [void]$displayFailures.Add('测量状态显示失败：' + $_.Exception.Message)
    } finally {
        if ([Int64]$script:State.MeasurementGeneration -eq $Generation -and
            [Int64]$script:State.BaselineRequestId -eq $RequestId) {
            $script:State.BaselineRequestId = 0L
        }
    }
    if ([Int64]$script:State.MeasurementGeneration -ne $Generation -or
        -not [object]::ReferenceEquals($script:State.IntervalBaseline, $Baseline)) { return }
    if ($null -ne $Baseline.PSObject.Properties['HistoryCoverage']) {
        try { Set-TokenRaderHistoryCoverage -Coverage $Baseline.HistoryCoverage }
        catch { [void]$displayFailures.Add('历史覆盖显示失败：' + $_.Exception.Message) }
    }
    try { Merge-LatestRateLimits -Candidate $Baseline.StartRateLimits }
    catch { [void]$displayFailures.Add('额度快照合并失败：' + $_.Exception.Message) }
    try {
        Retain-TokenRaderQuotaEstimatesForCurrentWindow `
            -RateLimits $Baseline.StartRateLimits `
            -AccountIdentity $(if ($null -ne $Baseline.PSObject.Properties['AccountIdentity']) { [string]$Baseline.AccountIdentity } else { [string]$script:State.AccountIdentity })
    } catch { [void]$displayFailures.Add('额度结果保留失败：' + $_.Exception.GetType().Name) }
    try { Show-EmptyIntervalMeasurement -Baseline $Baseline }
    catch { [void]$displayFailures.Add('初始结果显示失败：' + $_.Exception.Message) }
    if ($displayFailures.Count -gt 0) {
        $message = ($displayFailures -join '；') + ' 测量已开始，冻结起点保留，可再次查看结果重试显示。'
        $script:State.IntervalLastError = $message
        try { Set-TokenRaderLastFailureInfo -Message $message } catch { }
        try { $script:StatusText.Text = $message } catch { }
    }
}

function Complete-TokenRaderMeasurementEnd {
    param(
        [Parameter(Mandatory = $true)]$Ending,
        [Parameter(Mandatory = $true)][Int64]$Generation,
        [Parameter(Mandatory = $true)][Int64]$RequestId
    )
    if ($script:WindowClosing -or [Int64]$script:State.MeasurementGeneration -ne $Generation -or
        [string]$script:State.UiState -ne 'Stopping' -or [Int64]$script:State.EndCaptureRequestId -ne $RequestId) { return }
    if ($null -eq $Ending -or $null -eq $Ending.PSObject.Properties['EndOffsets']) {
        Fail-TokenRaderMeasurementRequest -Generation $Generation -RequestId $RequestId -Final $true -Message '结束计算结果缺少结束偏移。'
        return
    }
    $endOffsets = ConvertTo-TokenRaderOffsetHashtable -Value $Ending.EndOffsets
    $script:State.EndCaptureRequestId = 0
    $script:State.IntervalEnd = $Ending
    Set-TokenRaderUiState -NewState 'ComputingFinal' -StatusMessage '结束位置已冻结，正在后台结算指定时间段…'
    Start-TokenRaderIntervalComputeAsync `
        -Baseline $script:State.IntervalBaseline `
        -EndOffsets $endOffsets `
        -EndRevision $Ending.EndRevision `
        -EndedAt $Ending.EndedAt `
        -Final $true `
        -ScanRateLimits $true `
        -Generation $Generation
}

function Fail-TokenRaderMeasurementRequest {
    param(
        [Parameter(Mandatory = $true)][Int64]$Generation,
        [Parameter(Mandatory = $true)][Int64]$RequestId,
        [bool]$Final = $false,
        [Parameter(Mandatory = $true)][string]$Message
    )
    if ($script:WindowClosing -or [Int64]$script:State.MeasurementGeneration -ne $Generation) { return }
    $ownsBaseline = [Int64]$script:State.BaselineRequestId -eq $RequestId
    $ownsEnd = [Int64]$script:State.EndCaptureRequestId -eq $RequestId
    $ownsCompute = [Int64]$script:State.IntervalComputeRequestId -eq $RequestId
    if (-not ($ownsBaseline -or $ownsEnd -or $ownsCompute)) { return }
    if ($ownsBaseline) {
        $script:State.BaselineRequestId = 0L
        $script:State.PendingMeasurementStart = $false
    }
    if ($ownsEnd) { $script:State.EndCaptureRequestId = 0L }
    if ($ownsCompute) {
        $script:State.IntervalComputeRequestId = 0L
        $script:State.IntervalComputing = $false
        $script:State.IntervalComputeStopping = $false
        $script:State.IntervalActiveScanRateLimits = $false
        $script:State.IntervalComputePending = $false
        $script:State.IntervalComputePendingRequest = $null
    }
    $script:State.QuotaCalibrationMessage = [string]$Message
    # Restore the owned task before any quota/control rendering. In particular,
    # a failure-info/display exception cannot leave Starting with no request.
    # Do not clear a valid baseline, frozen end, result or another owned task.
    $nextState = if ([string]$script:State.UiState -in @('Measuring', 'Ready')) {
        [string]$script:State.UiState
    } else { 'Error' }
    $script:State.UiState = $nextState
    $script:State.IsMeasuring = ($nextState -eq 'Measuring')
    $ownedBaseline = [Int64]$script:State.BaselineRequestId
    $ownedEnd = [Int64]$script:State.EndCaptureRequestId
    $ownedCompute = [Int64]$script:State.IntervalComputeRequestId
    $displayFailures = New-Object System.Collections.Generic.List[string]
    try {
        Retain-TokenRaderQuotaEstimatesForCurrentWindow `
            -RateLimits $(if ($script:State.ContainsKey('RateLimits')) { $script:State.RateLimits } else { $null }) `
            -AccountIdentity $(if ($script:State.ContainsKey('AccountIdentity')) { [string]$script:State.AccountIdentity } else { '' })
    } catch { [void]$displayFailures.Add('额度结果保留失败：' + $_.Exception.GetType().Name) }
    if ($script:WindowClosing -or [Int64]$script:State.MeasurementGeneration -ne $Generation -or
        [Int64]$script:State.BaselineRequestId -ne $ownedBaseline -or
        [Int64]$script:State.EndCaptureRequestId -ne $ownedEnd -or
        [Int64]$script:State.IntervalComputeRequestId -ne $ownedCompute) { return }
    try { Mark-TokenRaderQuotaEstimatesRetainedAfterFailure }
    catch { [void]$displayFailures.Add('额度诊断显示失败：' + $_.Exception.GetType().Name) }
    if ($script:WindowClosing -or [Int64]$script:State.MeasurementGeneration -ne $Generation -or
        [Int64]$script:State.BaselineRequestId -ne $ownedBaseline -or
        [Int64]$script:State.EndCaptureRequestId -ne $ownedEnd -or
        [Int64]$script:State.IntervalComputeRequestId -ne $ownedCompute) { return }
    try { Set-TokenRaderUiState -NewState $nextState -StatusMessage ([string]$Message) }
    catch { [void]$displayFailures.Add('测量失败状态显示失败：' + $_.Exception.GetType().Name) }
    if ($script:WindowClosing -or [Int64]$script:State.MeasurementGeneration -ne $Generation -or
        [Int64]$script:State.BaselineRequestId -ne $ownedBaseline -or
        [Int64]$script:State.EndCaptureRequestId -ne $ownedEnd -or
        [Int64]$script:State.IntervalComputeRequestId -ne $ownedCompute) { return }
    try { Update-QuotaCards }
    catch { [void]$displayFailures.Add('额度卡显示失败：' + $_.Exception.GetType().Name) }
    if ($script:WindowClosing -or [Int64]$script:State.MeasurementGeneration -ne $Generation -or
        [Int64]$script:State.BaselineRequestId -ne $ownedBaseline -or
        [Int64]$script:State.EndCaptureRequestId -ne $ownedEnd -or
        [Int64]$script:State.IntervalComputeRequestId -ne $ownedCompute) { return }
    $statusMessage = [string]$Message
    if ($displayFailures.Count -gt 0) { $statusMessage += ' ' + ($displayFailures -join '；') }
    try { Set-TokenRaderLastFailureInfo -Message $statusMessage } catch { }
    if ($script:WindowClosing -or [Int64]$script:State.MeasurementGeneration -ne $Generation -or
        [Int64]$script:State.BaselineRequestId -ne $ownedBaseline -or
        [Int64]$script:State.EndCaptureRequestId -ne $ownedEnd -or
        [Int64]$script:State.IntervalComputeRequestId -ne $ownedCompute) { return }
    try { $script:StatusText.Text = $statusMessage } catch { }
}

function Start-TokenRaderIntervalComputeAsync {
    param(
        [Parameter(Mandatory = $true)]$Baseline,
        [hashtable]$EndOffsets = $null,
        $EndRevision = $null,
        $EndedAt = $null,
        [bool]$Final = $false,
        [bool]$ScanRateLimits = $false,
        [Int64]$Generation = 0,
        [Int64]$RequestId = 0,
        [string]$AccountIdentity = '',
        $QuotaNotBefore = $null
    )

    if ($script:WindowClosing) { return }
    $effectiveGeneration = if ($Generation -gt 0) { $Generation } else { [Int64]$script:State.MeasurementGeneration }
    if ([Int64]$script:State.MeasurementGeneration -ne $effectiveGeneration) { return }
    $effectiveRequestId = if ($RequestId -gt 0) { $RequestId } else { New-TokenRaderRequestId }
    if ([bool]$script:State.IntervalComputing) {
        # A final request always supersedes a preview. A quota-aware preview
        # may follow an explicitly token-only caller, while repeated equivalent
        # clicks are coalesced into the same request.
        $queueManualQuota = (-not $Final -and $ScanRateLimits -and
            -not [bool]$script:State.IntervalActiveScanRateLimits -and
            (-not [bool]$script:State.IntervalComputePending -or
                $null -eq $script:State.IntervalComputePendingRequest -or
                -not [bool]$script:State.IntervalComputePendingRequest.ScanRateLimits))
        if ($Final -or $queueManualQuota) {
            $script:State.IntervalComputePending = $true
            $script:State.IntervalComputePendingRequest = [pscustomobject]@{
                Generation = $effectiveGeneration
                RequestId = $effectiveRequestId
                BaselineStartedAt = [DateTimeOffset]$Baseline.StartedAt
                EndOffsets = $EndOffsets
                EndRevision = $EndRevision
                EndedAt = $EndedAt
                Final = $Final
                ScanRateLimits = $ScanRateLimits
            }
        }
        if ($Final -and -not [bool]$script:State.IntervalComputeStopping) {
            $activeRequestId = [Int64]$script:State.IntervalComputeRequestId
            $activeJob = if ($script:State.BackgroundJobs.ContainsKey($activeRequestId)) {
                $script:State.BackgroundJobs[$activeRequestId]
            } else { $null }
            if ($null -ne $activeJob) {
                $script:State.IntervalComputeStopping = $true
                $script:StatusText.Text = '结束边界已冻结，正在停止实时预览后执行最终结算…'
                Request-TokenRaderBackgroundStop -Job $activeJob
            }
        }
        return
    }

    $script:State.IntervalComputing = $true
    $script:State.IntervalComputeStopping = $false
    $script:State.IntervalActiveScanRateLimits = $ScanRateLimits
    $script:State.IntervalComputeRequestId = $effectiveRequestId
    $script:State.IntervalLastError = ''
    if ($Final) { $script:StatusText.Text = '正在后台结算指定时间段…' }
    elseif ($null -ne $script:State.IntervalResult) { $script:StatusText.Text = '正在后台更新；当前保留上一次结果…' }
    else { $script:StatusText.Text = '正在后台计算指定时间段消耗…' }

    $snapshots = @{}
    if ($null -ne $script:State.IntervalCache -and $null -ne $script:State.IntervalCache.PSObject.Properties['BaselineSnapshots']) {
        $snapshots = $script:State.IntervalCache.BaselineSnapshots
    }
    $progressState = [hashtable]::Synchronized(@{
        Stage = '启动后台计算'
        ProcessedRows = [Int64]0
        LastProgressAt = [DateTimeOffset]::Now
    })
    $cancellationSource = [Threading.CancellationTokenSource]::new()
    [void](Start-TokenRaderBackgroundJob `
        -ScriptBlock $script:IntervalComputeScript `
        -Parameters @{
            Baseline = $Baseline
            Snapshots = $snapshots
            EndOffsets = $EndOffsets
            EndRevision = $EndRevision
            EndedAt = $EndedAt
            PricingPath = [string]$script:Paths.PricingPath
            ModulePath = [string](Join-Path $PSScriptRoot 'TokenRader.Core.psm1')
            SessionsRoot = [string]$script:Paths.SessionsRoot
            ScanRateLimits = $ScanRateLimits
            CancellationToken = $cancellationSource.Token
            ProgressState = $progressState
            ManualServiceTiers = (@{} + $script:State.ManualServiceTiers)
            QuotaPlanSelection = if ($script:State.ContainsKey('QuotaPlanSelection')) { [string]$script:State.QuotaPlanSelection } else { '' }
            AccountIdentity = if ([string]::IsNullOrWhiteSpace($AccountIdentity)) { [string]$script:State.AccountIdentity } else { $AccountIdentity }
            QuotaNotBefore = if ($null -ne $QuotaNotBefore) { $QuotaNotBefore } else {
                if ($script:State.ContainsKey('QuotaAccountEpochAt')) { $script:State.QuotaAccountEpochAt } else { $null }
            }
        } `
        -Kind 'IntervalCompute' `
        -Generation $effectiveGeneration `
        -RequestId $effectiveRequestId `
        -CompletionHandler 'Complete-TokenRaderIntervalComputeJob' `
        -FailureHandler 'Fail-TokenRaderIntervalComputeJob' `
        -CallbackContext @{
            BaselineStartedAt = [DateTimeOffset]$Baseline.StartedAt
            Final = $Final
            EndOffsets = $EndOffsets
            EndRevision = $EndRevision
            EndedAt = $EndedAt
            ScanRateLimits = $ScanRateLimits
            AccountIdentity = if ([string]::IsNullOrWhiteSpace($AccountIdentity)) { [string]$script:State.AccountIdentity } else { $AccountIdentity }
            QuotaNotBefore = if ($null -ne $QuotaNotBefore) { $QuotaNotBefore } else {
                if ($script:State.ContainsKey('QuotaAccountEpochAt')) { $script:State.QuotaAccountEpochAt } else { $null }
            }
        } `
        -TimeoutSeconds $(if ($Final) { 60 } else { 15 }) `
        -SoftWarningSeconds 3 `
        -ProgressState $progressState `
        -CancellationSource $cancellationSource `
        -StopCompletionHandler 'Complete-TokenRaderIntervalStopJob')
}

function Complete-TokenRaderIntervalCompute {
    param(
        [Parameter(Mandatory = $true)][DateTimeOffset]$BaselineStartedAt,
        $Payload,
        [bool]$Final = $false,
        [bool]$ScanRateLimits = $true,
        [Int64]$Generation = 0,
        [Int64]$RequestId = 0
    )

    if ($script:WindowClosing) { return }
    $effectiveGeneration = if ($Generation -gt 0) { $Generation } else { [Int64]$script:State.MeasurementGeneration }
    $effectiveRequestId = if ($RequestId -gt 0) { $RequestId } else { [Int64]$script:State.IntervalComputeRequestId }
    if ([Int64]$script:State.MeasurementGeneration -ne $effectiveGeneration -or
        [Int64]$script:State.IntervalComputeRequestId -ne $effectiveRequestId) { return }
    if ($null -eq $script:State.IntervalBaseline -or [DateTimeOffset]$script:State.IntervalBaseline.StartedAt -ne $BaselineStartedAt) { return }

    $ownedBaseline = $script:State.IntervalBaseline
    $ownsTask = {
        param([Int64]$OwnedRequestId = $effectiveRequestId)
        -not $script:WindowClosing -and
            [Int64]$script:State.MeasurementGeneration -eq $effectiveGeneration -and
            [Int64]$script:State.IntervalComputeRequestId -eq $OwnedRequestId -and
            [object]::ReferenceEquals($script:State.IntervalBaseline, $ownedBaseline)
    }
    $displayFailures = New-Object System.Collections.Generic.List[string]
    $accepted = $false
    $succeeded = $false
    try {
        if ($null -eq $Payload -or $null -eq $Payload.Result) { throw '后台计算未返回结果。' }
        if ($Final) {
            if ([string]$script:State.UiState -ne 'ComputingFinal') { return }
        } elseif ([string]$script:State.UiState -ne 'Measuring') {
            # Stop may have won the race while a live calculation was running;
            # discard that result but allow the queued final request to proceed.
            $succeeded = $true
            return
        }
        $accepted = $true
        $result = $Payload.Result
        $script:State.IntervalResult = $result
        $script:State.IntervalLastError = ''
        $endLimits = if ($null -ne $result.PSObject.Properties['EndRateLimits']) { $result.EndRateLimits } else { $result.RateLimits }
        $currentTag = if ($script:State.ContainsKey('AccountIdentity')) { [string]$script:State.AccountIdentity } else { '' }
        $accountUnchanged = {
            $tag = if ($script:State.ContainsKey('AccountIdentity')) { [string]$script:State.AccountIdentity } else { '' }
            [string]::Equals($tag, $currentTag, [StringComparison]::Ordinal)
        }
        $resultTagValid = $null -eq $result.PSObject.Properties['AccountIdentity'] -or
            [string]::Equals([string]$result.AccountIdentity, $currentTag, [StringComparison]::Ordinal)
        if ($resultTagValid) {
            if ($null -ne $Payload.PSObject.Properties['LatestRateLimits']) {
                try { Merge-LatestRateLimits -Candidate $Payload.LatestRateLimits }
                catch { [void]$displayFailures.Add('额度快照合并失败：' + $_.Exception.GetType().Name) }
            }
            if (-not (& $ownsTask)) { return }
            if (& $accountUnchanged) {
                try { Merge-LatestRateLimits -Candidate $endLimits }
                catch { [void]$displayFailures.Add('结束额度快照合并失败：' + $_.Exception.GetType().Name) }
            }
        }
        if (-not (& $ownsTask)) { return }
        # A caller may explicitly skip the quota query. Its null EndRateLimits
        # must not erase the last estimate calibrated by a quota-aware preview
        # or the final frozen settlement.
        if ($ScanRateLimits -and $resultTagValid -and (& $accountUnchanged)) {
            $priorQuotaState = @{}
            foreach ($name in @('QuotaEstimates', 'QuotaEstimateAccountIdentity', 'QuotaDiagnostics', 'QuotaCalibrationMessage')) {
                if ($script:State.ContainsKey($name)) { $priorQuotaState[$name] = $script:State[$name] }
            }
            try { Update-QuotaEstimatesFromInterval -Result $result -Final $Final }
            catch {
                [void]$displayFailures.Add('额度校准更新失败：' + $_.Exception.GetType().Name)
                if ((& $ownsTask) -and (& $accountUnchanged)) {
                    # The helper renders cards after committing its validated
                    # estimates. A card exception must not roll that commit
                    # back to older evidence. Otherwise restore the previous
                    # result, then revalidate it below against current limits.
                    $priorQuota = if ($priorQuotaState.ContainsKey('QuotaEstimates')) { $priorQuotaState.QuotaEstimates } else { $null }
                    $hasCommittedQuota = $script:State.ContainsKey('QuotaEstimates') -and
                        $null -ne $script:State.QuotaEstimates -and
                        -not [object]::ReferenceEquals($script:State.QuotaEstimates, $priorQuota) -and
                        $script:State.ContainsKey('QuotaEstimateAccountIdentity') -and
                        [string]::Equals([string]$script:State.QuotaEstimateAccountIdentity, $currentTag, [StringComparison]::Ordinal)
                    if ($hasCommittedQuota) {
                        try {
                            Retain-TokenRaderQuotaEstimatesForCurrentWindow -AccountIdentity $currentTag
                            $hasCommittedQuota = $null -ne $script:State.QuotaEstimates
                        } catch {
                            $hasCommittedQuota = $false
                            [void]$displayFailures.Add('已提交额度复核失败：' + $_.Exception.GetType().Name)
                        }
                    }
                    if ((& $ownsTask) -and (& $accountUnchanged) -and -not $hasCommittedQuota) {
                        foreach ($name in @($priorQuotaState.Keys)) { $script:State[$name] = $priorQuotaState[$name] }
                        if ($script:State.ContainsKey('QuotaEstimates') -and $null -ne $script:State.QuotaEstimates) {
                            $resultBasis = if ($null -ne $result.PSObject.Properties['QuotaPricingBasis']) { [string]$result.QuotaPricingBasis } else { 'api_equivalent' }
                            $restoredEstimates = $script:State.QuotaEstimates
                            foreach ($kind in @('FiveHour', 'Weekly')) {
                                $estimate = $restoredEstimates.$kind
                                if ($null -eq $estimate) { continue }
                                $estimateBasis = if ($null -ne $estimate.PSObject.Properties['QuotaPricingBasis']) { [string]$estimate.QuotaPricingBasis } else { 'api_equivalent' }
                                if ($estimateBasis -ne $resultBasis) {
                                    $restoredEstimates = $restoredEstimates.PSObject.Copy()
                                    $restoredEstimates.$kind = $null
                                }
                            }
                            $script:State.QuotaEstimates = $restoredEstimates
                        }
                    }
                }
            }
        }
        if (-not (& $ownsTask)) { return }
        if ($resultTagValid -and (& $accountUnchanged)) {
            $priorWeeklyReference = if ($script:State.ContainsKey('WeeklyReferenceEstimate')) { $script:State.WeeklyReferenceEstimate } else { $null }
            try { Update-TokenRaderWeeklyReferenceFromResult -Result $result }
            catch {
                [void]$displayFailures.Add('周美元参考更新失败：' + $_.Exception.GetType().Name)
                if ((& $ownsTask) -and (& $accountUnchanged)) {
                    $script:State.WeeklyReferenceEstimate = $priorWeeklyReference
                }
            }
        }
        if (-not (& $ownsTask)) { return }
        if ($displayFailures.Count -gt 0 -and (& $accountUnchanged)) {
            # Revalidate retained amounts against the accepted account/window;
            # an auxiliary failure is not a new successful calibration.
            try { Retain-TokenRaderQuotaEstimatesForCurrentWindow -AccountIdentity $currentTag }
            catch { [void]$displayFailures.Add('额度结果保留失败：' + $_.Exception.GetType().Name) }
            if (-not (& $ownsTask)) { return }
            if (& $accountUnchanged) {
                try { Mark-TokenRaderQuotaEstimatesRetainedAfterFailure }
                catch { [void]$displayFailures.Add('额度保留诊断失败：' + $_.Exception.GetType().Name) }
            }
        }
        if (-not (& $ownsTask)) { return }
        $baselineSnapshots = if ($null -ne $result.PSObject.Properties['BaselineSnapshots']) { $result.BaselineSnapshots } else { @{} }
        $script:State.IntervalCache = [pscustomobject]@{
            BaselineStartedAt = $BaselineStartedAt
            Signature = [string]$result.Signature
            ChangeRevision = if ($null -ne $result.PSObject.Properties['ChangeRevision']) { [Int64]$result.ChangeRevision } else { -1L }
            Result = $result
            BaselineSnapshots = $baselineSnapshots
        }
        Show-IntervalResult -Result $result -Running ([bool]$script:State.IsMeasuring)
        if (-not (& $ownsTask)) { return }
        if ($Final -and $displayFailures.Count -eq 0) { $script:State.IntervalFinalRetry = $null }
        $succeeded = $true
        if ($displayFailures.Count -gt 0) {
            $message = ($displayFailures -join '；') + ' 主测量结果已显示，冻结边界保留；额度可再次查看重试。'
            $script:State.IntervalLastError = $message
            if (& $accountUnchanged) { $script:State.QuotaCalibrationMessage = $message }
            try { Set-TokenRaderLastFailureInfo -Message $message } catch { }
            if (-not (& $ownsTask)) { return }
            try { $script:StatusText.Text = $message } catch { }
        }
    } catch {
        # A rendering/callback failure must not erase a quota calibration that
        # is already valid for the current window. The token result remains
        # available and a manual retry can refresh both quota cards.
        if (-not (& $ownsTask)) { return }
        [void]$displayFailures.Add('时间段结果显示失败：' + $_.Exception.GetType().Name)
        $script:State.QuotaCalibrationMessage = ($displayFailures -join '；')
        $script:State.IntervalLastError = [string]$script:State.QuotaCalibrationMessage
        try { Set-TokenRaderLastFailureInfo -Message ([string]$script:State.IntervalLastError) } catch { }
        if (-not (& $ownsTask)) { return }
        if ($Final) {
            # Rendering is not evidence that the measurement boundary failed.
            # Keep the captured end for a manual retry, never restart counting.
            $script:State.UiState = 'Ready'; $script:State.IsMeasuring = $false
            try { Set-TokenRaderUiState -NewState 'Ready' -StatusMessage ($script:State.IntervalLastError + ' 已保留结束边界，点击“查看结果”重试。') } catch { }
        } elseif ([string]$script:State.UiState -eq 'Measuring') {
            try { Set-TokenRaderUiState -NewState 'Measuring' -StatusMessage ($script:State.IntervalLastError + ' 测量仍然有效，可再次查看。') } catch { }
        } else {
            try { $script:StatusText.Text = $script:State.IntervalLastError } catch { }
        }
        if (-not (& $ownsTask)) { return }
        try { Update-QuotaCards } catch { }
    } finally {
        if (& $ownsTask) {
            $script:State.IntervalComputing = $false
            $script:State.IntervalComputeStopping = $false
            $script:State.IntervalActiveScanRateLimits = $false
            $script:State.IntervalComputeRequestId = 0
            $hasPendingInterval = [bool]$script:State.IntervalComputePending
            if ($succeeded -and $Final) {
                $script:State.UiState = 'Ready'; $script:State.IsMeasuring = $false
                try { Set-TokenRaderUiState -NewState 'Ready' } catch { }
                # The final interval has already synchronized the index. Refresh
                # the selected rolling window from disk and remove snapshots whose
                # window ended more than seven days ago.
                if (& $ownsTask 0L) { Start-TokenRaderUsageHistoryRefresh -PurgeExpired $true }
            } elseif ($succeeded -and $accepted -and -not $hasPendingInterval) {
                # During Measuring the five-minute timer runs an interval preview
                # instead of the idle index-sync path. Refresh the rolling card
                # after that preview so it cannot remain stale throughout a long
                # measurement.
                if (& $ownsTask 0L) { Start-TokenRaderUsageHistoryRefresh }
            }
            if ((& $ownsTask 0L) -and $succeeded -and $script:State.IntervalComputePending -and
                [Int64]$script:State.MeasurementGeneration -eq $effectiveGeneration -and
                $null -ne $script:State.IntervalBaseline) {
                $request = $script:State.IntervalComputePendingRequest
                if ($null -ne $request -and [Int64]$request.Generation -eq $effectiveGeneration -and
                    [DateTimeOffset]$request.BaselineStartedAt -eq [DateTimeOffset]$script:State.IntervalBaseline.StartedAt) {
                    $pendingFailure = ''
                    if ([bool]$request.Final) {
                        $script:State.UiState = 'ComputingFinal'; $script:State.IsMeasuring = $false
                        try { Set-TokenRaderUiState -NewState 'ComputingFinal' }
                        catch { $pendingFailure = '排队结算状态显示失败：' + $_.Exception.GetType().Name }
                    }
                    if ((& $ownsTask 0L) -and [object]::ReferenceEquals($script:State.IntervalComputePendingRequest, $request)) {
                        try {
                            $pendingEndOffsets = if ($null -eq $request.EndOffsets) {
                                $null
                            } else {
                                ConvertTo-TokenRaderOffsetHashtable -Value $request.EndOffsets
                            }
                            Start-TokenRaderIntervalComputeAsync `
                                -Baseline $script:State.IntervalBaseline `
                                -EndOffsets $pendingEndOffsets `
                                -EndRevision $request.EndRevision `
                                -EndedAt $request.EndedAt `
                                -Final ([bool]$request.Final) `
                                -ScanRateLimits ([bool]$request.ScanRateLimits) `
                                -Generation $effectiveGeneration `
                                -RequestId ([Int64]$request.RequestId)
                        } catch {
                            $pendingFailure = '排队时间段查询启动失败：' + $_.Exception.GetType().Name
                        }
                        $pendingRequestId = [Int64]$request.RequestId
                        $pendingWorkerOwned = (& $ownsTask $pendingRequestId) -and
                            $script:State.BackgroundJobs.ContainsKey($pendingRequestId)
                        if ($pendingWorkerOwned) {
                            # Consume the queue only after the replacement owns
                            # a worker. A failed control redraw cannot lose it.
                            if ([object]::ReferenceEquals($script:State.IntervalComputePendingRequest, $request)) {
                                $script:State.IntervalComputePending = $false
                                $script:State.IntervalComputePendingRequest = $null
                            }
                        } elseif ((& $ownsTask 0L) -or (& $ownsTask $pendingRequestId)) {
                            # A launch failure has no worker. Preserve the exact
                            # frozen request as retry evidence before unlocking.
                            $script:State.IntervalComputing = $false
                            $script:State.IntervalComputeStopping = $false
                            $script:State.IntervalActiveScanRateLimits = $false
                            $script:State.IntervalComputeRequestId = 0L
                            if ([bool]$request.Final) {
                                $script:State.IntervalFinalRetry = $request
                                $script:State.UiState = 'Ready'; $script:State.IsMeasuring = $false
                            }
                            if ([object]::ReferenceEquals($script:State.IntervalComputePendingRequest, $request)) {
                                $script:State.IntervalComputePending = $false
                                $script:State.IntervalComputePendingRequest = $null
                            }
                            if (-not $pendingFailure) { $pendingFailure = '排队时间段查询未能创建后台任务；冻结请求已保留，可重试。' }
                            try { Set-TokenRaderUiState -NewState ([string]$script:State.UiState) } catch { }
                        }
                        if ($pendingFailure -and (($pendingWorkerOwned -and (& $ownsTask $pendingRequestId)) -or (& $ownsTask 0L))) {
                            $script:State.IntervalLastError = $pendingFailure
                            try { Set-TokenRaderLastFailureInfo -Message $pendingFailure } catch { }
                            if ((& $ownsTask $pendingRequestId) -or (& $ownsTask 0L)) {
                                try { $script:StatusText.Text = $pendingFailure } catch { }
                            }
                        }
                    }
                } elseif ([object]::ReferenceEquals($script:State.IntervalComputePendingRequest, $request)) {
                    $script:State.IntervalComputePending = $false
                    $script:State.IntervalComputePendingRequest = $null
                }
            }
        }
    }
}

function Update-IntervalView {
    param([switch]$Manual)
    if ($null -eq $script:State.IntervalBaseline) { return }
    if ($null -ne $script:State.IntervalResult) {
        try {
            Show-IntervalResult -Result $script:State.IntervalResult -Running ([bool]$script:State.IsMeasuring)
        } catch {
            # A failed cached render must not prevent the retry below from
            # requesting a fresh result or retaining the final frozen boundary.
            $script:State.IntervalLastError = '显示上次结果失败：' + $_.Exception.Message
            Set-TokenRaderLastFailureInfo -Message ([string]$script:State.IntervalLastError)
            $script:StatusText.Text = $script:State.IntervalLastError + ' 正在重试更新。'
        }
        if ($script:State.UiState -in @('Stopping', 'ComputingFinal')) {
            $script:StatusText.Text = '正在后台结算，当前显示上一次结果…'
        }
    }
    if ($script:State.UiState -eq 'Ready' -and $null -ne $script:State.IntervalFinalRetry) {
        if ([bool]$script:State.IntervalComputing) {
            $script:StatusText.Text = '正在重试冻结时间段结算；当前保留上一次结果…'
            return
        }
        $retry = $script:State.IntervalFinalRetry
        if ([Int64]$retry.Generation -ne [Int64]$script:State.MeasurementGeneration -or
            [DateTimeOffset]$retry.BaselineStartedAt -ne [DateTimeOffset]$script:State.IntervalBaseline.StartedAt) {
            $script:State.IntervalFinalRetry = $null
            return
        }
        Set-TokenRaderUiState -NewState 'ComputingFinal' -StatusMessage '正在按已冻结的结束边界重试结算…'
        Start-TokenRaderIntervalComputeAsync `
            -Baseline $script:State.IntervalBaseline `
            -EndOffsets (ConvertTo-TokenRaderOffsetHashtable -Value $retry.EndOffsets) `
            -EndRevision $retry.EndRevision `
            -EndedAt $retry.EndedAt `
            -Final $true `
            -ScanRateLimits ([bool]$retry.ScanRateLimits) `
            -Generation ([Int64]$retry.Generation)
        return
    }
    if ($Manual -and $script:State.UiState -eq 'Ready' -and
        -not [bool]$script:State.IntervalComputing -and $null -ne $script:State.IntervalEnd) {
        # Re-run the quota-aware result query at the immutable ending captured
        # by Stop.  This lets a second click pick up repaired/indexed quota
        # evidence while guaranteeing that calls appended after Stop cannot
        # change the frozen token or dollar result.
        $frozenEnd = $script:State.IntervalEnd
        Set-TokenRaderUiState -NewState 'ComputingFinal' -StatusMessage '正在按已冻结的结束边界重试结算…'
        Start-TokenRaderIntervalComputeAsync `
            -Baseline $script:State.IntervalBaseline `
            -EndOffsets (ConvertTo-TokenRaderOffsetHashtable -Value $frozenEnd.EndOffsets) `
            -EndRevision $frozenEnd.EndRevision `
            -EndedAt $frozenEnd.EndedAt `
            -Final $true `
            -ScanRateLimits $true `
            -Generation ([Int64]$script:State.MeasurementGeneration)
        return
    }
    if ($script:State.UiState -eq 'Measuring') {
        if ([bool]$script:State.IntervalComputing) {
            if ($Manual -and -not [bool]$script:State.IntervalActiveScanRateLimits) {
                Start-TokenRaderIntervalComputeAsync `
                    -Baseline $script:State.IntervalBaseline `
                    -ScanRateLimits $true `
                    -Generation ([Int64]$script:State.MeasurementGeneration)
            }
            $script:StatusText.Text = if ($null -ne $script:State.IntervalResult) {
                '正在后台更新；当前保留上一次结果，重复请求已合并…'
            } else { '正在后台计算时间段新消耗，重复请求已合并…' }
            return
        }
        # An unchanged watcher revision is an O(1) cache hit. Never enumerate
        # the complete session tree on the WPF dispatcher.
        if (-not $Manual -and $null -ne $script:State.IntervalCache -and
            $null -ne $script:State.IntervalCache.PSObject.Properties['ChangeRevision']) {
            $currentChangeRevision = Get-TokenRaderChangeRevision -SessionsRoot $script:Paths.SessionsRoot
            if ([Int64]$currentChangeRevision -eq [Int64]$script:State.IntervalCache.ChangeRevision) {
                $script:StatusText.Text = '日志未变化，当前显示结果已是最新。'
                return
            }
        }
        Start-TokenRaderIntervalComputeAsync `
            -Baseline $script:State.IntervalBaseline `
            -ScanRateLimits $true `
            -Generation ([Int64]$script:State.MeasurementGeneration)
    }
}

function Update-ProjectView {
    $project = $script:ProjectComboBox.SelectedItem
    if ($null -eq $project) {
        $script:SelectedSessionText.Text = '请选择一个项目'
        $script:UpdatedText.Text = '项目来自 Codex 日志中的 session_meta.cwd'
        $script:ScopeBadgeText.Text = '项目累计'
        Set-EmptyMetrics -Message '尚未选择项目'
        $script:FormulaText.Text = '选择项目后，程序会汇总该目录关联的全部本地 Codex 会话。'
        $script:CaveatText.Text = '只有包含 cwd 元数据的日志才能归入项目。'
        $script:StatusText.Text = '等待选择项目。'
        return
    }

    $key = ([string]$project.ProjectPath).ToLowerInvariant()
    $cached = if ($script:State.ProjectCache.ContainsKey($key)) { $script:State.ProjectCache[$key] } else { $null }
    $result = $null
    if ($null -ne $cached -and [string]$cached.Signature -eq [string]$project.Signature) {
        $result = $cached.Result
    } else {
        $script:StatusText.Text = ('正在汇总项目 {0} 的本地日志…' -f [string]$project.ProjectName)
        try {
            $result = Get-TokenRaderProjectResult -Project $project -SessionsRoot $script:Paths.SessionsRoot -PricingDocument $script:Prices
            $script:State.ProjectCache[$key] = [pscustomobject]@{ Signature = [string]$project.Signature; Result = $result }
        } catch {
            $script:SelectedSessionText.Text = ('项目：{0}' -f [string]$project.ProjectName)
            $script:UpdatedText.Text = [string]$project.ProjectPath
            $script:ScopeBadgeText.Text = '项目累计'
            Set-EmptyMetrics -Message '项目汇总失败'
            $script:FormulaText.Text = '无法完成项目日志汇总。'
            $script:CaveatText.Text = [string]$_.Exception.Message
            $failureMessage = '项目统计失败，请查看提示。' + [Environment]::NewLine + '原因：' + [string]$_.Exception.Message
            Set-TokenRaderLastFailureInfo -Message $failureMessage
            $script:StatusText.Text = '项目统计失败，请查看提示。'
            return
        }
    }

    if ($null -eq $result) {
        Set-EmptyMetrics -Message '该项目尚无可计算的 token_count'
        $script:SelectedSessionText.Text = ('项目：{0}' -f [string]$project.ProjectName)
        $script:UpdatedText.Text = [string]$project.ProjectPath
        $script:ScopeBadgeText.Text = '项目累计'
        $script:StatusText.Text = '项目日志中尚无 Token 记录。'
        return
    }

    $script:SelectedSessionText.Text = ('项目：{0}' -f [string]$project.ProjectName)
    $script:UpdatedText.Text = ('{0} · {1} 个日志 · 最近更新 {2:yyyy-MM-dd HH:mm:ss}' -f
        [string]$project.ProjectPath,
        [int]$project.SessionCount,
        $project.LastWriteTime)
    $script:ScopeBadgeText.Text = '项目累计'
    Set-UsageMetrics -Usage $result.Usage -Model ([string]$result.ModelDisplay)

    $costLabel = Format-TokenRaderUsd ([double]$result.TotalCost)
    $script:UsdCostText.Text = if ($result.CostComplete) { $costLabel } else { $costLabel + '（部分）' }
    $script:CostBreakdownText.Text = ('未缓存 {0} · 缓存 {1} · 输出 {2}' -f
        (Format-TokenRaderUsd ([double]$result.InputCost)),
        (Format-TokenRaderUsd ([double]$result.CachedCost)),
        (Format-TokenRaderUsd ([double]$result.OutputCost)))
    $script:LongContextText.Text = Get-ResultServiceTierSummary -Result $result

    Set-ResultPricing -Result $Result

    $script:FormulaText.Text = '项目累计 = cwd 与所选目录一致的全部本地会话；逐调用汇总，并在同一任务树内去除复制记录。'
    $script:CaveatText.Text = ('共扫描 {0:N0} 条 Token 记录，计入 {1:N0} 条唯一记录，去除任务树重复 {2:N0} 条；覆盖 {3:N0} 个有用量的日志。金额为套餐折算美元参考，非官方美元单价或 Codex 套餐实际账单，不含缓存写入溢价。' -f
        [Int64]$result.RawEvents,
        [Int64]$result.CountedEvents,
        [Int64]$result.DuplicateEventsDropped,
        [Int64]$result.ChangedSessions)
    if ($null -ne $result.PSObject.Properties['HistoryComplete'] -and -not [bool]$result.HistoryComplete) {
        $script:CaveatText.Text += ' 历史未补齐，以上仅为已索引消耗。'
    }
    $script:StatusText.Text = ('项目 {0} 汇总完成；结果会在日志变化或手动刷新后更新。' -f [string]$project.ProjectName)
    Update-QuotaCards
}

function Start-IntervalMeasurement {
    if ([string]$script:State.UiState -notin @('Idle', 'Ready', 'Error')) { return }
    if ([bool]$script:State.HistoryBackfillRunning -or [bool]$script:State.ToolBackfillRunning -or
        [bool]$script:State.UsageHistoryRefreshing -or
        @($script:State.BackgroundJobs.Values | Where-Object { [string]$_.Kind -in @('MeasurementBaseline', 'MeasurementEnd') }).Count -gt 0) { return }
    Reset-MeasurementPricingConfirmation
    $waitForIndex = (-not [bool]$script:State.IndexReady -or [bool]$script:State.IndexSyncing)
    $generation = [Int64]$script:State.MeasurementGeneration + 1
    $requestId = New-TokenRaderRequestId
    $script:State.MeasurementGeneration = $generation
    $script:State.BaselineRequestId = $requestId
    $script:State.EndCaptureRequestId = 0
    $script:State.IntervalComputeRequestId = 0
    $script:State.IntervalComputing = $false
    $script:State.IntervalComputeStopping = $false
    $script:State.IntervalActiveScanRateLimits = $false
    $script:State.IntervalComputePending = $false
    $script:State.IntervalComputePendingRequest = $null
    $script:State.IntervalLastError = ''
    # Keep the last valid result and evidence until recent-history preparation
    # succeeds. A cancelled or incomplete preparation must not erase them.
    $script:State.PendingMeasurementStart = $waitForIndex
    $displayFailures = New-Object System.Collections.Generic.List[string]
    try { Retain-TokenRaderQuotaEstimatesForCurrentWindow }
    catch { [void]$displayFailures.Add('额度结果保留失败：' + $_.Exception.GetType().Name) }
    if ($script:WindowClosing -or [Int64]$script:State.MeasurementGeneration -ne $generation -or
        [Int64]$script:State.BaselineRequestId -ne $requestId) { return }
    if ($null -eq $script:State.QuotaEstimates) {
        $script:State.QuotaCalibrationMessage = '美元总额需通过一次使额度百分比上升的时间段测量进行反推。'
    }
    $script:State.ViewMode = 'interval'
    try { Update-QuotaCards }
    catch { [void]$displayFailures.Add('额度卡显示失败：' + $_.Exception.GetType().Name) }
    if ($script:WindowClosing -or [Int64]$script:State.MeasurementGeneration -ne $generation -or
        [Int64]$script:State.BaselineRequestId -ne $requestId) { return }
    if ($waitForIndex) {
        if (-not [bool]$script:State.IndexSyncing) {
            Start-TokenRaderIndexSyncAsync -FullReconcile $true -Startup $true
        }
        if ($script:WindowClosing -or [Int64]$script:State.MeasurementGeneration -ne $generation -or
            [Int64]$script:State.BaselineRequestId -ne $requestId) { return }
        # The index launcher requires an operable old UI state. Only after it
        # owns a worker (or we wait on one) commit Starting before redrawing.
        $script:State.UiState = 'Starting'; $script:State.IsMeasuring = $false
        try { Set-TokenRaderUiState -NewState 'Starting' -StatusMessage '准备中：正在等待后台索引完成，完成后会自动开始计时…' }
        catch { [void]$displayFailures.Add('准备状态显示失败：' + $_.Exception.GetType().Name) }
    } else {
        $script:State.UiState = 'Starting'; $script:State.IsMeasuring = $false
        try { Set-TokenRaderUiState -NewState 'Starting' -StatusMessage '核对最近24小时已有进度，仅补齐缺少内容；完成后开始计时，可取消…' }
        catch { [void]$displayFailures.Add('准备状态显示失败：' + $_.Exception.GetType().Name) }
        if ($script:WindowClosing -or [Int64]$script:State.MeasurementGeneration -ne $generation -or
            [Int64]$script:State.BaselineRequestId -ne $requestId) { return }
        try { Start-TokenRaderMeasurementBaselineAsync -Generation $generation -RequestId $requestId }
        catch {
            $launchError = '开始计算准备启动失败：' + $_.Exception.GetType().Name
            if ($script:WindowClosing -or [Int64]$script:State.MeasurementGeneration -ne $generation -or
                [Int64]$script:State.BaselineRequestId -ne $requestId) { return }
            if ($script:State.BackgroundJobs.ContainsKey($requestId)) {
                Request-TokenRaderBackgroundStop -Job $script:State.BackgroundJobs[$requestId]
            }
            if ($script:WindowClosing -or [Int64]$script:State.MeasurementGeneration -ne $generation -or
                [Int64]$script:State.BaselineRequestId -ne $requestId) { return }
            Fail-TokenRaderMeasurementRequest -Generation $generation -RequestId $requestId -Final $false -Message $launchError
            return
        }
    }
    if ($script:WindowClosing -or [Int64]$script:State.MeasurementGeneration -ne $generation -or
        [Int64]$script:State.BaselineRequestId -ne $requestId) { return }
    if ($displayFailures.Count -gt 0) {
        $message = ($displayFailures -join '；') + ' 准备任务已启动或正在等待索引，冻结边界与已有结果保留。'
        try { Set-TokenRaderLastFailureInfo -Message $message } catch { }
        if ($script:WindowClosing -or [Int64]$script:State.MeasurementGeneration -ne $generation -or
            [Int64]$script:State.BaselineRequestId -ne $requestId) { return }
        try { $script:StatusText.Text = $message } catch { }
    }
}

function Cancel-TokenRaderMeasurementPreparation {
    if ([string]$script:State.UiState -ne 'Starting') { return }
    $script:State.MeasurementGeneration = [Int64]$script:State.MeasurementGeneration + 1L
    $script:State.PendingMeasurementStart = $false
    $script:State.BaselineRequestId = 0L
    $script:State.EndCaptureRequestId = 0L
    $script:State.IntervalComputeRequestId = 0L
    $script:State.IntervalComputing = $false
    $script:State.IntervalComputeStopping = $false
    $script:State.IntervalActiveScanRateLimits = $false
    $script:State.IntervalComputePending = $false
    $script:State.IntervalComputePendingRequest = $null

    foreach ($job in @($script:State.BackgroundJobs.Values)) {
        if ([string]$job.Kind -notin @('IndexSync', 'MeasurementBaseline')) { continue }
        if ([string]$job.Kind -eq 'IndexSync') {
            $script:State.IndexSyncStopping = $true
        }
        Request-TokenRaderBackgroundStop -Job $job
    }
    Set-TokenRaderUiState -NewState 'Idle' -StatusMessage '已取消准备；正在停止后台线程，退出前不会启动同类新任务。'
}

function Stop-IntervalMeasurement {
    if ([string]$script:State.UiState -eq 'Starting') {
        Cancel-TokenRaderMeasurementPreparation
        return
    }
    if ([string]$script:State.UiState -ne 'Measuring' -or $null -eq $script:State.IntervalBaseline) { return }
    $generation = [Int64]$script:State.MeasurementGeneration
    $requestId = New-TokenRaderRequestId
    $script:State.EndCaptureRequestId = $requestId
    $script:State.ViewMode = 'interval'
    Set-TokenRaderUiState -NewState 'Stopping' -StatusMessage '正在后台冻结结束位置…'
    Start-TokenRaderMeasurementEndAsync `
        -Baseline $script:State.IntervalBaseline `
        -Generation $generation `
        -RequestId $requestId
}

function Set-TokenRaderQuotaPlanSelection {
    param([AllowEmptyString()][string]$PlanType = '', [bool]$FiveHourNotApplicable = $false)
    if ($script:State.IntervalComputing -or $script:State.UiState -in @('Starting','Stopping','ComputingFinal')) { return $false }
    $plan=$PlanType.Trim().ToLowerInvariant()
    $currentPlan=([string]$script:State.QuotaPlanSelection).Trim().ToLowerInvariant()
    if ($plan -eq $currentPlan) {
        # A display-only 5-hour choice must not discard weekly evidence or
        # request another interval calculation at the frozen measurement end.
        $script:State.FiveHourNotApplicable=$FiveHourNotApplicable
        Update-QuotaCards -DisplayOnly
        return $true
    }
    $script:State.QuotaPlanSelection=$plan
    $script:State.FiveHourNotApplicable=$FiveHourNotApplicable
    $script:State.QuotaEstimates=$null
    $script:State.WeeklyReferenceEstimate=$null
    $script:State.QuotaEstimateAccountIdentity=''
    $script:State.QuotaDiagnostics=$null
    $script:State.IntervalCache=$null
    $script:State.RateLimits=Select-TokenRaderQuotaPlan -RateLimits $script:State.RateLimits -PlanType $plan
    $script:QuotaPlanButton.Content=if ($plan) { '当前套餐：'+$plan+'（已确认）…' } else { '当前套餐：自动识别…' }
    $script:State.QuotaCalibrationMessage=if ($plan) { '按已确认套餐 '+$plan+' 更新额度；主测量累计保持不变。' } else { '已恢复自动识别额度来源。' }
    Update-QuotaCards
    if ($null -ne $script:State.IntervalBaseline) { Update-IntervalView -Manual }
    return $true
}

function Show-TokenRaderQuotaPlanDialog {
    if ($script:State.IntervalComputing -or $script:State.UiState -in @('Starting','Stopping','ComputingFinal')) {
        $script:StatusText.Text='请等待本次结果计算完成后再确认套餐。'
        return
    }
    $dialog=New-Object Windows.Window
    $dialog.Title='确认当前套餐（升级后）';$dialog.Owner=$script:Window
    $dialog.Width=460;$dialog.SizeToContent='Height';$dialog.WindowStartupLocation='CenterOwner';$dialog.ResizeMode='NoResize'
    $panel=New-Object Windows.Controls.StackPanel;$panel.Margin='20';$dialog.Content=$panel
    $help=New-Object Windows.Controls.TextBlock;$help.TextWrapping='Wrap';$help.Text='请选择你当前实际使用的套餐日志标识。升级后旧进程可能继续写旧套餐快照；本选择只筛选额度来源，不改主测量消耗，也不证明账号身份。选择仅在本次程序运行中保留，账号标签变化时清除。';$help.Margin='0,0,0,12';[void]$panel.Children.Add($help)
    $combo=New-Object Windows.Controls.ComboBox;$combo.MinWidth=300;$combo.Margin='0,0,0,12'
    $auto=New-Object Windows.Controls.ComboBoxItem;$auto.Content='自动识别（冲突时不猜测）';$auto.Tag='';[void]$combo.Items.Add($auto);$combo.SelectedItem=$auto
    $plans=New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($knownPlan in @('free','go','plus','pro','team','edu','enterprise')) { [void]$plans.Add($knownPlan) }
    foreach($kind in @('FiveHour','Weekly')) {
        if($null-eq$script:State.RateLimits){continue};$window=$script:State.RateLimits.$kind
        if($null-eq$window){continue}
        if($window.PlanType){[void]$plans.Add([string]$window.PlanType)}
        if($null-ne$window.PSObject.Properties['ScopeCandidates']) {foreach($candidate in @($window.ScopeCandidates)){if($candidate.PlanType){[void]$plans.Add([string]$candidate.PlanType)}}}
    }
    if($script:State.QuotaPlanSelection){[void]$plans.Add([string]$script:State.QuotaPlanSelection)}
    $planLabels=@{free='Free';go='Go';plus='Plus';pro='Pro（5x/20x，日志通常仅提供 pro）';team='Business / Team（team）';business='Business（business）';edu='Edu';enterprise='Enterprise'}
    foreach($plan in @($plans|Sort-Object)) {$item=New-Object Windows.Controls.ComboBoxItem;$item.Content=if($planLabels.ContainsKey($plan)){$planLabels[$plan]}else{'其他日志标识：'+$plan};$item.Tag=$plan;[void]$combo.Items.Add($item);if($plan-eq$script:State.QuotaPlanSelection){$combo.SelectedItem=$item}}
    [void]$panel.Children.Add($combo)
    $noFive=New-Object Windows.Controls.CheckBox
    $noFive.Content='本账号无 5 小时限制（人工确认，仅停用 5 小时卡）'
    $noFive.IsChecked=$script:State.ContainsKey('FiveHourNotApplicable') -and [bool]$script:State.FiveHourNotApplicable
    $noFive.Margin='0,0,0,12';[void]$panel.Children.Add($noFive)
    $ok=New-Object Windows.Controls.Button;$ok.Content='确认并更新额度';$ok.Padding='12,7';$ok.IsDefault=$true
    $ok.Add_Click({$dialog.DialogResult=$true});[void]$panel.Children.Add($ok)
    if($dialog.ShowDialog()-eq$true){[void](Set-TokenRaderQuotaPlanSelection -PlanType ([string]$combo.SelectedItem.Tag) -FiveHourNotApplicable ([bool]$noFive.IsChecked))}
}

function Reset-MeasurementPricingConfirmation {
    $defaults = @{}
    foreach ($price in @($script:Prices.models)) { $defaults[[string]$price.id] = 'default' }
    $samePolicy = $script:State.ContainsKey('ManualServiceTiers') -and $script:State.ManualServiceTiers.Count -eq $defaults.Count
    if ($samePolicy) {
        foreach ($id in $defaults.Keys) {
            if (-not $script:State.ManualServiceTiers.ContainsKey($id) -or [string]$script:State.ManualServiceTiers[$id] -ne 'default') { $samePolicy=$false; break }
        }
    }
    if (-not $samePolicy) {
        $script:State.QuotaEstimates = $null
        $script:State.WeeklyReferenceEstimate = $null
        $script:State.QuotaEstimateAccountIdentity = ''
    }
    $script:State.ManualServiceTiers = $defaults
    if ($null -ne $script:MeasurementPricingButton) { $script:MeasurementPricingButton.Content = '本次计价模式（人工确认）…' }
}

function Set-MeasurementPricingConfirmation {
    param([Parameter(Mandatory = $true)][AllowEmptyCollection()][hashtable]$Selections)
    if ($script:State.UiState -notin @('Measuring', 'Ready') -or $null -eq $script:State.IntervalBaseline -or
        [bool]$script:State.IntervalComputing) { return $false }
    $clean = @{}
    foreach ($model in $Selections.Keys) {
        $tier = ConvertTo-TokenRaderServiceTier ([string]$Selections[$model])
        if ($tier -notin @('default', 'priority', 'ultrafast')) { continue }
        $basePrice = Resolve-TokenRaderPrice -Model ([string]$model) -PricingDocument $script:Prices
        if ($null -eq $basePrice) { continue }
        if ($null -eq (Resolve-TokenRaderServiceTierPrice -Price $basePrice -ServiceTier $tier)) { return $false }
        $clean[[string]$model] = $tier
    }
    $samePolicy = $script:State.ContainsKey('ManualServiceTiers') -and $null -ne $script:State.ManualServiceTiers -and
        $script:State.ManualServiceTiers.Count -eq $clean.Count
    if ($samePolicy) {
        foreach ($id in $clean.Keys) {
            if (-not $script:State.ManualServiceTiers.ContainsKey($id) -or
                [string]$script:State.ManualServiceTiers[$id] -ne [string]$clean[$id]) { $samePolicy = $false; break }
        }
    }
    if ($samePolicy) {
        # Reconfirming identical pricing must not blank the quota while a
        # redundant recomputation is pending (or later fails).
        Update-QuotaCards
        return $true
    }
    $script:State.ManualServiceTiers = $clean
    # Results priced under a different assumption cannot calibrate this one.
    $script:State.QuotaEstimates = $null
    $script:State.WeeklyReferenceEstimate = $null
    $script:State.QuotaEstimateAccountIdentity = ''
    $script:State.IntervalCache = $null
    $script:State.QuotaCalibrationMessage = '正在按本次计价模式重新计算额度…'
    $script:MeasurementPricingButton.Content = if ($clean.Count -gt 0) { '本次计价模式（人工确认）…' } else { '本次计价模式…' }
    Update-QuotaCards
    Update-IntervalView -Manual
    return $true
}

function Show-MeasurementPricingDialog {
    if ($script:State.UiState -notin @('Measuring', 'Ready') -or $null -eq $script:State.IntervalBaseline) { return }
    if ([bool]$script:State.IntervalComputing) {
        $script:StatusText.Text = '请等待本次结果更新完成后，再确认计价模式。'
        return
    }
    $dialog = New-Object Windows.Window
    $dialog.Title = '本次测量：人工确认计价模式'
    $dialog.Owner = $script:Window
    $dialog.Width = 560
    $dialog.Height = 590
    $dialog.WindowStartupLocation = 'CenterOwner'
    $dialog.Background = [Windows.Media.Brushes]::White
    $panel = New-Object Windows.Controls.DockPanel
    $panel.Margin = '16'
    $dialog.Content = $panel
    $note = New-Object Windows.Controls.TextBlock
    $note.Text = '各模型默认确认为普通模式；可按模型选择支持的 Fast 或 Ultrafast。各选项显示该模型的套餐内含额度倍率，不再叠加 API 快速倍率；长上下文按下方逐模型规则估算。Ultrafast 不是推理强度 ultra。仅补足本次测量及校准的缺失模式，明确日志模式优先；不修改日志或周期历史，新测量恢复普通模式。'
    $note.TextWrapping = 'Wrap'
    $note.Margin = '0,0,0,14'
    [Windows.Controls.DockPanel]::SetDock($note, 'Top')
    [void]$panel.Children.Add($note)
    $buttons = New-Object Windows.Controls.StackPanel
    $buttons.Orientation = 'Horizontal'
    $buttons.HorizontalAlignment = 'Right'
    $buttons.Margin = '0,12,0,0'
    [Windows.Controls.DockPanel]::SetDock($buttons, 'Bottom')
    [void]$panel.Children.Add($buttons)
    $apply = New-Object Windows.Controls.Button
    $apply.Content = '确认并重新计算'
    $apply.Padding = '12,7'
    $apply.Tag = $dialog
    $apply.Add_Click({ param($sender, $eventArgs) $sender.Tag.DialogResult = $true })
    [void]$buttons.Children.Add($apply)
    $cancel = New-Object Windows.Controls.Button
    $cancel.Content = '取消'
    $cancel.Padding = '12,7'
    $cancel.Margin = '8,0,0,0'
    $cancel.IsCancel = $true
    [void]$buttons.Children.Add($cancel)
    $scroll = New-Object Windows.Controls.ScrollViewer
    $scroll.VerticalScrollBarVisibility = 'Auto'
    [void]$panel.Children.Add($scroll)
    $list = New-Object Windows.Controls.StackPanel
    $scroll.Content = $list
    $selectors = @{}
    foreach ($price in @(Get-TokenRaderCurrentPricingModels -PricingDocument $script:Prices)) {
        $row = New-Object Windows.Controls.StackPanel
        $row.Orientation = 'Horizontal'
        $row.Margin = '0,0,0,10'
        $label = New-Object Windows.Controls.TextBlock
        $label.Text = [string]$price.displayName
        $label.Width = 225
        $label.VerticalAlignment = 'Center'
        [void]$row.Children.Add($label)
        $combo = New-Object Windows.Controls.ComboBox
        $combo.Width = 240
        foreach ($choice in @(@('', '未确认（普通价参考）'), @('default', '确认普通模式'), @('priority', '确认 Fast 模式'), @('ultrafast', '确认 Ultrafast 模式'))) {
            $choiceLabel = $choice[1]
            if ($choice[0] -in @('priority', 'ultrafast')) {
                $tierRule = Resolve-TokenRaderServiceTierPrice -Price $price -ServiceTier ([string]$choice[0])
                if ($null -eq $tierRule) { continue }
                $choiceLabel += '（{0}×）' -f $tierRule.referenceModeMultiplier
            }
            $item = New-Object Windows.Controls.ComboBoxItem
            $item.Tag = $choice[0]
            $item.Content = $choiceLabel
            [void]$combo.Items.Add($item)
            if ($script:State.ManualServiceTiers.ContainsKey([string]$price.id) -and
                [string]$script:State.ManualServiceTiers[[string]$price.id] -eq [string]$choice[0]) { $combo.SelectedItem = $item }
        }
        if ($combo.SelectedIndex -lt 0) { $combo.SelectedIndex = 0 }
        $selectors[[string]$price.id] = $combo
        [void]$row.Children.Add($combo)
        [void]$list.Children.Add($row)
    }
    if ($dialog.ShowDialog() -eq $true) {
        # Hidden historical models retain their existing assumptions for old calls.
        $selections = @{} + $script:State.ManualServiceTiers
        foreach ($model in $selectors.Keys) {
            $value = [string]$selectors[$model].SelectedItem.Tag
            if ($value -ne '') { $selections[$model] = $value } else { $selections.Remove($model) }
        }
        if (-not (Set-MeasurementPricingConfirmation -Selections $selections)) {
            $script:StatusText.Text = '后台状态已变化，本次模式确认尚未应用；请在结果更新完成后重试。'
        }
    }
}

function Get-ServiceTierLabel {
    param([string]$ServiceTier = '')
    switch (ConvertTo-TokenRaderServiceTier $ServiceTier) {
        'priority' { return '快速 Fast' }
        'ultrafast' { return '超快速 Ultrafast' }
        'default' { return '普通' }
        '' { return '模式未知（普通价参考）' }
        default { return $ServiceTier }
    }
}

function Get-ResultServiceTierSummary {
    param($Result)
    $counts = @{}
    foreach ($item in @($Result.Items)) {
        $tier = if ($null -ne $item.PSObject.Properties['ServiceTier']) { ConvertTo-TokenRaderServiceTier ([string]$item.ServiceTier) } else { '' }
        if (-not $counts.ContainsKey($tier)) { $counts[$tier] = 0L }
        $counts[$tier] += [Int64]$item.Events
    }
    $parts = @(foreach ($tier in @($counts.Keys | Sort-Object)) { '{0} {1:N0} 次' -f (Get-ServiceTierLabel $tier), $counts[$tier] })
    $longEvents = 0L
    foreach ($item in @($Result.Items)) {
        if ($null -ne $item.PSObject.Properties['LongContext'] -and [bool]$item.LongContext) { $longEvents += [Int64]$item.Events }
    }
    if ($longEvents -gt 0) { $parts += '长上下文 {0:N0} 次' -f $longEvents }
    $manualEvents = 0L
    foreach ($item in @($Result.Items)) {
        if ($null -ne $item.PSObject.Properties['ServiceTierSource'] -and [string]$item.ServiceTierSource -eq 'manual_confirmation') {
            $manualEvents += [Int64]$item.Events
        }
    }
    if ($manualEvents -gt 0) { $parts += '模式人工确认 {0:N0} 次' -f $manualEvents }
    $parts += '逐模型订阅参考规则'
    return ($parts -join ' · ')
}

function Set-ResultPricing {
    param($Result)
    $items = @($Result.Items)
    $tiers = @($items | ForEach-Object { if ($null -ne $_.PSObject.Properties['ServiceTier']) { ConvertTo-TokenRaderServiceTier ([string]$_.ServiceTier) } else { '' } } | Sort-Object -Unique)
    $price = $null
    $inputMultiplier = 1.0
    $outputMultiplier = 1.0
    $contextKinds = @($items | ForEach-Object { if ($null -ne $_.PSObject.Properties['LongContext']) { [bool]$_.LongContext } else { $false } } | Sort-Object -Unique)
    $label = if (@($Result.Models).Count -eq 0) { '等待调用' } elseif (@($Result.Models).Count -gt 1) { '多模型' } elseif ($tiers.Count -gt 1) { '混合模式' } else { '未公布' }
    $unpricedItems = @($items | Where-Object { $null -ne $_.PSObject.Properties['Cost'] -and $null -ne $_.Cost -and -not [bool]$_.Cost.Known })
    if (@($Result.Models).Count -eq 1 -and $tiers.Count -le 1 -and $unpricedItems.Count -eq 0) {
        $tier = if ($tiers.Count -eq 1) { [string]$tiers[0] } else { '' }
        $basePrice = Resolve-TokenRaderPrice -Model ([string]$Result.Models[0]) -PricingDocument $script:Prices
        $price = Resolve-TokenRaderServiceTierPrice -Price $basePrice -ServiceTier $tier
        if ($contextKinds.Count -gt 1) { $price = $null; $label = '混合上下文' }
        elseif ($null -ne $price -and $contextKinds.Count -eq 1 -and $contextKinds[0]) {
            $rule = Resolve-TokenRaderLongContextPricing -Price $price -Usage ([pscustomobject]@{ Input = 0L }) -Scope call -LongContextApplied $true
            $inputMultiplier = [double]$rule.InputMultiplier
            $outputMultiplier = [double]$rule.OutputMultiplier
        }
    }
    $script:InputPriceText.Text = if ($null -ne $price) { '$' + ([double]$price.input * $inputMultiplier).ToString('0.###') } else { $label }
    $script:CachedPriceText.Text = if ($null -ne $price) { '$' + ([double]$price.cachedInput * $inputMultiplier).ToString('0.###') } else { $label }
    $script:OutputPriceText.Text = if ($null -ne $price) { '$' + ([double]$price.output * $outputMultiplier).ToString('0.###') } else { $label }
    $script:State.CurrentPriceUrl = if ($null -ne $price) { [string]$price.source } else { '' }
    $script:OpenPricingButton.IsEnabled = $null -ne $price
}

function Set-PricingTable {
    $subscriptionReference = $null -ne $script:Prices.PSObject.Properties['PricingBasis'] -and
        [string]$script:Prices.PricingBasis -eq 'subscription_reference_v1'
    # Use the same projected prices as calculation; never reapply mode/API multipliers here.
    $contexts = if ($subscriptionReference) { @('≤272,000 输入', '>272,000 输入（长上下文）') } else { @('标准 API（兼容）') }
    $rows = foreach ($entry in @(Get-TokenRaderCurrentPricingModels -PricingDocument $script:Prices)) {
        $modes = @([pscustomobject]@{ Label = '普通'; Price = $entry })
        if ($null -ne $entry.PSObject.Properties['serviceTiers']) {
            foreach ($tier in $entry.serviceTiers.PSObject.Properties) {
                $modes += [pscustomobject]@{ Label = Get-ServiceTierLabel $tier.Name; Price = $tier.Value }
            }
        }
        foreach ($mode in $modes) {
            foreach ($context in $contexts) {
                $contextUsage = [pscustomobject]@{ Input = $(if ($context.StartsWith('>')) { 272001L } else { 272000L }) }
                $contextRule = Resolve-TokenRaderLongContextPricing -Price $mode.Price -Usage $contextUsage -Scope call
                [pscustomobject]@{
                    Model = ([string]$entry.displayName) + ' · ' + $mode.Label
                    Context = $context
                    ContextEvidence = if (-not $subscriptionReference) { 'API 兼容规则' } elseif ($entry.longContextPolicy -eq 'subscription_no_surcharge') { '订阅长上下文不附加倍率；Token 数仍影响消耗' } elseif ($entry.longContextThreshold -gt 0) { '用户确认的 API 式长上下文估算；非官方订阅倍率' } else { '应用参考同价；无已配置附加倍率' }
                    Input = '$' + ([double]$mode.Price.input * $contextRule.InputMultiplier).ToString('0.###')
                    Cached = '$' + ([double]$mode.Price.cachedInput * $contextRule.InputMultiplier).ToString('0.###')
                    Output = '$' + ([double]$mode.Price.output * $contextRule.OutputMultiplier).ToString('0.###')
                    CacheWrite = if ($subscriptionReference) { '$' + ([double]$mode.Price.input * $contextRule.InputMultiplier).ToString('0.###') } else { '见 API 规则' }
                }
            }
        }
    }
    $script:PricingDataGrid.ItemsSource = @($rows)
    $script:PricingVerifiedText.Text = ('美元参考 / 1M tokens · 订阅规则核对于 {0} · 非官方美元单价' -f [string]$script:Prices.verifiedAt)
}

function Update-UsageView {
    if ($script:State.Refreshing) { return }
    if ([string]$script:State.ViewMode -eq 'interval') {
        Update-IntervalView
        return
    }
    if ((Get-SelectedScope) -eq 'project') {
        Update-ProjectView
        return
    }
    $selected = $script:SessionListBox.SelectedItem
    if ($null -eq $selected) {
        $script:SelectedSessionText.Text = '请选择一个会话'
        $script:UpdatedText.Text = '等待日志数据'
        Set-EmptyMetrics
        return
    }

    $script:StatusText.Text = '正在读取本地 token 计数…'

    # 尝试从 SQLite 索引获取会话数据（秒级 → 毫秒级）
    $snapshot = $null
    $index = Get-TokenRaderIndex
    if ($null -ne $index) {
        $sessionId = [string]$selected.SessionId
        $indexTable = Get-TokenRaderIndexRecords -SessionId $sessionId
        if ($null -ne $indexTable -and $indexTable.Rows.Count -gt 0) {
            $snapshot = ConvertFrom-TokenRaderIndexRecord -Row $indexTable.Rows[0] -FilePath ([string]$selected.FilePath)
        }
    }
    if ($null -eq $snapshot) {
        $snapshot = Get-TokenRaderUsageSnapshot -FilePath ([string]$selected.FilePath)
    }
    $script:State.LastSnapshot = $snapshot
    if ($null -eq $snapshot) {
        $script:SelectedSessionText.Text = ('会话 {0}' -f [string]$selected.ShortId)
        $script:UpdatedText.Text = '该日志尚未写入有效 token_count 记录'
        Set-EmptyMetrics -Message '尚无可计算的 token 数据'
        $script:StatusText.Text = '未找到 token_count；Codex 完成首次模型调用后会自动出现。'
        return
    }
    Merge-LatestRateLimits -Candidate $snapshot.RateLimits

    $scope = Get-SelectedScope
    $usage = if ($scope -eq 'call') { $snapshot.Call } else { $snapshot.Task }
    $sessionMetadata = Get-TokenRaderSessionMetadata -FilePath ([string]$selected.FilePath)
    $isInheritedTask = $scope -eq 'task' -and (
        -not [string]::IsNullOrWhiteSpace([string]$sessionMetadata.ParentThreadId) -or
        -not [string]::IsNullOrWhiteSpace([string]$sessionMetadata.ForkedFromId)
    )
    $scopeLabel = if ($scope -eq 'call') { '最后一次调用' } elseif ($isInheritedTask) { '整次任务（含继承）' } else { '整次任务' }
    $script:ScopeBadgeText.Text = $scopeLabel
    $script:SelectedSessionText.Text = ('会话 {0}' -f [string]$selected.ShortId)
    $script:UpdatedText.Text = ('计数更新 {0:yyyy-MM-dd HH:mm:ss} · 日志 {1}' -f $snapshot.Timestamp, [string]$selected.DisplayName)

    $model = if ([string]::IsNullOrWhiteSpace([string]$snapshot.Model)) { '未知模型' } else { [string]$snapshot.Model }
    Set-UsageMetrics -Usage $usage -Model $model
    if (-not [string]::IsNullOrWhiteSpace([string]$snapshot.PlanType)) {
        $script:PlanText.Text = ('计划快照：{0}' -f [string]$snapshot.PlanType)
    }

    if ($isInheritedTask) {
        $basePrice = Resolve-TokenRaderPrice -Model ([string]$snapshot.Model) -PricingDocument $script:Prices
        $price = Resolve-TokenRaderServiceTierPrice -Price $basePrice -ServiceTier ([string]$snapshot.ServiceTier)
        $script:UsdCostText.Text = '不计算'
        $script:CostBreakdownText.Text = '该子任务的累计值含父任务历史，直接计价会重复放大'
        $script:LongContextText.Text = '请改看“最后一次调用”或使用开始/结束时间段'
        if ($null -eq $price) {
            $script:InputPriceText.Text = '未公布'
            $script:CachedPriceText.Text = '未公布'
            $script:OutputPriceText.Text = '未公布'
            $script:OpenPricingButton.IsEnabled = $false
            $script:State.CurrentPriceUrl = ''
        } else {
            $script:InputPriceText.Text = ('$' + ([double]$price.input).ToString('0.###'))
            $script:CachedPriceText.Text = ('$' + ([double]$price.cachedInput).ToString('0.###'))
            $script:OutputPriceText.Text = ('$' + ([double]$price.output).ToString('0.###'))
            $script:State.CurrentPriceUrl = [string]$price.source
            $script:OpenPricingButton.IsEnabled = $true
        }
        $script:FormulaText.Text = '子任务日志会继承父任务的累计 token；为避免把同一批调用重复计费，此处不按 total_token_usage 计算美元。'
        $script:CaveatText.Text = '所选日志是派生/子任务。Token 数仍按日志原值显示，但累计美元不可靠；“最后一次调用”只计算最近一调用，“开始/结束”时间段会按任务树去重并按每次调用的实际模型分别计价。'
        $script:StatusText.Text = ('已读取 {0} · {1} · 已阻止继承用量重复计费' -f $model, $scopeLabel)
        Update-QuotaCards
        return
    }

    if ($scope -eq 'task') {
        $taskResult = Get-TokenRaderSessionResult -FilePath ([string]$selected.FilePath) -SessionsRoot $script:Paths.SessionsRoot -PricingDocument $script:Prices
        if ($null -eq $taskResult -or -not $taskResult.CostComplete) {
            $script:UsdCostText.Text = if ($null -ne $taskResult) { (Format-TokenRaderUsd ([double]$taskResult.TotalCost)) + '（部分）' } else { '$0.0000（部分）' }
            $script:CostBreakdownText.Text = if ($null -ne $taskResult) {
                ('未缓存 {0} · 缓存 {1} · 输出 {2}' -f
                    (Format-TokenRaderUsd ([double]$taskResult.InputCost)),
                    (Format-TokenRaderUsd ([double]$taskResult.CachedCost)),
                    (Format-TokenRaderUsd ([double]$taskResult.OutputCost)))
            } else { '' }
        } else {
            $script:UsdCostText.Text = Format-TokenRaderUsd ([double]$taskResult.TotalCost)
            $script:CostBreakdownText.Text = ('未缓存 {0} · 缓存 {1} · 输出 {2}' -f
                (Format-TokenRaderUsd ([double]$taskResult.InputCost)),
                (Format-TokenRaderUsd ([double]$taskResult.CachedCost)),
                (Format-TokenRaderUsd ([double]$taskResult.OutputCost)))
        }
        $taskModels = @($taskResult.Models)
        Set-ResultPricing -Result $taskResult
        $script:LongContextText.Text = Get-ResultServiceTierSummary -Result $taskResult
        $script:FormulaText.Text = '整次任务按每次调用的实际模型分别计价，再汇总未缓存输入、缓存输入和输出金额。'
        $script:CaveatText.Text = '整次任务逐调用识别模型、模式和上下文，金额为套餐折算美元参考，长上下文规则见计费标准。Fast / Ultrafast 倍率已包含，不叠加 API 快速倍率；不含缓存写入溢价、工具调用、区域处理或 Batch/Flex，非官方美元单价或账单。账号切换前的历史仍无法仅凭日志可靠归属。'
        $script:StatusText.Text = ('已读取 {0:N0} 次唯一调用 · {1} · 本地处理完成' -f $taskResult.CountedEvents, $scopeLabel)
        Update-QuotaCards
        return
    }

    $cost = Get-TokenRaderCost -Usage $usage -Model ([string]$snapshot.Model) -PricingDocument $script:Prices -Scope $scope `
        -RequestInputObservable $(if ($null -ne $snapshot.PSObject.Properties['CallDerived']) { -not [bool]$snapshot.CallDerived } else { $true }) `
        -ModelContextWindow ([Int64]$(if ($null -ne $snapshot.PSObject.Properties['ModelContextWindow']) { $snapshot.ModelContextWindow } else { 0 })) `
        -CacheCreationTokens ([Int64]$(if ($null -ne $snapshot.PSObject.Properties['CacheCreationTokens']) { $snapshot.CacheCreationTokens } else { 0 })) `
        -CacheWriteObservable $(if ($null -ne $snapshot.PSObject.Properties['CacheWriteObservable']) { [bool]$snapshot.CacheWriteObservable } else { $false }) -ServiceTier ([string]$snapshot.ServiceTier)
    if (-not $cost.Known) {
        $script:UsdCostText.Text = '无法估算'
        $script:CostBreakdownText.Text = '该模型或服务模式没有匹配到套餐折算参考价格'
        if ($cost.PricingReason -eq 'missing_request_input') {
            $script:CostBreakdownText.Text = '缺少单次输入证据，无法确定长上下文价格'
        }
        $script:LongContextText.Text = '价格未知，不按 $0 处理'
        $script:InputPriceText.Text = '未公布'
        $script:CachedPriceText.Text = '未公布'
        $script:OutputPriceText.Text = '未公布'
        $script:OpenPricingButton.IsEnabled = $false
        $script:State.CurrentPriceUrl = ''
        $script:FormulaText.Text = '请在 pricing.json 中加入经过官方页面核对的模型价格后再估算。'
    } else {
        $script:UsdCostText.Text = Format-TokenRaderUsd ([double]$cost.TotalCost)
        $script:CostBreakdownText.Text = ('未缓存 {0} · 缓存 {1} · 输出 {2}' -f
            (Format-TokenRaderUsd ([double]$cost.InputCost)),
            (Format-TokenRaderUsd ([double]$cost.CachedCost)),
            (Format-TokenRaderUsd ([double]$cost.OutputCost)))
        $price = $cost.Price
        $script:InputPriceText.Text = ('$' + ([double]$price.input * $cost.InputMultiplier).ToString('0.###'))
        $script:CachedPriceText.Text = ('$' + ([double]$price.cachedInput * $cost.InputMultiplier).ToString('0.###'))
        $script:OutputPriceText.Text = ('$' + ([double]$price.output * $cost.OutputMultiplier).ToString('0.###'))
        $script:State.CurrentPriceUrl = [string]$price.source
        $script:OpenPricingButton.IsEnabled = $true
        $script:LongContextText.Text = if ($cost.LongContextApplied) { '长上下文估算：输入×2 / 输出×1.5' } else { '本次无长上下文附加倍率' }
        $script:FormulaText.Text = '美元参考 = 未缓存输入 × 参考输入价 + 缓存输入 × 参考缓存价 + 输出 × 参考输出价；模式倍率已包含，输入计数本身已包含缓存输入，不含缓存写入溢价。'
    }
    $script:LongContextText.Text = (Get-ServiceTierLabel ([string]$snapshot.ServiceTier)) + ' · ' + $script:LongContextText.Text

    $script:CaveatText.Text = '最后一次调用使用 last_token_usage，按模型、模式及计费标准中的上下文规则计算套餐折算美元参考。Fast / Ultrafast 倍率已包含，不叠加 API 快速倍率；不含缓存写入溢价、工具调用、区域处理或 Batch/Flex，非官方美元单价或账单。'
    $script:StatusText.Text = ('已读取 {0} · {1} · 本地处理完成' -f $model, $scopeLabel)
    Update-QuotaCards
}

function Refresh-Application {
    if ($script:State.Refreshing) { return }
    $script:State.Refreshing = $true
    try {
        $script:StatusText.Text = '正在从本地索引读取 Codex 会话…'
        $previousPath = ''
        if ($null -ne $script:SessionListBox.SelectedItem) {
            $previousPath = [string]$script:SessionListBox.SelectedItem.FilePath
        }
        $previousProjectPath = ''
        if ($null -ne $script:ProjectComboBox.SelectedItem) {
            $previousProjectPath = [string]$script:ProjectComboBox.SelectedItem.ProjectPath
        }

        $account = Get-TokenRaderAccount -CodexRoot $script:Paths.CodexRoot
        $previousAccountIdentity = if ($script:State.ContainsKey('AccountIdentity')) { [string]$script:State.AccountIdentity } else { '' }
        $newAccountIdentity = [string]$account.AccountId
        if ((-not [string]::IsNullOrWhiteSpace($previousAccountIdentity) -or $null -ne $script:State.QuotaEstimates -or
                ($script:State.ContainsKey('QuotaPlanSelection') -and -not [string]::IsNullOrWhiteSpace([string]$script:State.QuotaPlanSelection)) -or
                ($script:State.ContainsKey('FiveHourNotApplicable') -and [bool]$script:State.FiveHourNotApplicable)) -and
            -not [string]::Equals($previousAccountIdentity, $newAccountIdentity, [StringComparison]::Ordinal)) {
            # The account label is already available from this normal refresh.
            # Mark the switch as a quota attribution boundary and discard only
            # old-account quota state; the measurement/token view itself may
            # continue while a worker gathers post-switch evidence.
            $script:State.QuotaAccountEpochAt = [DateTimeOffset]::Now
            $script:State.QuotaPlanSelection = ''
            $script:State.FiveHourNotApplicable = $false
            $script:QuotaPlanButton.Content = '当前套餐：自动识别…'
            $script:State.RateLimits = $null
            $script:State.QuotaEstimates = $null
            $script:State.WeeklyReferenceEstimate = $null
            $script:State.QuotaEstimateAccountIdentity = ''
            $script:State.QuotaDiagnostics = $null
            $script:State.QuotaCalibrationMessage = '账号已切换；等待当前账号形成新的额度证据。'
        }
        $script:State.AccountIdentity = $newAccountIdentity
        $script:AccountNameText.Text = [string]$account.DisplayName
        $script:AccountIdText.Text = if ([string]::IsNullOrWhiteSpace([string]$account.AccountIdShort)) { '' } else { [string]$account.AccountIdShort }
        if ($null -ne $account.WrittenAt) {
            $script:AccountHintText.Text = ('账号标签更新于 {0:MM-dd HH:mm}；历史会话归属需自行确认。' -f $account.WrittenAt)
        } else {
            $script:AccountHintText.Text = '账号只用于标记当前会话；不会读取 auth.json 中的密钥。'
        }
        $historyDays = Get-SelectedHistoryDays
        $index = Get-TokenRaderIndex
        if ($null -ne $index) {
            Set-TokenRaderHistoryCoverage -Coverage (Get-TokenRaderHistoryCoverage -Connection $index.Connection)
            $sessions = @(Get-TokenRaderIndexedSessionFiles -Days $historyDays -MaximumFiles 200)
            $projects = @(Get-TokenRaderIndexedProjects -Days $historyDays)
        } else {
            # A lock/open failure must not turn into a recursive raw-log scan
            # on the dispatcher. Wait for the background index and allow retry.
            $sessions = @()
            $projects = @()
        }
        $script:State.Projects = $projects
        $rangeLabel = if ($historyDays -eq 0) { '全部历史' } else { '最近 {0} 天' -f $historyDays }
        $script:SessionCountText.Text = ('{0} 个日志（最多显示 200） · {1} 个项目 · {2}' -f $sessions.Count, $projects.Count, $rangeLabel)
        $script:SessionListBox.ItemsSource = $null
        $script:SessionListBox.ItemsSource = $sessions
        $script:ProjectComboBox.ItemsSource = $null
        $script:ProjectComboBox.ItemsSource = $projects

        $projectIndex = 0
        if (-not [string]::IsNullOrWhiteSpace($previousProjectPath)) {
            $preferredProjectPath = $previousProjectPath
            for ($i = 0; $i -lt $projects.Count; $i++) {
                if ([string]$projects[$i].ProjectPath -eq $preferredProjectPath) { $projectIndex = $i; break }
            }
            if ($projects.Count -gt 0) { $script:ProjectComboBox.SelectedIndex = $projectIndex }
        } elseif ($projects.Count -gt 0) {
            # 首次打开：不自动选中项目，保持闲置（用户操作后才计算）
            $script:ProjectComboBox.SelectedIndex = -1
        }

        if (-not [string]::IsNullOrWhiteSpace($previousPath)) {
            $targetIndex = 0
            for ($i = 0; $i -lt $sessions.Count; $i++) {
                if ([string]$sessions[$i].FilePath -eq $previousPath) { $targetIndex = $i; break }
            }
            if ($sessions.Count -gt 0) { $script:SessionListBox.SelectedIndex = $targetIndex }
        } elseif ($sessions.Count -gt 0) {
            # 首次打开：不自动选中会话，等待用户点击（不对任何会话计算）
            $script:SelectedSessionText.Text = '请选择一个会话开始查看'
            $script:UpdatedText.Text = '等待选择'
            Set-EmptyMetrics
        } else {
            $script:SelectedSessionText.Text = if ($null -eq $index) { '等待后台索引，可稍后重试刷新' } else { '未找到 Codex 会话日志' }
            $script:UpdatedText.Text = [string]$script:Paths.SessionsRoot
            Set-EmptyMetrics -Message $(if ($null -eq $index) { '索引尚未就绪；不会在界面线程扫描原始日志' } else { '请确认 Codex 已生成本地日志' })
        }
    } finally {
        $script:State.Refreshing = $false
    }
    Update-UsageView
}

$script:RefreshButton.Add_Click({
    if ([string]$script:State.UiState -notin @('Idle', 'Ready', 'Error')) { return }
    Start-TokenRaderIndexSyncAsync -FullReconcile (-not [bool]$script:State.IndexReady) -Startup (-not [bool]$script:State.IndexReady)
})
$script:RebuildIndexButton.Add_Click({
    if ([string]$script:State.UiState -notin @('Idle', 'Ready', 'Error') -or
        [bool]$script:State.HistoryBackfillRunning -or [bool]$script:State.IndexSyncing -or
        $script:State.BackgroundJobs.Count -gt 0) { return }
    $script:RebuildIndexButton.IsEnabled = $false
    $script:RefreshButton.IsEnabled = $false
    $script:StatusText.Text = '正在完整重建本地索引；原始 Codex 日志不会被修改…'
    try {
        New-TokenRaderIndex -SessionsRoot $script:Paths.SessionsRoot -Force | Out-Null
        $script:State.ProjectCache = @{}
        $script:State.RateLimitSnapshotCache = @{}
        $script:State.ToolBackfillCompleted = $false
        Refresh-Application
        $script:StatusText.Text = '本地索引已完整重建。'
        Update-TokenRaderToolBackfillButton
        Start-TokenRaderUsageHistoryRefresh -ForceRefresh $true
    } catch {
        $failureMessage = '索引重建失败：' + $_.Exception.Message
        Set-TokenRaderLastFailureInfo -Message $failureMessage
        $script:StatusText.Text = $failureMessage
    } finally {
        Set-TokenRaderUiState -NewState ([string]$script:State.UiState)
    }
})
$script:PurgeOldIndexButton.Add_Click({
    if ([string]$script:State.UiState -notin @('Idle', 'Ready', 'Error') -or
        [bool]$script:State.HistoryBackfillRunning -or [bool]$script:State.IndexSyncing -or
        $script:State.BackgroundJobs.Count -gt 0) { return }
    $script:PurgeOldIndexButton.IsEnabled = $false
    $script:RefreshButton.IsEnabled = $false
    $script:StatusText.Text = '正在清理30天以前的本地索引；原始 Codex 日志不会被修改…'
    try {
        if ($null -eq (Get-TokenRaderIndex)) {
            Open-TokenRaderIndex -SessionsRoot $script:Paths.SessionsRoot | Out-Null
        }
        $cleanup = Remove-TokenRaderIndexHistory -Days 30
        $script:State.ProjectCache = @{}
        Refresh-Application
        $script:StatusText.Text = ('已清理 {0} 个30天以前的索引记录；原始日志保持不变。' -f [int]$cleanup.RemovedFiles)
        Start-TokenRaderUsageHistoryRefresh
    } catch {
        $failureMessage = '旧索引清理失败：' + $_.Exception.Message
        Set-TokenRaderLastFailureInfo -Message $failureMessage
        $script:StatusText.Text = $failureMessage
    } finally {
        Set-TokenRaderUiState -NewState ([string]$script:State.UiState)
    }
})
$script:HistoryRangeComboBox.Add_SelectionChanged({
    if (-not $script:State.Refreshing -and [string]$script:State.UiState -in @('Idle', 'Measuring', 'Ready', 'Error')) {
        $script:State.ProjectCache = @{}
        Refresh-Application
    }
})
$script:UsageHistoryRangeComboBox.Add_SelectionChanged({
    if (-not $script:State.Refreshing -and [string]$script:State.UiState -in @('Idle', 'Measuring', 'Ready', 'Error')) {
        Start-TokenRaderUsageHistoryRefresh -DayOffset (Get-SelectedUsageHistoryDayOffset)
    }
})
$script:BackfillToolUsageButton.Add_Click({ Start-TokenRaderToolBackfill })
$script:HistoryBackfillButton.Add_Click({
    if ([bool]$script:State.HistoryBackfillRunning) { Stop-TokenRaderHistoryBackfill }
    else { Start-TokenRaderHistoryBackfill }
})
$script:SessionListBox.Add_SelectionChanged({
    if (-not $script:State.Refreshing -and [string]$script:State.UiState -in @('Idle', 'Ready', 'Error')) {
        $script:State.ViewMode = 'session'
        Update-UsageView
    }
})
$script:ProjectComboBox.Add_SelectionChanged({
    if (-not $script:State.Refreshing -and [string]$script:State.UiState -in @('Idle', 'Ready', 'Error')) {
        $script:State.ViewMode = 'session'
        $projectScopeIndex = -1
        for ($i = 0; $i -lt $script:ScopeComboBox.Items.Count; $i++) {
            if ([string]$script:ScopeComboBox.Items[$i].Tag -eq 'project') { $projectScopeIndex = $i; break }
        }
        if ($projectScopeIndex -ge 0 -and $script:ScopeComboBox.SelectedIndex -ne $projectScopeIndex) {
            $script:ScopeComboBox.SelectedIndex = $projectScopeIndex
        } else {
            Update-UsageView
        }
    }
})
$script:ScopeComboBox.Add_SelectionChanged({
    if (-not $script:State.Refreshing -and [string]$script:State.UiState -in @('Idle', 'Ready', 'Error')) {
        $script:State.ViewMode = 'session'
        Update-UsageView
    }
})
$script:StartMeasureButton.Add_Click({ Start-IntervalMeasurement })
$script:MeasurementPricingButton.Add_Click({ Show-MeasurementPricingDialog })
$script:QuotaPlanButton.Add_Click({ Show-TokenRaderQuotaPlanDialog })
$script:ExplorerButton.Add_Click({ Show-TokenRaderExplorer })
$script:Window.FindName('AntigravityButton').Add_Click({
    try {
        Import-Module (Join-Path $PSScriptRoot 'Antigravity.UI.psm1') -ErrorAction Stop
        Show-AntigravityDashboard -Owner $script:Window -Root $PSScriptRoot
    } catch {
        [void][Windows.MessageBox]::Show($script:Window,'无法打开 Antigravity 用量窗口，请检查程序文件是否齐全。','Antigravity')
    }
})
$script:StopMeasureButton.Add_Click({ Stop-IntervalMeasurement })
$script:ViewIntervalButton.Add_Click({
    if ($null -ne $script:State.IntervalBaseline) {
        $script:State.ViewMode = 'interval'
        Update-IntervalView -Manual
    }
})
$script:OpenLogsButton.Add_Click({
    if (Test-Path -LiteralPath $script:Paths.SessionsRoot) {
        Start-Process -FilePath 'explorer.exe' -ArgumentList @($script:Paths.SessionsRoot) | Out-Null
    }
})
$script:OpenPricingButton.Add_Click({
    if (-not [string]::IsNullOrWhiteSpace([string]$script:State.CurrentPriceUrl)) {
        Open-TokenRaderUrl -Url ([string]$script:State.CurrentPriceUrl)
    }
})

$script:Timer = New-Object Windows.Threading.DispatcherTimer
$script:Timer.Interval = [TimeSpan]::FromMinutes(5)
$script:Timer.Add_Tick({
    if ($script:WindowClosing) { return }
    if ($script:AutoRefreshCheckBox.IsChecked -ne $true) { return }
    switch ([string]$script:State.UiState) {
        'Measuring' { Update-IntervalView; break }
        'Starting' { break }
        'Stopping' { break }
        'ComputingFinal' { break }
        default {
        # 只在后台读取变化队列，UI 保留上一次结果。
        Start-TokenRaderIndexSyncAsync
        break
        }
    }
})
$script:Window.Add_Closing({
    param($sender, $eventArgs)
    Request-TokenRaderWindowClose -EventArgs $eventArgs
})

Set-PricingTable
Initialize-TokenRaderStatusCopyMenus
# 索引保存在项目 data/private 下。先立即显示已有结果，再在窗口出现后
# 后台冻结当前位置（不扫描历史内容）；历史导入只能由用户手动启动。
# Opening/migrating SQLite may wait for another writer. It belongs entirely to
# IndexSyncScript, after ShowDialog has made the dispatcher available.
Refresh-Application
$script:StartupIndexSyncScheduled = $false
$script:Window.Add_ContentRendered({
    if ($script:StartupIndexSyncScheduled -or $script:WindowClosing) { return }
    $script:StartupIndexSyncScheduled = $true
    Start-TokenRaderIndexSyncAsync -Startup $true
})
Set-TokenRaderUiState -NewState 'Idle' -StatusMessage '界面已就绪，正在冻结当前日志位置；历史日志可随后手动补齐。'
$script:Timer.Start()
[void]$script:Window.ShowDialog()
