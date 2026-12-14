Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function ConvertFrom-AntigravityQuota {
    param([string]$Json, [DateTimeOffset]$At, [bool]$Stable)
    # Only project the usage command's quota buckets; never persist the envelope.
    $doc = ConvertFrom-Json -InputObject $Json
    if ($doc -is [array] -or $doc.status -ne 'SUCCESS' -or $doc.command.name -notin 'usage','/usage' -or
        ($doc.PSObject.Properties['num_turns'] -and $doc.num_turns -ne 0)) { throw 'Invalid response' }
    $map = @{}
    $seen = @{}
    foreach ($group in $doc.command.data.groups) {
        if (!$group -or !$group.PSObject.Properties['buckets']) { continue }
        foreach ($bucket in $group.buckets) {
            if (!$bucket -or !$bucket.PSObject.Properties['id'] -or !$bucket.PSObject.Properties['window']) { continue }
            $id = [string]$bucket.id
            if ($id -notmatch '^[a-zA-Z0-9_-]{1,80}$' -or $seen.ContainsKey($id)) { throw 'Invalid quota ID' }
            $seen[$id] = $true
            $window = [string]$bucket.window
            if ($window -notin '5h','weekly') { continue }
            $fraction = $amount = $reset = $null
            if ($bucket.PSObject.Properties['remaining_fraction']) {
                $n = $bucket.remaining_fraction
                if (($n -is [double] -or $n -is [long] -or $n -is [int] -or $n -is [decimal]) -and $n -ge 0 -and $n -le 1) {
                    $fraction = [decimal]$n
                }
            }
            if ($bucket.PSObject.Properties['remaining_amount']) {
                $n = $bucket.remaining_amount
                if (($n -is [long] -or $n -is [int]) -and $n -ge 0) { $amount = $n }
            }
            if ($bucket.PSObject.Properties['reset_time']) {
                $raw = $bucket.reset_time
                if ($raw -is [datetime] -and $raw.Kind -ne 'Unspecified') { $reset = [DateTimeOffset]$raw }
                elseif ($raw -is [string] -and $raw -match '^\d{4}-\d\d-\d\dT.*(Z|[+-]\d\d:\d\d)$') {
                    $parsed = [DateTimeOffset]::MinValue
                    if ([DateTimeOffset]::TryParse($raw,[CultureInfo]::InvariantCulture,'None',[ref]$parsed)) { $reset = $parsed }
                }
                if ($reset -le [DateTimeOffset]::FromUnixTimeSeconds(0)) { $reset = $null }
            }
            $map[$id] = [pscustomobject]@{Id=$id;Window=$window;Remaining=$fraction;Amount=$amount;Reset=$reset}
        }
    }
    [pscustomobject]@{At=$At;Stable=$Stable;Buckets=$map}
}

function Get-AgQuotaEstimate {
    param($Start,$End,$Bucket,$Result)
    if (!$Result -or !$Start) { return '缺少测量起点额度' }
    if (!$Start.Stable -or !$End.Stable -or $Start.At -ne $Result.StartedAt -or $End.At -ne $Result.EndedAt) {
        return '查询期间日志变化，无法对齐'
    }
    $prior = $Start.Buckets[$Bucket.Id]
    if (!$prior -or $prior.Window -ne $Bucket.Window -or $null -eq $prior.Remaining) { return '缺少同组起点' }
    if (!$prior.Reset -or !$Bucket.Reset -or $prior.Reset -ne $Bucket.Reset -or $Bucket.Reset -le $End.At) {
        return '重置时间缺失或已跨周期'
    }
    $delta = $prior.Remaining - $Bucket.Remaining
    if ($delta -le 0) { return '剩余比例未下降' }
    if ($Result.Skipped -gt 0) { return '日志有缺口' }
    $pool = $Bucket.Id -replace '-(weekly|5h)$',''
    if ($Bucket.Id -ne "$pool-$($Bucket.Window)" -or $pool -notin 'gemini','3p','gemini-argon-wtu') { return '仅显示额度' }
    $cost = 0.0
    foreach ($row in $Result.Models) {
        if ($row.Calls -le 0) { continue }
        if ($row.Model -match '^(claude|gpt-oss)-') { $key='3p' }
        elseif ($row.Model -match '^gemini-') {
            $key='gemini'
            if ($row.Model -match '-argon(-|$)') {
                $argon='gemini-argon-wtu-weekly'
                if ($Start.Buckets.ContainsKey($argon) -ne $End.Buckets.ContainsKey($argon)) { return '额度分组已变' }
                if ($End.Buckets.ContainsKey($argon)) { $key='gemini-argon-wtu' }
            }
        } else { return '有调用无法归组' }
        if ($key -ne $pool) { continue }
        if (!$row.PricingComplete -or !$row.CacheComplete) { return '本组计价不完整' }
        $cost += $row.Cost
    }
    if ($cost -le 0) { return '本组无可计价用量' }
    return ('已用 {0:0.########}% → {1:0.########}% · 区间 {2:0.########}% · 总额参考约 ${3:N4}' -f
        ((1-$prior.Remaining)*100),((1-$Bucket.Remaining)*100),($delta*100),($cost/[double]$delta))
}

function Format-AntigravityQuota {
    param($End,$Start,$Result)
    if (!$End.Buckets.Count) { return '当前套餐未提供可显示的 5 小时或周额度' }
    $lines = foreach ($id in ($End.Buckets.Keys | Sort-Object)) {
        $b = $End.Buckets[$id]
        $label = switch -Regex ($id) {
            '^gemini-(5h|weekly)$' { 'Gemini' }
            '^3p-(5h|weekly)$' { 'Claude / GPT 共享' }
            '^gemini-argon-wtu-(5h|weekly)$' { 'Gemini Argon' }
            default { $id }
        }
        $period = if ($b.Window -eq 'weekly') { '周' } else { '5 小时' }
        $value = '未提供比例'
        if ($null -ne $b.Remaining) {
            $value = '已用 {0:0.########}% · 剩余 {1:0.########}%' -f ((1-$b.Remaining)*100),($b.Remaining*100)
        } elseif ($null -ne $b.Amount) { $value = "剩余数量 $($b.Amount)" }
        if ($b.Reset) { $value += ' · 重置 ' + $b.Reset.ToLocalTime().ToString('MM-dd HH:mm') }
        if ($Result -and $null -ne $b.Remaining) { $value += ' · ' + (Get-AgQuotaEstimate $Start $End $b $Result) }
        "$label · $period   $value"
    }
    $lines -join [Environment]::NewLine
}

Export-ModuleMember -Function ConvertFrom-AntigravityQuota,Format-AntigravityQuota
