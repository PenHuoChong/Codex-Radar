Set-StrictMode -Version Latest

function Get-AntigravityLocalApplicationData {
    [Environment]::GetFolderPath([Environment+SpecialFolder]::LocalApplicationData)
}

function Get-AntigravityPathAttributes {
    param([string]$Path)
    [IO.File]::GetAttributes($Path)
}

function Test-AntigravityLocalDrive {
    param([string]$Path)
    [IO.DriveInfo]::new([IO.Path]::GetPathRoot($Path)).DriveType -eq [IO.DriveType]::Fixed
}

function Test-AntigravityPublisher {
    param([string]$Path)
    $sig = Microsoft.PowerShell.Security\Get-AuthenticodeSignature -LiteralPath $Path -ErrorAction Stop
    return ($sig.Status -eq 'Valid' -and $sig.SignatureType -eq 'Authenticode' -and
        $sig.SignerCertificate.GetNameInfo([Security.Cryptography.X509Certificates.X509NameType]::SimpleName,$false) -ceq 'Google LLC')
}

function Resolve-AntigravityCliPath {
    param([string]$CliPath = '')
    if ($CliPath) {
        # Never search PATH or fall back to a different binary after an explicit choice.
        if ($CliPath -notmatch '^[a-z]:\\[^:]*$' -or [IO.Path]::GetFileName($CliPath) -ne 'agy.exe' -or
            !(Test-AntigravityLocalDrive $CliPath)) { throw 'CLI：安装位置不是受支持的普通本机路径。' }
        $path = [IO.Path]::GetFullPath($CliPath)
    } else {
        $localAppData = Get-AntigravityLocalApplicationData
        if ($localAppData -notmatch '^[A-Za-z]:\\') {
            throw 'CLI：找不到受支持的本机安装位置。'
        }
        $path = [IO.Path]::GetFullPath([IO.Path]::Combine($localAppData, 'agy\bin\agy.exe'))
    }
    $entry = $path
    $expectDirectory = $false
    while ($entry) {
        $attributes = Get-AntigravityPathAttributes $entry
        $isDirectory = ($attributes -band [IO.FileAttributes]::Directory) -ne 0
        if (($attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0 -or $isDirectory -ne $expectDirectory) {
            throw 'CLI：安装位置不是受支持的普通本机路径。'
        }
        $entry = [IO.Path]::GetDirectoryName($entry)
        $expectDirectory = $true
    }
    if ($CliPath -and !(Test-AntigravityPublisher $path)) { throw 'CLI：无法验证 Google 签名。' }
    $path
}

function New-AntigravityCliStartInfo {
    param(
        [string]$Path,
        [ValidateSet('Version', 'Usage')][string]$Operation
    )

    $startInfo = [Diagnostics.ProcessStartInfo]::new()
    $startInfo.FileName = $Path
    $startInfo.WorkingDirectory = [IO.Path]::GetDirectoryName($Path)
    $startInfo.Arguments = if ($Operation -eq 'Version') { '--version' } else { 'usage --json' }
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.RedirectStandardInput = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    $startInfo
}

function Read-AntigravityCliOutput {
    param(
        [IO.Stream]$Stdout,
        [IO.Stream]$Stderr,
        [scriptblock]$HasExited,
        [Diagnostics.Stopwatch]$Clock,
        [int]$TimeoutMs,
        [int]$StdoutLimit,
        [int]$StderrLimit
    )

    # Read both pipes concurrently without building unbounded strings or logging stderr.
    $output = [IO.MemoryStream]::new()
    $streams = @(
        @{ Pipe = $Stdout; Buffer = [byte[]]::new(4096); Limit = $StdoutLimit; Count = 0; Task = $null; Eof = $false; Capture = $true }
        @{ Pipe = $Stderr; Buffer = [byte[]]::new(4096); Limit = $StderrLimit; Count = 0; Task = $null; Eof = $false; Capture = $false }
    )
    try {
        foreach ($pipe in $streams) {
            $pipe.Task = $pipe.Pipe.ReadAsync($pipe.Buffer, 0, $pipe.Buffer.Length)
        }
        while ($true) {
            if ($Clock.ElapsedMilliseconds -ge $TimeoutMs) {
                throw 'CLI：命令超时。'
            }
            $madeProgress = $false
            foreach ($pipe in $streams) {
                if ($pipe.Eof -or -not $pipe.Task.IsCompleted) { continue }
                $madeProgress = $true
                $read = $pipe.Task.GetAwaiter().GetResult()
                if ($read -eq 0) {
                    $pipe.Eof = $true
                    continue
                }
                $pipe.Count += $read
                if ($pipe.Count -gt $pipe.Limit) {
                    throw 'CLI：命令输出超过安全上限。'
                }
                if ($pipe.Capture) { $output.Write($pipe.Buffer, 0, $read) }
                $pipe.Task = $pipe.Pipe.ReadAsync($pipe.Buffer, 0, $pipe.Buffer.Length)
            }
            if ($streams[0].Eof -and $streams[1].Eof -and (& $HasExited)) { break }
            if (-not $madeProgress) { Start-Sleep -Milliseconds 10 }
        }

        [Text.UTF8Encoding]::new($false, $true).GetString($output.ToArray())
    } finally {
        $output.Dispose()
    }
}

function Invoke-AntigravityCliCommand {
    param(
        [string]$Path,
        [ValidateSet('Version', 'Usage')][string]$Operation
    )

    $process = [Diagnostics.Process]::new()
    $started = $false
    $stdoutReader = $null
    $stderrReader = $null
    try {
        $process.StartInfo = New-AntigravityCliStartInfo $Path $Operation
        $timeoutMs = if ($Operation -eq 'Version') { 5000 } else { 15000 }
        $stdoutLimit = if ($Operation -eq 'Version') { 1024 } else { 262144 }
        $clock = [Diagnostics.Stopwatch]::StartNew()
        $started = $process.Start()
        if (-not $started) { throw 'CLI：无法启动命令。' }
        $process.StandardInput.Close()
        $stdoutReader = $process.StandardOutput
        $stderrReader = $process.StandardError
        $stdout = Read-AntigravityCliOutput -Stdout $stdoutReader.BaseStream -Stderr $stderrReader.BaseStream `
            -HasExited { $process.HasExited } -Clock $clock -TimeoutMs $timeoutMs -StdoutLimit $stdoutLimit -StderrLimit 32768
        if ($process.ExitCode -ne 0) { throw 'CLI：命令执行失败。' }
        $stdout
    } finally {
        try {
            if ($started -and -not $process.HasExited) {
                $process.Kill()
                $null = $process.WaitForExit(500)
            }
        } catch {
            # Never report cleanup diagnostics, or attempt to stop unrelated processes.
        }
        foreach ($reader in @($stdoutReader, $stderrReader)) {
            if ($null -ne $reader) {
                try { $reader.Dispose() } catch { }
            }
        }
        $process.Dispose()
    }
}

function Get-AntigravityCliUsage {
    param([string]$CliPath = '')
    try {
        $path = Resolve-AntigravityCliPath -CliPath $CliPath
    } catch {
        throw 'CLI：找不到受支持的安装，或安装路径不安全。'
    }

    try {
        $versionOutput = Invoke-AntigravityCliCommand $path Version
    } catch {
        throw 'CLI：无法检查版本。'
    }

    $version = $null
    $versionMatch = [regex]::Match([string]$versionOutput, '\A\s*(?:agy (?:version )?)?([0-9]+\.[0-9]+\.[0-9]+)(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?\s*\z')
    if (-not $versionMatch.Success -or -not [Version]::TryParse($versionMatch.Groups[1].Value, [ref]$version) -or $version -lt [Version]'1.5.28') {
        throw 'CLI：需要 1.5.28 或更新的正式版本。'
    }

    try {
        # Verify the fixed path again before launching the second and final command.
        if ((Resolve-AntigravityCliPath -CliPath $CliPath) -cne $path) { throw 'CLI：安装路径已变化。' }
        Invoke-AntigravityCliCommand $path Usage
    } catch {
        if ($_.Exception.Message -in @('CLI：命令超时。', 'CLI：命令输出超过安全上限。')) {
            throw $_.Exception.Message
        }
        throw 'CLI：无法查询配额。'
    }
}

Export-ModuleMember -Function Get-AntigravityCliUsage
