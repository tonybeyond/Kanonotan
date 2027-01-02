# Tells Kanonotan, on your Mac, what this Windows PC uses: memory, processor and graphics, and, where LM Studio
# is installed, how much graphics memory each of its models needs. It only reads, answers private networks only,
# and tells nothing else. MIT License.
#
# Start it in PowerShell, in the folder of this file, and leave the window open:
#   powershell -ExecutionPolicy Bypass -File .\kanonotan-load.ps1
# The first time, Windows may ask whether to allow it on your network: allow it. Ctrl+C stops it.
# On a PC with several networks, -Address 192.168.1.30 answers on that address only.

param([string]$Address = '0.0.0.0', [int]$Port = 8012)

$ErrorActionPreference = 'Stop'
$smi = Get-Command nvidia-smi -ErrorAction SilentlyContinue

function Test-Private([System.Net.IPAddress]$ip) {
    $b = $ip.GetAddressBytes()
    if ($b.Length -ne 4) { return $false }
    # 169.254 is a cable between two computers; 100.64 and on, NetBird and Tailscale.
    return $b[0] -eq 127 -or $b[0] -eq 10 -or ($b[0] -eq 172 -and $b[1] -ge 16 -and $b[1] -le 31) -or
        ($b[0] -eq 192 -and $b[1] -eq 168) -or ($b[0] -eq 169 -and $b[1] -eq 254) -or
        ($b[0] -eq 100 -and $b[1] -ge 64 -and $b[1] -le 127)
}

function Get-Graphics {
    if ($smi) {
        try {
            # Windows PowerShell 5.1 would take a mere warning for a failure. This change ends with the function.
            $ErrorActionPreference = 'Continue'
            # With several cards, the one that works most.
            $all = @(& $smi.Source --query-gpu=utilization.gpu --format=csv,noheader,nounits 2>$null | Where-Object { $_ -match '^\s*\d+\s*$' } | ForEach-Object { [int]$_ })
            if ($all.Count) { return ($all | Measure-Object -Maximum).Maximum / 100 }
        } catch { }
        $ErrorActionPreference = 'Stop'
    }
    try {
        # Any other card, as the Task Manager counts it: the programs add up, and the busiest part of the card tells.
        # Only the parts a model uses: a film is read by another one.
        $parts = @{}
        foreach ($one in Get-CimInstance Win32_PerfFormattedData_GPUPerformanceCounters_GPUEngine) {
            if ($one.Name -notmatch '_engtype_(3D|Compute|Cuda|Graphics)') { continue }
            $part = $one.Name -replace '^pid_\d+_', ''
            $parts[$part] = [double]$parts[$part] + [double]$one.UtilizationPercentage
        }
        if ($parts.Count) { return [Math]::Min(($parts.Values | Measure-Object -Maximum).Maximum / 100, 1) }
    } catch { }
    return $null
}

function Get-Load {
    $system = Get-CimInstance Win32_OperatingSystem
    $memory = [long]$system.TotalVisibleMemorySize * 1024
    $free = [long]$system.FreePhysicalMemory * 1024
    $load = [ordered]@{ memory = $memory; used = $memory - $free; pressure = 1 }
    if ($free -lt $memory * 0.02) { $load.pressure = 4 } elseif ($free -lt $memory * 0.05) { $load.pressure = 2 }
    try {
        $processor = Get-CimInstance Win32_PerfFormattedData_PerfOS_Processor -Filter "Name='_Total'"
        # Without its counters, Windows gives nothing, which would count as zero.
        if ($null -ne $processor) { $load.processor = [double]$processor.PercentProcessorTime / 100 }
    } catch { }
    $graphics = Get-Graphics
    if ($null -ne $graphics) { $load.graphics = [double]$graphics }
    return ConvertTo-Json $load -Compress
}

