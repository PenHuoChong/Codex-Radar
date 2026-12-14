[CmdletBinding()]
param()
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
Import-Module (Join-Path $root 'Antigravity.Quota.psm1') -Force

function Check([bool]$Condition, [string]$Case) {
    if (!$Condition) { throw "Antigravity quota test failed: $Case" }
}

function Bucket($Id, $Window, $Fraction, $Reset) {
    @{id=$Id;window=$Window;remaining_fraction=$Fraction;reset_time=$Reset}
}

function Snapshot($At, [array]$Buckets, [bool]$Stable=$true) {
    $groups = foreach ($item in $Buckets) { @{buckets=@($item)} }
    $envelope = @{status='SUCCESS';command=@{name='usage';data=@{groups=@($groups)}}}
    ConvertFrom-AntigravityQuota -Json (ConvertTo-Json -InputObject $envelope -Depth 9 -Compress) -At $At -Stable $Stable
}

function Model($Name, $Cost) {
    [pscustomobject]@{Model=$Name;Cost=$Cost;Calls=1;PricingComplete=$true;CacheComplete=$true}
}

function Check-Dollar($Text, $Label, $Amount) {
    $price = '总额参考约 ${0:N4}' -f $Amount
    $line = @($Text -split '\r?\n' | Where-Object { $_.StartsWith($Label) })
    Check ($line.Count -eq 1 -and $line[0].Contains($price)) "$Label uses its own cost/delta ($price)"
}

$t0 = [datetimeoffset]'2026-11-01T00:00:00Z'
$t1 = $t0.AddMinutes(20)
$notUsage = '{"status":"SUCCESS","num_turns":1,"command":{"name":"usage","data":{"groups":[]}}}'
$rejected = $false
try { ConvertFrom-AntigravityQuota $notUsage $t0 $true } catch { $rejected = $true }
Check $rejected 'do not accept a model turn as a quota command response'
$reset5 = '2026-11-01T04:00:00Z'
$resetWeek = '2026-11-06T18:00:00Z'
$start = Snapshot $t0 @(
    (Bucket 'gemini-5h' '5h' 1 $reset5)
    (Bucket 'gemini-weekly' 'weekly' 0.9 $resetWeek)
    (Bucket '3p-5h' '5h' 0.8 $reset5)
    (Bucket '3p-weekly' 'weekly' 0.9 $resetWeek)
    (Bucket 'gemini-argon-wtu-weekly' 'weekly' 0.7 $resetWeek)
)
$end = Snapshot $t1 @(
    (Bucket 'gemini-5h' '5h' 0.75 '2026-11-01T12:00:00+08:00')
    (Bucket 'gemini-weekly' 'weekly' 0.85 $resetWeek)
    (Bucket '3p-5h' '5h' 0.6 $reset5)
    (Bucket '3p-weekly' 'weekly' 0.8 $resetWeek)
    (Bucket 'gemini-argon-wtu-weekly' 'weekly' 0.6 $resetWeek)
)
$result = [pscustomobject]@{StartedAt=$t0;EndedAt=$t1;Skipped=0;Models=@(
    (Model 'gemini-4-carbon-high' 5)
    (Model 'claude-sonnet-5-5' 6)
    (Model 'gemini-3-argon-high' 7)
)}
$text = Format-AntigravityQuota $end $start $result
Check-Dollar $text 'Gemini · 5 小时 ' 20
Check-Dollar $text 'Gemini · 周 ' 100
Check-Dollar $text 'Claude / GPT 共享 · 5 小时 ' 30
Check-Dollar $text 'Claude / GPT 共享 · 周 ' 60
Check-Dollar $text 'Gemini Argon · 周 ' 70
Check ($text.Contains('已用 0% → 25% · 区间 25%')) 'explicit 100% remaining is real zero used'

$partial = Snapshot $t1 @(
    (Bucket 'null-weekly' 'weekly' $null $null)
    @{id='count-weekly';window='weekly';remaining_amount=0}
    @{id='absent-5h';window='5h'}
    (Bucket 'negative-weekly' 'weekly' -0.1 $null)
    (Bucket 'large-weekly' 'weekly' 1.1 $null)
    (Bucket 'string-weekly' 'weekly' '0.8' $null)
    (Bucket 'bool-weekly' 'weekly' $false $null)
    @{id='unrelated-counter';remaining_amount=12}
)
$text = Format-AntigravityQuota $partial
Check (!$text.Contains('%') -and $text.Contains('剩余数量 0')) 'no phantom percentage for missing, malformed or count-only values'
Check ([regex]::Matches($text, '未提供比例').Count -eq 6) 'all six missing or invalid fractions remain unavailable'

