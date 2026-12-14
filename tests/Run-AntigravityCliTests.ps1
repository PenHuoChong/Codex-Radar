$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$module = Import-Module (Join-Path $PSScriptRoot '..\Antigravity.Cli.psm1') -Force -PassThru

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

function Assert-Throws {
    param([scriptblock]$Action, [string]$Expected)
    $failure = $null
    try { $null = & $Action } catch { $failure = $_.Exception.Message }
    Assert-True ($failure -ceq $Expected) "Unexpected failure: [$failure]"
}

try {
    # All path inspection is synthetic, and no process is launched in these checks.
    & $module {
        $script:FakeLocalAppData = 'Z:\Synthetic'
        $script:FakeReparsePoint = $null
        $script:FakeCustomPath = 'Z:\Synthetic Tools\Antigravity CLI\agy.exe'
        $script:FakeFixedDrive = $true
        $script:FakeGooglePublisher = $true
        function script:Get-AntigravityLocalApplicationData { $script:FakeLocalAppData }
        function script:Test-AntigravityLocalDrive {
            param([string]$Path)
            $script:FakeFixedDrive
        }
        function script:Test-AntigravityPublisher {
            param([string]$Path)
            $script:FakeGooglePublisher
        }
        function script:Get-AntigravityPathAttributes {
            param([string]$Path)
            if ($Path -eq $script:FakeReparsePoint) { return [IO.FileAttributes]::ReparsePoint }
            if ($Path.EndsWith('agy.exe')) { return [IO.FileAttributes]::Archive }
            [IO.FileAttributes]::Directory
        }
    }
    $path = 'Z:\Synthetic\agy\bin\agy.exe'
    Assert-True ((& $module { Resolve-AntigravityCliPath }) -ceq $path) 'Expected only the fixed installation path.'
    foreach ($entry in @($path, 'Z:\Synthetic\agy\bin', 'Z:\Synthetic\agy', 'Z:\Synthetic', 'Z:\')) {
        & $module { param($entry) $script:FakeReparsePoint = $entry } $entry
        Assert-Throws { & $module { Resolve-AntigravityCliPath } } 'CLI：安装位置不是受支持的普通本机路径。'
    }
    & $module { $script:FakeLocalAppData = '\\server\share' }
    Assert-Throws { & $module { Resolve-AntigravityCliPath } } 'CLI：找不到受支持的本机安装位置。'
    & $module { $script:FakeLocalAppData = 'Z:\Synthetic'; $script:FakeReparsePoint = $null }

    $customPath = & $module { $script:FakeCustomPath }
    Assert-True ((& $module { param($p) Resolve-AntigravityCliPath -CliPath $p } $customPath) -ceq $customPath) 'Expected the selected signed CLI path.'
    foreach ($operation in @('Version', 'Usage')) {
        $start = & $module { param($path, $operation) New-AntigravityCliStartInfo $path $operation } $path $operation
        $expected = if ($operation -eq 'Version') { '--version' } else { 'usage --json' }
        Assert-True ($start.FileName -ceq $path -and $start.WorkingDirectory -ceq 'Z:\Synthetic\agy\bin' -and $start.Arguments -ceq $expected) 'Unexpected command.'
        Assert-True (-not $start.UseShellExecute -and $start.CreateNoWindow -and $start.RedirectStandardInput -and $start.RedirectStandardOutput -and $start.RedirectStandardError) 'Unsafe process settings.'
        $start = & $module { param($path, $operation) New-AntigravityCliStartInfo $path $operation } $customPath $operation
        Assert-True ($start.FileName -ceq $customPath -and $start.WorkingDirectory -ceq 'Z:\Synthetic Tools\Antigravity CLI' -and $start.Arguments -ceq $expected) 'A path with spaces must stay separate from the fixed command arguments.'
    }

    $readOutput = {
        param($stdout, $stderr, $exitObserved, $timeout, $limit)
        $outPipe = [IO.MemoryStream]::new([Text.Encoding]::UTF8.GetBytes($stdout))
        $errPipe = [IO.MemoryStream]::new([Text.Encoding]::UTF8.GetBytes($stderr))
        try {
            Read-AntigravityCliOutput $outPipe $errPipe { $exitObserved }.GetNewClosure() ([Diagnostics.Stopwatch]::StartNew()) $timeout $limit $limit
        } finally {
            $outPipe.Dispose()
            $errPipe.Dispose()
        }
    }
    Assert-True ((& $module $readOutput '配额' 'ignored stderr' $true 1000 32) -ceq '配额') 'Expected only UTF-8 stdout.'
    Assert-True ((& $module $readOutput ('x' * 4097) '' $true 1000 4097).Length -eq 4097) 'Expected bounded output across multiple reads.'
    Assert-Throws { & $module $readOutput 'x' '123456789' $true 1000 8 } 'CLI：命令输出超过安全上限。'
    Assert-Throws { & $module $readOutput '123456789' 'x' $true 1000 8 } 'CLI：命令输出超过安全上限。'
    Assert-Throws { & $module $readOutput 'x' '' $false 20 8 } 'CLI：命令超时。'

    # Replace the only process-launch function before testing the public entry point.
    & $module {
        $script:Calls = [Collections.Generic.List[string]]::new()
        $script:ExpectedPath = 'Z:\Synthetic\agy\bin\agy.exe'
        $script:VersionOutput = ''
        $script:UsageOutput = "{`"synthetic`":true}`n"
        $script:FailOperation = ''
        $script:PathChangeAfterVersion = $false
        function script:Invoke-AntigravityCliCommand {
            param([string]$Path, [string]$Operation)
            $script:Calls.Add($Operation)
            if ($Path -cne $script:ExpectedPath) { throw 'Unexpected executable.' }
            if ($Operation -eq $script:FailOperation) { throw 'synthetic private diagnostic' }
            if ($Operation -eq 'Version') {
                if ($script:PathChangeAfterVersion) { $script:FakeReparsePoint = $Path }
                return $script:VersionOutput
            }
            $script:UsageOutput
        }
    }
    foreach ($version in @('1.5.28', 'agy version 1.5.28', 'agy 2.0.0+build.5')) {
        & $module { param($v) $script:Calls.Clear(); $script:VersionOutput = $v } $version
        $actual = @(Get-AntigravityCliUsage)
        Assert-True ($actual.Count -eq 1 -and $actual[0] -ceq "{`"synthetic`":true}`n") 'Public entry point must return only unmodified stdout.'
        Assert-True ((& $module { $script:Calls -join ',' }) -ceq 'Version,Usage') 'Commands must run once in order.'
    }
    foreach ($version in @('', '1.5.27', 'agy version 1.6.0-beta.1', '1.6.0.0', '1.6.0+foo..bar', 'error: 1.6.0', '999999999999.1.0')) {
        & $module { param($v) $script:Calls.Clear(); $script:VersionOutput = $v } $version
        Assert-Throws { Get-AntigravityCliUsage } 'CLI：需要 1.5.28 或更新的正式版本。'
        Assert-True ((& $module { $script:Calls -join ',' }) -ceq 'Version') 'Invalid version must not trigger usage.'
    }
    & $module { $script:Calls.Clear(); $script:VersionOutput = '1.5.28'; $script:PathChangeAfterVersion = $true }
    Assert-Throws { Get-AntigravityCliUsage } 'CLI：无法查询配额。'
    Assert-True ((& $module { $script:Calls -join ',' }) -ceq 'Version') 'Replaced path must not trigger usage.'
    & $module { $script:Calls.Clear(); $script:PathChangeAfterVersion = $false }
    Assert-Throws { Get-AntigravityCliUsage } 'CLI：找不到受支持的安装，或安装路径不安全。'
    Assert-True ((& $module { $script:Calls.Count }) -eq 0) 'Unsafe path must not trigger version or usage.'
    & $module { $script:Calls.Clear(); $script:FakeReparsePoint = $null; $script:FailOperation = 'Version' }
    Assert-Throws { Get-AntigravityCliUsage } 'CLI：无法检查版本。'
    Assert-True ((& $module { $script:Calls -join ',' }) -ceq 'Version') 'Version command failure must not trigger usage or retry.'
    & $module { $script:Calls.Clear(); $script:FailOperation = 'Usage' }
    Assert-Throws { Get-AntigravityCliUsage } 'CLI：无法查询配额。'
    Assert-True ((& $module { $script:Calls -join ',' }) -ceq 'Version,Usage') 'Usage command failure must not retry or fall back.'

    & $module { $script:Calls.Clear(); $script:FailOperation = ''; $script:ExpectedPath = $script:FakeCustomPath }
    $actual = @(Get-AntigravityCliUsage -CliPath $customPath)
    Assert-True ($actual.Count -eq 1 -and $actual[0] -ceq "{`"synthetic`":true}`n") 'The selected CLI must return only unmodified stdout.'
    Assert-True ((& $module { $script:Calls -join ',' }) -ceq 'Version,Usage') 'The selected CLI must handle both commands.'
    $unsafeInstall = 'CLI：找不到受支持的安装，或安装路径不安全。'
    foreach ($candidate in @('Z:\Synthetic Tools\Antigravity CLI\not-agy.exe', '\\server\share\agy.exe', '.\agy.exe')) {
        & $module { $script:Calls.Clear() }
        Assert-Throws { Get-AntigravityCliUsage -CliPath $candidate } $unsafeInstall
        Assert-True ((& $module { $script:Calls.Count }) -eq 0) 'An invalid selected path must not trigger either command or fall back to the default install.'
    }
    foreach ($entry in @($customPath, 'Z:\Synthetic Tools\Antigravity CLI', 'Z:\Synthetic Tools', 'Z:\')) {
        & $module { param($entry) $script:Calls.Clear(); $script:FakeReparsePoint = $entry } $entry
        Assert-Throws { Get-AntigravityCliUsage -CliPath $customPath } $unsafeInstall
        Assert-True ((& $module { $script:Calls.Count }) -eq 0) 'A selected path with a reparse point must not trigger either command.'
    }
    & $module { $script:Calls.Clear(); $script:FakeReparsePoint = $null; $script:FakeGooglePublisher = $false }
    Assert-Throws { Get-AntigravityCliUsage -CliPath $customPath } $unsafeInstall
    Assert-True ((& $module { $script:Calls.Count }) -eq 0) 'A wrong publisher must not trigger either command.'
    & $module { $script:Calls.Clear(); $script:FakeGooglePublisher = $true; $script:FakeFixedDrive = $false }
    Assert-Throws { Get-AntigravityCliUsage -CliPath $customPath } $unsafeInstall
    Assert-True ((& $module { $script:Calls.Count }) -eq 0) 'A non-fixed drive must not trigger either command.'
    & $module { $script:Calls.Clear(); $script:FakeFixedDrive = $true; $script:PathChangeAfterVersion = $true }
    Assert-Throws { Get-AntigravityCliUsage -CliPath $customPath } 'CLI：无法查询配额。'
    Assert-True ((& $module { $script:Calls -join ',' }) -ceq 'Version') 'A selected path that changes after Version must not trigger Usage.'

    'Antigravity CLI synthetic tests passed.'
} finally {
    Remove-Module $module
}
