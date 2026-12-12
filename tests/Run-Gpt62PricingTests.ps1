[CmdletBinding()]
param([switch]$SkipIndexer)
Set-StrictMode -Version Latest
$ErrorActionPreference='Stop'
$root=Split-Path -Parent $PSScriptRoot
$module=Import-Module (Join-Path $root 'TokenRader.Core.psm1') -Force -PassThru
$raw=Get-TokenRaderPrices -PricingPath (Join-Path $root 'pricing.json')
$ref=Get-TokenRaderPrices -PricingPath (Join-Path $root 'pricing.json') -SubscriptionReference
function Assert-62([bool]$ok,[string]$why){if(-not $ok){throw ('GPT62 PRICING FAILED: '+$why)}}
function Near-62([double]$expected,[double]$actual,[string]$why){Assert-62 ([Math]::Abs($expected-$actual) -lt 0.000000001) ($why+': expected='+$expected+' actual='+$actual)}
function Usage-62([long]$inputTokens){[pscustomobject]@{Input=$inputTokens;Cached=20000L;Uncached=$inputTokens-20000;Output=1000L;Total=$inputTokens+1000;ReasoningOutput=0L}}
$models=@(
 @{id='gpt-6.2-astra';label='GPT-6.2 Astra';date='2026-11-18';input=8.0;cached=0.4;output=40.0;ultrafast=$true},
 @{id='gpt-6.2-sol';label='GPT-6.2 Sol';date='2026-11-18';input=2.0;cached=0.1;output=10.0;ultrafast=$true},
 @{id='gpt-6.3-astra';label='GPT-6.3 Astra';date='2026-12-12';input=8.0;cached=0.4;output=40.0;ultrafast=$false}
)

$tokens=$null;$errors=$null
$ast=[Management.Automation.Language.Parser]::ParseFile((Join-Path $root 'TokenRader.ps1'),[ref]$tokens,[ref]$errors)
Assert-62 (@($errors).Count -eq 0) 'dashboard parses'
foreach($name in @('Get-ServiceTierLabel','Set-PricingTable')){
 $function=$ast.Find({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name},$true)
 Assert-62 ($null -ne $function) ('dashboard function: '+$name)
 Invoke-Expression $function.Extent.Text
}
$script:PricingDocument=$ref;$script:Prices=$ref;$script:PricingPath=Join-Path $root 'pricing.json'
$script:PricingDataGrid=[pscustomobject]@{ItemsSource=$null};$script:PricingVerifiedText=[pscustomobject]@{Text=''}
Set-PricingTable
foreach($model in $models){
 $apiPrice=Resolve-TokenRaderPrice -Model $model.id -PricingDocument $raw
 $price=Resolve-TokenRaderPrice -Model $model.id -PricingDocument $ref
 Assert-62 ($null -ne $price -and $null -ne $apiPrice) ($model.id+' known in both bases')
 foreach($p in @($apiPrice,$price)){Near-62 $model.input $p.input 'standard input';Near-62 $model.cached $p.cachedInput 'standard cached';Near-62 $model.output $p.output 'standard output'}
 Near-62 $model.input $price.cacheWrite 'subscription cache write is ordinary input subset'
 Near-62 2 $price.serviceTiers.priority.referenceModeMultiplier 'included Fast'
 $tiers=@('default','priority')
 if($model.ultrafast){
  Near-62 6 $price.serviceTiers.ultrafast.referenceModeMultiplier 'included Ultrafast'
  $tiers+='ultrafast'
 }else{
  foreach($document in @($raw,$ref)){
   $unsupported=Get-TokenRaderCost -Usage (Usage-62 30000) -Model $model.id -PricingDocument $document -Scope call -ServiceTier ultrafast
   Assert-62 (-not $unsupported.Known) ($model.id+' has no fabricated Ultrafast price')
  }
 }
 Assert-62 (@(Get-TokenRaderCurrentPricingModels -PricingDocument $ref -ReferenceDate ([datetime]$model.date) | Where-Object {$_.id -eq $model.id}).Count -eq 1) 'current selector includes model once'
 $unrecognized=Get-TokenRaderCost -Usage (Usage-62 30000) -Model $model.id -PricingDocument $ref -Scope call -ServiceTier ultra
 Assert-62 (-not $unrecognized.Known) 'reasoning ultra is not speed mode'
 foreach($suffix in @('-preview','-extra')){Assert-62 ($null -eq (Resolve-TokenRaderPrice -Model ($model.id+$suffix) -PricingDocument $ref)) 'unknown neighboring ID not guessed'}
 Assert-62 ((Resolve-TokenRaderPrice -Model ($model.id+'-'+$model.date) -PricingDocument $ref).id -eq $model.id) 'dated synthetic ID resolves'
 $rows=@($script:PricingDataGrid.ItemsSource | Where-Object { ([string]$_.Model).StartsWith($model.label+' ',[StringComparison]::Ordinal) })
 Assert-62 ($rows.Count -eq (2*$tiers.Count)) ($model.id+' two context rows per supported mode')
 foreach($inputTokens in @(271999L,272000L,272001L)){
  $usage=Usage-62 $inputTokens
  foreach($tier in $tiers){
   $mode=switch($tier){'priority'{2.0};'ultrafast'{6.0};default{1.0}}
   $cost=Get-TokenRaderCost -Usage $usage -Model $model.id -PricingDocument $ref -Scope call -ServiceTier $tier -CacheCreationTokens 10000 -CacheWriteObservable $true
   Assert-62 $cost.Known ('reference cost known '+$model.id+'/'+$tier)
   $long=$inputTokens -gt 272000
   $im=if($long){2.0}else{1.0};$om=if($long){1.5}else{1.0}
   Assert-62 ($cost.LongContextApplied -eq $long) 'reference strict per-call threshold'
   Near-62 (((($inputTokens-20000)*$model.input*$im+20000*$model.cached*$im+1000*$model.output*$om)*$mode)/1000000.0) $cost.TotalCost 'reference context and mode factors applied once'
   $context=if($long){'>'}else{[string][char]0x2264}
   $label=Get-ServiceTierLabel $tier
   $row=@($rows | Where-Object { ([string]$_.Model).EndsWith($label,[StringComparison]::Ordinal) -and ([string]$_.Context).StartsWith($context) })
   Assert-62 ($row.Count -eq 1) ('unique display row '+$model.id+'/'+$tier+'/'+$inputTokens)
   $shown=@{};foreach($field in @('Input','Cached','CacheWrite','Output')){$shown[$field]=[double]::Parse(([string]$row[0].$field).Substring(1),[Globalization.CultureInfo]::InvariantCulture)}
   $displayCost=(($inputTokens-20000)*$shown.Input+20000*$shown.Cached+1000*$shown.Output)/1000000.0
   Near-62 $displayCost $cost.TotalCost ('display matches actual per-call price '+$model.id+'/'+$tier+'/'+$inputTokens)
   Near-62 $shown.Input $shown.CacheWrite 'display cache write is included input rate'
   $api=Get-TokenRaderCost -Usage $usage -Model $model.id -PricingDocument $raw -Scope call -ServiceTier default
   Near-62 ((($inputTokens-20000)*$model.input*$im+20000*$model.cached*$im+1000*$model.output*$om)/1000000.0) $api.TotalCost 'API strict boundary'
  }
 }
}
if($SkipIndexer){Write-Output 'GPT62_PRICING_DIRECT_TESTS_PASSED';return}