# What LM Studio estimates for each of its models with each context. It loads nothing. Apart, as it takes a second for each.
$studio = Join-Path $env:USERPROFILE '.lmstudio\bin\lms.exe'
$estimates = {
    param($studio, $smi)
    $ErrorActionPreference = 'Continue'
    $all = [ordered]@{ models = @{} }
    if ($smi) {
        # With several cards, LM Studio shares a model between them.
        $cards = @(& $smi --query-gpu=memory.total --format=csv,noheader,nounits 2>$null | Where-Object { $_ -match '^\s*\d+\s*$' } | ForEach-Object { [long]$_ })
        if ($cards.Count) { $all.graphics = [long]($cards | Measure-Object -Sum).Sum * 1MB }
    }
    $list = (cmd /c "`"$studio`" ls --json < nul 2>nul" | Out-String) | ConvertFrom-Json
    foreach ($one in @($list | Where-Object { $_.type -eq 'llm' } | Select-Object -First 40)) {
        # It becomes part of a command.
        if ($one.modelKey -notmatch '^[A-Za-z0-9][A-Za-z0-9._/@:+-]*$') { continue }
        $needs = @{}
        foreach ($context in 32768, 65536, 131072, 262144) {
            if ($one.maxContextLength -and $context -gt $one.maxContextLength) { continue }
            $text = cmd /c "`"$studio`" load --estimate-only $($one.modelKey) --context-length $context --gpu max -y < nul 2>&1" | Out-String
            if ($text -match 'GPU Memory:\s*([\d.,]+)\s*(GiB|MiB)') {
                $size = [double]::Parse($Matches[1].Replace(',', ''), [Globalization.CultureInfo]::InvariantCulture)
                $needs["$context"] = [long]($size * $(if ($Matches[2] -eq 'GiB') { 1GB } else { 1MB }))
            }
        }
        if ($needs.Count) { $all.models[$one.modelKey] = $needs }
    }
    ConvertTo-Json $all -Compress -Depth 5
}
$job = $null
$known = ''
$knownAge = [System.Diagnostics.Stopwatch]::new()

# What is known, or nothing at first: the answer does not wait for LM Studio.
function Get-Contexts {
    if ($script:job -and $script:job.State -ne 'Running') {
        $text = @(Receive-Job $script:job -ErrorAction SilentlyContinue) | Select-Object -Last 1
        Remove-Job $script:job -Force
        $script:job = $null
        if ("$text".StartsWith('{')) { $script:known = "$text" }
        $script:knownAge.Restart()
    }
    if (-not $script:job -and (Test-Path $studio) -and (-not $script:knownAge.IsRunning -or $script:knownAge.Elapsed.TotalMinutes -ge 10)) {
        $script:job = Start-Job -ScriptBlock $estimates -ArgumentList $studio, $(if ($smi) { $smi.Source } else { '' })
    }
    return $script:known
}

$listener = New-Object System.Net.Sockets.TcpListener ([System.Net.IPAddress]::Parse($Address)), $Port
$listener.Start()
Write-Host "Kanonotan can read the load of this PC on port $Port. Ctrl+C stops it."
$last = ''
$age = [System.Diagnostics.Stopwatch]::new()
try {
    while ($true) {
        # Not a call that waits: Ctrl+C would wait with it.
        if (-not $listener.Pending()) { Start-Sleep -Milliseconds 100; continue }
        $client = $listener.AcceptTcpClient()
        try {
            if (-not (Test-Private $client.Client.RemoteEndPoint.Address)) { continue }
            $client.ReceiveTimeout = 1000
            $client.SendTimeout = 2000
            $stream = $client.GetStream()
            $buffer = New-Object byte[] 4096
            $head = ''
            $end = [DateTime]::UtcNow.AddSeconds(3)
            while (-not $head.Contains("`r`n`r`n") -and $head.Length -lt 8192 -and [DateTime]::UtcNow -lt $end) {
                $count = $stream.Read($buffer, 0, $buffer.Length)
                if ($count -le 0) { break }
                $head += [System.Text.Encoding]::ASCII.GetString($buffer, 0, $count)
            }
            if ($head.StartsWith('GET /load ') -and $head.Contains("`r`n`r`n")) {
                if (-not $last -or $age.Elapsed.TotalSeconds -ge 2) {
                    $last = Get-Load
                    $age.Restart()
                }
                $status = '200 OK'
                $body = $last
            } elseif ($head.StartsWith('GET /contexts ') -and $head.Contains("`r`n`r`n") -and ($found = Get-Contexts)) {
                $status = '200 OK'
                $body = $found
            } else {
                $status = '404 Not Found'
                $body = '{}'
            }
            $answer = "HTTP/1.1 $status`r`nContent-Type: application/json`r`nContent-Length: $($body.Length)`r`nConnection: close`r`n`r`n$body"
            $bytes = [System.Text.Encoding]::ASCII.GetBytes($answer)
            $stream.Write($bytes, 0, $bytes.Length)
        } catch {
            # One that leaves in the middle, or a counter that fails, does not stop the others.
            Write-Verbose $_.Exception.Message
        } finally { $client.Close() }
    }
} finally {
    $listener.Stop()
    if ($job) { Remove-Job $job -Force }
}
