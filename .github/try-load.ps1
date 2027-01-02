# Tries App/macOS/kanonotan-load.ps1 on a real Windows, on this computer only.
$ErrorActionPreference = 'Stop'
$script:bad = 0
$file = Join-Path $PSScriptRoot '..\App\macOS\kanonotan-load.ps1' | Resolve-Path | ForEach-Object Path
$shell = (Get-Process -Id $PID).Path
Write-Host "PowerShell $($PSVersionTable.PSVersion) on $([Environment]::OSVersion.Version)"

function Check([string]$what, [bool]$good, $seen) {
    if ($good) { Write-Host "ok    $what  [$seen]" } else { Write-Host "WRONG $what  [$seen]"; $script:bad++ }
}

function Ask([int]$port, [string]$request) {
    $clock = [System.Diagnostics.Stopwatch]::StartNew()
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $client.Connect('127.0.0.1', $port)
        $client.ReceiveTimeout = 20000
        $stream = $client.GetStream()
        $bytes = [System.Text.Encoding]::ASCII.GetBytes($request)
        $stream.Write($bytes, 0, $bytes.Length)
        $text = (New-Object System.IO.StreamReader $stream).ReadToEnd()
    } finally { $client.Close() }
    return [pscustomobject]@{ Text = $text; Body = ($text -split "`r`n`r`n", 2)[1]; Seconds = [Math]::Round($clock.Elapsed.TotalSeconds, 2) }
}
$load = "GET /load HTTP/1.1`r`nHost: pc`r`n`r`n"

function Open-Program([int]$port) {
    $process = Start-Process $shell -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$file`"", '-Address', '127.0.0.1', '-Port', $port -PassThru -WindowStyle Hidden
    foreach ($i in 1..100) {
        try { $c = New-Object System.Net.Sockets.TcpClient; $c.Connect('127.0.0.1', $port); $c.Close(); return $process } catch { Start-Sleep -Milliseconds 200 }
    }
    throw "It does not listen on port $port."
}

# 1. As the user starts it.
$process = Open-Program 8012
try {
    Start-Sleep -Milliseconds 1500
    $first = Ask 8012 $load
    Write-Host $first.Text
    $told = $first.Body | ConvertFrom-Json
    $real = (Get-CimInstance Win32_OperatingSystem).TotalVisibleMemorySize * 1024
    Check 'status and length' ($first.Text.StartsWith('HTTP/1.1 200 OK') -and $first.Text -match "Content-Length: $($first.Body.Length)`r`n") $first.Body.Length
    Check 'whole memory' ($told.memory -eq $real) $told.memory
    Check 'used memory' ($told.used -gt 0 -and $told.used -lt $told.memory) $told.used
    Check 'pressure' (@(1, 2, 4) -contains $told.pressure) $told.pressure
    Check 'processor' ($null -ne $told.processor -and $told.processor -ge 0 -and $told.processor -le 1) $told.processor
    Check 'first answer under 8 s' ($first.Seconds -lt 8) "$($first.Seconds) s"
    Check 'again at once: kept' ((Ask 8012 $load).Body -eq $first.Body) 'same'
    Start-Sleep -Seconds 3
    $next = Ask 8012 $load
    Check 'next answer under 5 s' ($next.Seconds -lt 5) "$($next.Seconds) s"
    foreach ($other in "GET / HTTP/1.1`r`n`r`n", "POST /load HTTP/1.1`r`n`r`n", "GET /loads HTTP/1.1`r`n`r`n") {
        $answer = Ask 8012 $other
        Check 'refuses another request' ($answer.Text.StartsWith('HTTP/1.1 404') -and $answer.Body -eq '{}') $other.Trim()
    }
    # One that says nothing does not keep the others waiting for long.
    $mute = New-Object System.Net.Sockets.TcpClient
    $mute.Connect('127.0.0.1', 8012)
    $after = Ask 8012 $load
    Check 'after a mute one' ($after.Body.StartsWith('{') -and $after.Seconds -lt 6) "$($after.Seconds) s"
    $mute.Close()
    # A busy processor is seen.
    $burners = 1..([Environment]::ProcessorCount) | ForEach-Object { Start-Process $shell -ArgumentList '-NoProfile', '-Command', '$e = [DateTime]::UtcNow.AddSeconds(14); while ([DateTime]::UtcNow -lt $e) { }' -PassThru -WindowStyle Hidden }
    Start-Sleep -Seconds 6
    $busy = (Ask 8012 $load).Body | ConvertFrom-Json
    Check 'busy processor' ($busy.processor -gt 0.7) "$($told.processor) then $($busy.processor)"
    $burners | Stop-Process -Force -ErrorAction SilentlyContinue
} finally { Stop-Process -Id $process.Id -Force -ErrorAction SilentlyContinue }

# 2. With a card of NVIDIA that is made up, and that warns.
$fake = Join-Path ([System.IO.Path]::GetTempPath()) 'fake-smi'
New-Item -ItemType Directory -Force $fake | Out-Null
Set-Content -Encoding Ascii (Join-Path $fake 'nvidia-smi.cmd') "@echo off`r`necho a warning 1>&2`r`necho 12`r`necho 97`r`n"
$path = $env:Path
$env:Path = "$fake;$path"
$process = Open-Program 8013
try {
    $card = (Ask 8013 $load).Body | ConvertFrom-Json
    Check 'the busiest of two cards, in spite of a warning' ($card.graphics -eq 0.97) $card.graphics
} finally { Stop-Process -Id $process.Id -Force -ErrorAction SilentlyContinue; $env:Path = $path }

# 3. Stopped as Ctrl+C stops it: soon, and the port is free again.
$runner = [powershell]::Create()
$null = $runner.AddCommand($file).AddParameter('Address', '127.0.0.1').AddParameter('Port', 8014)
$running = $runner.BeginInvoke()
Start-Sleep -Seconds 4
Check 'answers inside PowerShell' ((Ask 8014 $load).Body.StartsWith('{')) 'yes'
$clock = [System.Diagnostics.Stopwatch]::StartNew()
$runner.Stop()
Check 'stops soon' ($clock.Elapsed.TotalSeconds -lt 2) "$([Math]::Round($clock.Elapsed.TotalSeconds, 2)) s"
$free = New-Object System.Net.Sockets.TcpListener ([System.Net.IPAddress]::Loopback), 8014
try { $free.Start(); $free.Stop(); Check 'port free again' $true 'yes' } catch { Check 'port free again' $false $_.Exception.Message }

# 4. Who is answered.
$tree = [System.Management.Automation.Language.Parser]::ParseFile($file, [ref]$null, [ref]$null)
. ([scriptblock]::Create(($tree.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Test-Private' }, $true)).Extent.Text))
foreach ($ip in '127.0.0.1', '10.1.2.3', '172.16.0.1', '172.31.255.1', '192.168.1.9', '169.254.3.4', '100.64.0.1', '100.127.9.9') { Check 'answers' (Test-Private $ip) $ip }
foreach ($ip in '8.8.8.8', '172.15.0.1', '172.32.0.1', '192.167.1.1', '100.63.0.1', '100.128.0.1', '169.253.1.1', '::1') { Check 'does not answer' (-not (Test-Private $ip)) $ip }

# 5. What Windows says of a card here, if there is one.
try { $engines = @(Get-CimInstance Win32_PerfFormattedData_GPUPerformanceCounters_GPUEngine); Write-Host "graphics counters: $($engines.Count)"; $engines | Select-Object -First 5 -ExpandProperty Name } catch { Write-Host "graphics counters: none ($($_.Exception.Message))" }

Write-Host "$script:bad wrong"
exit $script:bad