# The index and all input files below are synthetic and confined to a fresh temporary directory.
Assert-62 (Initialize-TokenRaderIndexer) 'updated indexer available'
$previousDb=$env:TOKEN_RADER_INDEX_DB
$temp=Join-Path ([IO.Path]::GetTempPath()) ('TokenRader-Gpt62-'+[guid]::NewGuid().ToString('N'))
$sessions=Join-Path $temp 'sessions';$db=Join-Path $temp 'data\private\index.db'
try {
 [void][IO.Directory]::CreateDirectory($sessions)
 $memory=[System.Data.SQLite.SQLiteConnection]::new('Data Source=:memory:;Version=3;New=True;');$memory.Open()
 try {
  [TokenRaderIndexer]::CreateSchema($memory);$fixture=0
  $modelVariants=@($models | ForEach-Object {$_.id;($_.id+'-'+$_.date);($_.id+'-preview')})
  foreach($model in $modelVariants){
   foreach($inputTokens in @(272000L,272001L)){
    $fixture++;$fixturePath=Join-Path $temp ('fixture-'+$fixture+'.jsonl')
    $fixtureRecords=@(
     @{timestamp='2026-11-17T12:00:00Z';type='session_meta';payload=@{id=('fixture-'+$fixture)}},
     @{timestamp='2026-11-17T12:00:00Z';type='turn_context';payload=@{model=$model;service_tier='default'}},
     @{timestamp='2026-11-17T12:00:01Z';type='event_msg';payload=@{type='token_count';info=@{total_token_usage=@{input_tokens=$inputTokens;cached_input_tokens=20000;output_tokens=1000};last_token_usage=@{input_tokens=$inputTokens;cached_input_tokens=20000;output_tokens=1000}}}})
    [IO.File]::WriteAllLines($fixturePath,[string[]]@($fixtureRecords|ForEach-Object{ConvertTo-Json -InputObject $_ -Depth 12 -Compress}),[Text.UTF8Encoding]::new($false))
    [void][TokenRaderIndexer]::ImportFile($memory,$fixturePath,0)
    $check=$memory.CreateCommand()
    try {
     $check.CommandText='SELECT long_context_threshold,long_context_applied FROM token_records WHERE source_path=@path';[void]$check.Parameters.AddWithValue('@path',$fixturePath)
     $reader=$check.ExecuteReader()
     try {
      Assert-62 $reader.Read() 'normalization fixture indexed'
      $known=-not $model.EndsWith('-preview',[StringComparison]::Ordinal)
      $threshold=if($reader.IsDBNull(0)){0L}else{[long]$reader.GetValue(0)}
      Assert-62 ($threshold -eq $(if($known){272000}else{0})) ('indexer exact/datable model '+$model)
      Assert-62 ([long]$reader.GetValue(1) -eq $(if($known -and $inputTokens -gt 272000){1}else{0})) ('indexer normalized boundary '+$model+'/'+$inputTokens)
     } finally {$reader.Dispose()}
    } finally {$check.Dispose()}
   }
  }
 } finally {$memory.Dispose()}
 $env:TOKEN_RADER_INDEX_DB=$db;Close-TokenRaderIndex
 $expected=0.0;$offsets=@{}
 foreach($model in @($models | ForEach-Object {$_.id})){
  $path=Join-Path $sessions ($model+'.jsonl');$records=@(
   @{timestamp='2026-11-17T12:00:00Z';type='session_meta';payload=@{id=$model}},
   @{timestamp='2026-11-17T12:00:00Z';type='turn_context';payload=@{model=$model;service_tier='priority'}})
  $total=0L
  foreach($inputTokens in @(271999L,272000L,272001L)){
   $total+=$inputTokens
   $records+=@{timestamp='2026-11-17T12:00:01Z';type='event_msg';payload=@{type='token_count';info=@{total_token_usage=@{input_tokens=$total;cached_input_tokens=20000*($records.Count-1);output_tokens=1000*($records.Count-1)};last_token_usage=@{input_tokens=$inputTokens;cached_input_tokens=20000;output_tokens=1000}}}}
   $expected+=(Get-TokenRaderCost -Usage (Usage-62 $inputTokens) -Model $model -PricingDocument $ref -Scope call -ServiceTier priority).TotalCost
  }
  [IO.File]::WriteAllLines($path,[string[]]@($records|ForEach-Object{ConvertTo-Json -InputObject $_ -Depth 12 -Compress}),[Text.UTF8Encoding]::new($false))
  $offsets[$path]=[long](Get-Item -LiteralPath $path).Length
 }
 New-TokenRaderIndex -SessionsRoot $sessions -Force | Out-Null
 $connection=(Get-TokenRaderIndex).Connection;$command=$connection.CreateCommand()
 try {
  $command.CommandText='SELECT call_input,long_context_threshold,long_context_applied FROM token_records ORDER BY call_input'
  $reader=$command.ExecuteReader();$indexed=0
  try {while($reader.Read()){
   $inputTokens=[long]$reader.GetValue(0)
   Assert-62 ([long]$reader.GetValue(1) -eq 272000) 'indexer retains model threshold'
   Assert-62 ([long]$reader.GetValue(2) -eq $(if($inputTokens -gt 272000){1}else{0})) 'indexer strict per-call boundary'
   $indexed++
  }} finally {$reader.Dispose()}
  Assert-62 ($indexed -eq 9) 'nine calls indexed'
 } finally {$command.Dispose()}
 $baseline=[pscustomobject]@{StartedAt=[DateTimeOffset]::MinValue;SessionsRoot=$sessions;StartOffsets=@{};Files=@();RateLimits=$null;StartRateLimits=$null}
 $result=Get-TokenRaderIndexedIntervalResult -Baseline $baseline -PricingDocument $ref -EndOffsets $offsets -EndedAt ([DateTimeOffset]::Parse('2026-11-18T00:00:00Z')) -ScanRateLimits:$false
 Assert-62 ($result.PricingComplete -and $result.CountedEvents -eq 9) 'all nine synthetic calls priced'
 Assert-62 ($result.StandardContextEvents -eq 6 -and $result.LongContextEvents -eq 3) 'aggregate preserves individual strict boundary classifications'
 Near-62 $expected $result.TotalCost 'aggregate equals sum of original calls'
 Write-Output 'GPT62_PRICING_TESTS_PASSED'
} finally {
 try {& $module {Close-TokenRaderIndex}} catch {}
 if($null -eq $previousDb){Remove-Item Env:\TOKEN_RADER_INDEX_DB -ErrorAction SilentlyContinue}else{$env:TOKEN_RADER_INDEX_DB=$previousDb}
 $resolved=[IO.Path]::GetFullPath($temp);$prefix=[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')+'\TokenRader-Gpt62-'
 if(-not $resolved.StartsWith($prefix,[StringComparison]::OrdinalIgnoreCase)){throw 'Unsafe synthetic cleanup target'}
 Remove-Item -LiteralPath $resolved -Recurse -Force
}
