[CmdletBinding()]
param()
Set-StrictMode -Version Latest
$ErrorActionPreference='Stop'
$root=Split-Path $PSScriptRoot -Parent
Import-Module (Join-Path $root 'Antigravity.Core.psm1') -Force
function Check([bool]$ok,[string]$name){ if(!$ok){throw "Antigravity test failed: $name"} }
function Emit($path,$obj) {
    [IO.File]::AppendAllText($path,($obj | ConvertTo-Json -Depth 9 -Compress)+[Environment]::NewLine,[Text.UTF8Encoding]::new($false))
}
function CallRow($index,$model,$uncached,$cached,$out,$time) {
    [ordered]@{step_index=$index;source='MODEL';type='PLANNER_RESPONSE';status='DONE';created_at=$time.ToString('o')
       model=$model;input_tokens=$uncached;cache_read_tokens=$cached;output_tokens=$out
       content='{"input_tokens":123456789}';tool_calls=@(@{name='test';arguments=@{output_tokens=999}})}
}
function LogPath($dir,$id) {
    $logs=Join-Path $homeDir "$dir\brain\$id\.system_generated\logs"
    [void][IO.Directory]::CreateDirectory($logs)
    Join-Path $logs 'transcript.jsonl'
}
$homeDir=Join-Path ([IO.Path]::GetTempPath()) ('RadarAG-'+[guid]::NewGuid().ToString('N'))
$utf8=[Text.UTF8Encoding]::new($false)
try {
    $id=[guid]::NewGuid().ToString()
    $app=LogPath 'antigravity' $id
    $cli=LogPath 'antigravity-cli' $id
    $other=LogPath 'antigravity' ([guid]::NewGuid().ToString())
    $time=[DateTimeOffset]::Now.AddMinutes(-10)
    $gem='gemini-4-carbon-high'
    $claude='claude-sonnet-5-5'
    $first=CallRow 1 $gem 100 400 30 $time
    Emit $app $first
    Emit $app $first
    Emit $app @{step_index=2;type='USER_INPUT';status='DONE';created_at=$time.ToString('o');content='sample';media=@(@{input_tokens=1000})}
    Emit $app (CallRow 3 $gem 1 0 1 $time.AddDays(-2))
    Emit $other (CallRow 1 $gem 100 400 30 $time)
    Emit $cli (CallRow 1 $claude 1000 10 200 $time)
    $mirror=Join-Path (Split-Path $app -Parent) 'transcript_full.jsonl'
    [IO.File]::Copy($app,$mirror)
    $dbDir=Join-Path $homeDir 'antigravity\conversations'
    [void][IO.Directory]::CreateDirectory($dbDir)
    Add-Type -Path (Join-Path $root 'indexer\System.Data.SQLite.dll')
    $dbPath=Join-Path $dbDir ($id+'.db')
    $cx=[Data.SQLite.SQLiteConnection]::new("Data Source=$dbPath;Pooling=False")
    try {
        $cx.Open()
        $cmd=$cx.CreateCommand()
        $cmd.CommandText='CREATE TABLE trajectory_metadata_blob (data BLOB); INSERT INTO trajectory_metadata_blob VALUES (@b);'
        $uri=$utf8.GetBytes('file:///C%3A/Radar%20Fixture')
        $blob=[byte[]](@(10,($uri.Length+2),10,$uri.Length)+$uri)
        [void]$cmd.Parameters.AddWithValue('@b',$blob)
        [void]$cmd.ExecuteNonQuery()
        $cmd.Dispose()
    } finally {$cx.Dispose()}
    $r=Get-AntigravityUsage -SourceRoot $homeDir
    Check ($r.Total.Calls -eq 3 -and $r.Total.Cached -eq 810 -and $r.Total.Uncached -eq 1200 -and $r.Total.Output -eq 260 -and $r.Total.Total -eq 2270) 'mirror, replay, platform and independent sessions'
    Check ($r.Total.Tools -eq 3 -and $r.Models.Length -eq 2 -and $r.Skipped -eq 0) 'tool counts and no nested data'
    Check ([math]::Abs($r.Total.Cost-0.006161) -lt 1e-10 -and $r.Total.PricingComplete) 'independent per-model prices'
    Check ($r.Projects -contains 'C:\Radar Fixture') 'read-only project metadata'
    Check ((Get-AntigravityUsage -SourceRoot $homeDir -Project 'C:\Radar Fixture').Total.Calls -eq 1) 'project filter'
    Check ((Get-AntigravityUsage -SourceRoot $homeDir -Range all).Total.Calls -eq 4) 'all time'
    Check ((Get-AntigravityUsage -SourceRoot $homeDir -Range day -Day $time.LocalDateTime.AddDays(-2)).Total.Calls -eq 1) 'calendar day'
    Check ((Get-AntigravityUsage -SourceRoot $homeDir -Platform CLI -Session "CLI / $id" -Model $claude).Total.Calls -eq 1) 'CLI session'
    $base=Get-AntigravityBoundary -SourceRoot $homeDir
    Emit $app (CallRow 4 $gem 7 10 20 ([datetimeoffset]::Now))
    $ide=LogPath 'antigravity-ide' ([guid]::NewGuid().ToString())
    Emit $ide (CallRow 1 $claude 2 200 12 ([datetimeoffset]::Now))
    $end=Get-AntigravityBoundary -SourceRoot $homeDir
    Emit $app (CallRow 5 $gem 20 200 12 ([datetimeoffset]::Now))
    $frozen=Get-AntigravityUsage -SourceRoot $homeDir -Range measurement -Baseline $base -EndBoundary $end -Platform CLI -Project 'other'
    Check ($frozen.Total.Calls -eq 2 -and $frozen.Total.Total -eq 251) 'frozen offsets/all platforms'
    $cp=CallRow 6 $null 2 1 3 $time
    $cp.type='CHECKPOINT'
    Emit $app $cp
    $unknown=CallRow 7 'unknown-variant' 1 0 2 $time
    $unknown.Remove('cache_read_tokens')
    Emit $app $unknown
    [IO.File]::AppendAllText($app,'{"step_index":8',$utf8)
    $r=Get-AntigravityUsage -SourceRoot $homeDir -Session "App / $id"
    Check ($r.Total.Calls -eq 5 -and $r.Total.PricedCalls -eq 3 -and !$r.Total.PricingComplete -and !$r.Total.CacheComplete -and $r.Skipped -eq 1) 'partial line/missing model/unknown rate'
    $t=CallRow 8 'gemini-3.1-pro' 1 200000 10 $time
    $json=$t|ConvertTo-Json -Depth 9 -Compress
    [IO.File]::AppendAllText($app,$json.Substring($json.IndexOf(','))+[Environment]::NewLine,$utf8)
    $r=Get-AntigravityUsage -SourceRoot $homeDir -Model 'gemini-3.1-pro'
    Check ($r.Total.Calls -eq 1 -and [math]::Abs($r.Total.Cost-0.080184) -lt 1e-10) 'completed line / cache counts toward per-request threshold'
    # Exercise the actual STA worker, controls and callback against the isolated fixture tree.
    Add-Type -AssemblyName PresentationFramework,PresentationCore,WindowsBase
    $module=Import-Module (Join-Path $root 'Antigravity.UI.psm1') -Force -PassThru
    [xml]$layout=Get-Content (Join-Path $root MainWindow.xaml) -Raw -Encoding UTF8
    $owner=[Windows.Markup.XamlReader]::Load([Xml.XmlNodeReader]::new($layout))
    Check ($null -ne $owner.FindName('AntigravityButton')) 'dashboard entry'
    $owner.ShowInTaskbar=$false
    $owner.Opacity=0
    $owner.ShowActivated=$false
    $owner.Show()
    try {
        $state=& $module {
            param($parent,$appRoot,$synthetic)
            $script:Dashboard=$null
            # Set the owner before any click, but suppress rendering the secondary window in CI.
            $win=New-AntigravityWindow $parent
            $win.ShowInTaskbar=$false
            $win.Opacity=0
            $win.ShowActivated=$false
            function New-AntigravityWindow { param($Owner) return $win }
            Show-AntigravityDashboard -Owner $parent -Root $appRoot -SourceRoot $synthetic
            $script:Dashboard
        } $owner $root $homeDir
        function Click-And-Wait($name) {
            if ($name -eq 'Auto') { & $module { Start-AntigravityRead 'Auto' } }
            else { $state.UI[$name].RaiseEvent([Windows.RoutedEventArgs]::new([Windows.Controls.Button]::ClickEvent)) }
            $timeout=[datetime]::UtcNow.AddSeconds(15)
            while ($state.Job -and [datetime]::UtcNow -lt $timeout) {
                if ($state.Job.Handle.IsCompleted) { & $module { Complete-AntigravityRead $script:Dashboard.Poll } }
                else { Start-Sleep -Milliseconds 15 }
            }
            Check (!$state.Job -and $state.UI.Status.Text -notmatch '失败') ('async '+$name+' '+$state.UI.Status.Text)
        }
        Click-And-Wait Refresh
        Check ($state.UI.Models.Items.Count -ge 3) 'real dashboard displays model rows'
        Click-And-Wait Start
        Emit $app (CallRow 9 $gem 3 8 2 ([datetimeoffset]::Now))
        Click-And-Wait View
        Check ($state.UI.Total.Text -eq '13') 'live preview'
        Emit $app (CallRow 10 $claude 2 4 5 ([datetimeoffset]::Now))
        Click-And-Wait End
        Check ($state.UI.Total.Text -eq '24') 'end result'
        Check $state.UI.Quota.IsEnabled 'manual quota only linked to measurement'
        $estimates=& $module {
            $snapshot=$script:Dashboard.LastMeasurement
            Get-AntigravityManualEstimate $snapshot Gemini '82%' '80%' 5
            Get-AntigravityManualEstimate $snapshot Claude '76' '72' 168
            Get-AntigravityManualEstimate $snapshot Gemini '10' '12' 5
            Get-AntigravityManualEstimate $snapshot Gemini '' '12' 5
        }
        Check ($estimates[0] -match '18% → 20%.*2%.*0[.,]0027' -and $estimates[1] -match '24% → 28%.*4%.*0[.,]0014') 'independent group and actual percent deltas'
        Check ($estimates[2] -notmatch '\$' -and $estimates[3] -notmatch '\$') 'no fabricated quota for missing or backwards readings'
        $probe=@{ Passed=$false }
        [void]$state.Window.Dispatcher.BeginInvoke([Action]{
            $modal=@($state.Window.OwnedWindows)[0]
            try {
                $line=$modal.FindName('Rows').Children[0]
                $line.Children[2].Text='97'
                $line.Children[4].Text='95'
                $modal.FindName('Confirm').IsChecked=$true
                $go=$modal.FindName('Estimate')
                $go.RaiseEvent([Windows.RoutedEventArgs]::new([Windows.Controls.Button]::ClickEvent))
                $probe.Passed=($go.IsEnabled -and $line.Children[5].Text -match '3% → 5%.*2%')
            } finally { $modal.Close() }
        })
        $state.UI.Quota.RaiseEvent([Windows.RoutedEventArgs]::new([Windows.Controls.Button]::ClickEvent))
        Check $probe.Passed 'manual quota dialog'
        $probe.Passed=$false
        [void]$state.Window.Dispatcher.BeginInvoke([Action]{
            $modal=@($state.Window.OwnedWindows)[0]
            try {
                $price=@($modal.FindName('RatesGrid').ItemsSource | Where-Object Model -eq 'gemini-4-carbon')[0]
                $probe.Passed=($price.Input -eq 4 -and $price.Cached -eq 0.2 -and $price.Output -eq 20)
            } finally { $modal.Close() }
        })
        $state.Window.FindName('Rates').RaiseEvent([Windows.RoutedEventArgs]::new([Windows.Controls.Button]::ClickEvent))
        Check $probe.Passed 'displayed pricing matches computation'
        Emit $app (CallRow 11 $gem 3 8 2 ([datetimeoffset]::Now))
        Click-And-Wait View
        Check ($state.UI.Total.Text -eq '24') 'frozen result retry'
        Check (!$state.UI.UseCli.IsChecked -and !$state.StartQuota) 'CLI is opt-in'

        # Substitute an in-memory responder before simulating consent. Never import the actual runner.
        & $module {
            $stub = @'
            if ($Quota.CliPath -ne 'Z:\Synthetic CLI\agy.exe') { throw 'Path not handed to worker' }
            if ($Action -eq 'Refresh') { throw 'CLI：模拟不可用' }
            $fraction = switch ($Action) { Start {0.82} View {0.80} End {0.79} default {0.12} }
            $raw = '{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"buckets":[{"id":"gemini-weekly","window":"weekly","reset_time":"2099-01-01T00:00:00Z","remaining_fraction":' + $fraction.ToString([CultureInfo]::InvariantCulture) + ' }]}]}}}'
'@
            $source = $script:ReadUsage.ToString().Replace('$raw = Get-AntigravityCliUsage -CliPath $Quota.CliPath',$stub)
            $source = $source.Replace("Import-Module (Join-Path `$Root 'Antigravity.Cli.psm1')",'')
            if ($source -match 'Get-AntigravityCliUsage|Antigravity\.Cli\.psm1') { throw 'Mock not installed' }
            $script:ReadUsage = [scriptblock]::Create($source)
            $script:Dashboard.UI.UseCli = [Windows.Controls.CheckBox]::new()
            $script:Dashboard.CliPath = 'Z:\Synthetic CLI\agy.exe'
            $script:Dashboard.UI.UseCli.IsChecked = $true
        }
        Click-And-Wait Start
        Check ($state.UI.CliValues.Text -match '剩余 82%') 'first quota snapshot'
        Emit $app (CallRow 12 $gem 3 8 2 ([datetimeoffset]::Now))
        Click-And-Wait View
        Check ($state.UI.CliValues.Text -match '18% → 20%.*区间 2%.*0[.,]0027') 'live quota reference'
        $lines=$state.UI.CliValues.Text
        Click-And-Wait Auto
        Check ($state.UI.CliValues.Text -eq $lines) 'timer does not update quota'
        Click-And-Wait Refresh
        Check ($state.UI.CliNote.Text -match '模拟不可用.*上次快照' -and $state.UI.CliValues.Text -eq $lines -and $state.UI.Total.Text -eq '13') 'CLI failure isolated'
        Click-And-Wait End
        Check ($state.UI.CliValues.Text -match '18% → 21%.*区间 3%') 'single frozen end quota'
        Click-And-Wait View
        Check ($state.UI.CliValues.Text -match '18% → 21%.*区间 3%') 'review preserves frozen quota'
    } finally {
        $owner.Close()
    }
    Write-Output "ANTIGRAVITY_TESTS_PASSED $($PSVersionTable.PSVersion)"
} finally {
    [AgUsage]::ClearCache()
    $resolved=[IO.Path]::GetFullPath($homeDir)
    if([IO.Path]::GetDirectoryName($resolved).TrimEnd('\') -ne [IO.Path]::GetTempPath().TrimEnd('\') -or [IO.Path]::GetFileName($resolved) -notmatch '^RadarAG-[0-9a-f]{32}$'){throw 'Unsafe test cleanup path'}
    if(Test-Path -LiteralPath $resolved){ Remove-Item -LiteralPath $resolved -Recurse -Force }
}
