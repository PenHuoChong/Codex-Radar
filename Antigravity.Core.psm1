Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if (-not ('AgBoundary' -as [type])) {
    Add-Type -Path (Join-Path $PSScriptRoot 'indexer\Antigravity.Usage.dll')
}

function Get-AntigravityRates {
    $doc = Get-Content -Raw -Encoding UTF8 -LiteralPath (Join-Path $PSScriptRoot 'antigravity-pricing.json') | ConvertFrom-Json
    $rates = [Collections.Generic.Dictionary[string,AgRate]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($m in $doc.models) {
        $rate = [AgRate]::new()
        $rate.Input = $m.input
        $rate.Cached = $m.cachedInput
        $rate.Output = $m.output
        if ($m.PSObject.Properties['longContextThreshold']) {
            $rate.LongThreshold = $m.longContextThreshold
            $rate.LongInput = $m.longInput
            $rate.LongCached = $m.longCachedInput
            $rate.LongOutput = $m.longOutput
        }
        if ($m.PSObject.Properties['regularRatesAfter']) {
            $later = $m.regularRatesAfter
            $rate.RegularFrom = [DateTimeOffset]::ParseExact([string]$later.from,'yyyy-MM-dd',[CultureInfo]::InvariantCulture,[Globalization.DateTimeStyles]::AssumeUniversal)
            $rate.RegularInput = $later.input
            $rate.RegularCached = $later.cachedInput
            $rate.RegularOutput = $later.output
        }
        foreach ($id in @($m.id) + @($m.aliases)) { $rates.Add($id,$rate) }
    }
    return $rates
}

function Get-AntigravityBoundary {
    param([string]$SourceRoot = (Join-Path $HOME '.gemini'))
    $boundary = [AgBoundary]::Capture($SourceRoot)
    if ($boundary.Failures -gt 0) { throw '未能取得完整的 Antigravity 文件边界，请重试。' }
    return $boundary
}

function Get-AntigravityUsage {
    param(
        [ValidateSet('24h','7d','day','all','measurement')][string]$Range = '24h',
        [datetime]$Day=[datetime]::Today,
        [ValidateSet('','App','IDE','CLI')][string]$Platform='',
        [string]$Model='', [string]$Project='', [string]$Session='',
        $Baseline=$null, $EndBoundary=$null,
        [string]$SourceRoot = (Join-Path $HOME '.gemini')
    )
    if ($null -eq $EndBoundary) { $EndBoundary = Get-AntigravityBoundary -SourceRoot $SourceRoot }
    $until = $EndBoundary.At
    if ($Range -ne 'measurement') { $Baseline = $null }
    switch ($Range) {
        'measurement' {
            if ($null -eq $Baseline -or $Baseline.At -gt $until) { throw '缺少有效的测量起点。' }
            $from = $Baseline.At
            $Platform = $Model = $Project = $Session = ''
        }
        '24h' { $from = $until.AddHours(-24) }
        '7d' { $from = $until.AddDays(-7) }
        'day' {
            $from = [DateTimeOffset]$Day.Date
            $midnight = [DateTimeOffset]$Day.Date.AddDays(1)
            if ($midnight -lt $until) { $until = $midnight }
        }
        'all' { $from = [DateTimeOffset]::MinValue }
    }
    $result = [AgUsage]::Query($Baseline,$EndBoundary,$from,$until,$Platform,$Model,$Project,$Session,(Get-AntigravityRates))
    $warnings = @(
        if ($result.MissingModel) { "缺少模型 $($result.MissingModel) 次，只计 Token" }
        if ($result.UnknownPrices) { "无参考价 $($result.UnknownPrices) 次" }
        if ($result.MissingCache) { '缺失缓存字段，仅合计已报告的 Token' }
        if ($result.Writes) { '写入按未缓存输入折算，未另计存储费用' }
        if ($result.Projects -contains '(unknown)') { '部分会话缺少可用的项目路径' }
    )
    [pscustomobject]@{
        Total = $result.Total; Models = $result.Models; Sessions = $result.Sessions
        Projects = $result.Projects; ModelNames = $result.ModelNames
        FileCount = $result.FileCount; Skipped = $result.Skipped; Warnings = $warnings
        StartedAt = if ($Range -eq 'all') { $null } else { $from }
        EndedAt = $until
    }
}

Export-ModuleMember -Function Get-AntigravityUsage,Get-AntigravityBoundary