foreach ($window in '5h', 'monthly') {
    $rejected = $false
    try {
        $null = Snapshot $t1 @((Bucket 'gemini-5h' $window 0.8 $reset5), (Bucket 'gemini-5h' '5h' 0.6 $reset5))
    } catch { $rejected = $true }
    Check $rejected "duplicate bucket ID in separate groups rejected ($window)"
}

foreach ($reset in @($null, 'not-a-date', '2026-11-01T04:00:00', '2026-11-01T04:15:00Z')) {
    $different = Snapshot $t1 @((Bucket 'gemini-5h' '5h' 0.75 $reset))
    $text = Format-AntigravityQuota $different $start $result
    Check ($text.Contains('重置时间缺失或已跨周期') -and !$text.Contains('$')) "missing, unzoned, invalid or changed reset ($reset)"
}
$expired = '2026-11-01T00:10:00Z'
$expiredStart = Snapshot $t0 @((Bucket 'gemini-5h' '5h' 0.9 $expired))
$expiredEnd = Snapshot $t1 @((Bucket 'gemini-5h' '5h' 0.75 $expired))
$text = Format-AntigravityQuota $expiredEnd $expiredStart $result
Check ($text.Contains('重置时间缺失或已跨周期') -and !$text.Contains('$')) 'identical but expired reset is insufficient'

$noArgon = Snapshot $t0 @((Bucket 'gemini-5h' '5h' 1 $reset5))
$text = Format-AntigravityQuota $end $noArgon $result
Check ($text.Contains('额度分组已变') -and !$text.Contains('$')) 'appearance of a separate Argon pool invalidates prior cost routing'

foreach ($flag in 'PricingComplete', 'CacheComplete') {
    $result.Models[1].$flag = $false
    $text = Format-AntigravityQuota $end $start $result
    Check ([regex]::Matches($text, '本组计价不完整').Count -eq 2) "incomplete $flag rejects both 3p window estimates"
    Check-Dollar $text 'Gemini · 5 小时 ' 20
    Check-Dollar $text 'Gemini Argon · 周 ' 70
    $result.Models[1].$flag = $true
}

Import-Module (Join-Path $root 'Antigravity.Core.psm1') -Force
$fixture = Join-Path ([IO.Path]::GetTempPath()) ('RadarAgQuota-' + [guid]::NewGuid().ToString('N'))
$session = [guid]::NewGuid().ToString()
$logs = Join-Path $fixture "antigravity\brain\$session\.system_generated\logs"
$original = Join-Path $logs 'transcript.jsonl'
$moved = Join-Path $logs 'transcript_full.jsonl'
try {
    [void][IO.Directory]::CreateDirectory($logs)
    [IO.File]::WriteAllText($original, '')
    $before = Get-AntigravityBoundary -SourceRoot $fixture
    Check ($before.FileCount -eq 1 -and $before.SameFiles((Get-AntigravityBoundary -SourceRoot $fixture))) 'unchanged synthetic transcript is stable'
    [IO.File]::Move($original, $moved)
    $after = Get-AntigravityBoundary -SourceRoot $fixture
    Check ($after.FileCount -eq 1 -and !$before.SameFiles($after)) 'moved transcript is unstable despite unchanged count'
    $actual = Get-AntigravityUsage -SourceRoot $fixture -Range measurement -Baseline $before -EndBoundary $after
    $boundaryStart = Snapshot $before.At @((Bucket 'gemini-5h' '5h' 0.9 $before.At.AddHours(3).ToString('o')))
    $boundaryEnd = Snapshot $after.At @((Bucket 'gemini-5h' '5h' 0.8 $before.At.AddHours(3).ToString('o'))) ($before.SameFiles($after))
    $text = Format-AntigravityQuota $boundaryEnd $boundaryStart $actual
    Check ($text.Contains('查询期间日志变化，无法对齐') -and !$text.Contains('$')) 'moving during quota capture blocks estimate'
    $boundaryEnd.Stable = $true
    $text = Format-AntigravityQuota $boundaryEnd $boundaryStart $actual
    Check ($actual.Skipped -gt 0 -and $text.Contains('日志有缺口') -and !$text.Contains('$')) 'move between snapshots is a usage gap even when each snapshot is stable'
} finally {
    [IO.File]::Delete($original)
    [IO.File]::Delete($moved)
    for ($dir = $logs; $dir.StartsWith($fixture); $dir = Split-Path $dir -Parent) {
        if ([IO.Directory]::Exists($dir)) { [IO.Directory]::Delete($dir) }
    }
}

'Antigravity quota tests passed.'
