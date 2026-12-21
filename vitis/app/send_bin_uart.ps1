# Send message_preprocessed.bin to the Zybo DDR loader over UART (no Python needed).
# Usage (cmd or PowerShell, from any folder):
#   send_bin_uart.cmd                 -> finds the .bin next to this script and the Zybo COM port
#   send_bin_uart.cmd COM9            -> explicit port
#   send_bin_uart.cmd COM9 other.bin  -> explicit port and file
#   -OutDir <folder> -ClockMHz 111.111 -> where to write the latency files / PL clock
# Start this first, then Run the lobster_ddr_loader app in Vitis.
# After the replay the loader sends every event's latency (LatencyRecorder in the PL);
# this script writes, in -OutDir (default: this folder):
#   Latency_FPGA.txt            one "<ns>ns" line per type 1-4 event (same events and format as the C++ Latency.txt)
#   latency_fpga_events.csv     index, LOBSTER type, cycles, ns for every event
#   latency_fpga_summary.txt    avg / p50 / p95 / p99 / max per event type
param(
    [string]$PortName = "",
    [string]$BinaryPath = "message_preprocessed.bin",
    [int]$BaudRate = 115200,
    [int]$ReadyTimeout = 120,
    [int]$ReplayTimeout = 300,
    [int]$DumpTimeout = 120,
    [double]$ClockMHz = 111.111,
    [string]$OutDir = ""
)
$ErrorActionPreference = 'Stop'
$EventBytes = 16
$BlockBytes = 1024
$here = Split-Path -Parent $MyInvocation.MyCommand.Path

# Allow "send_bin_uart.cmd file.bin" without a port.
if ($PortName -like '*.bin') { $BinaryPath = $PortName; $PortName = "" }

# --- find the binary: as given, else next to this script ---------------------
if (-not (Test-Path -LiteralPath $BinaryPath -PathType Leaf)) {
    $candidate = Join-Path $here (Split-Path -Leaf $BinaryPath)
    if (Test-Path -LiteralPath $candidate -PathType Leaf) { $BinaryPath = $candidate }
    else { throw "$BinaryPath not found in $((Get-Location).Path) or $here" }
}
$BinaryPath = (Resolve-Path -LiteralPath $BinaryPath).Path
$payload = [System.IO.File]::ReadAllBytes($BinaryPath)
if ($payload.Length -eq 0 -or ($payload.Length % $EventBytes) -ne 0) {
    throw "Binary input must contain complete 16-byte events ($($payload.Length) bytes)"
}
$eventCount = $payload.Length / $EventBytes
if ($eventCount -gt 65536) { throw "Binary input exceeds the board capacity of 65536 events" }
Write-Host "Prepared $eventCount packed events ($($payload.Length) bytes) from $BinaryPath"

# --- find the Zybo's COM port (FTDI USB-UART) ---------------------------------
if (-not $PortName) {
    $ftdi = @(Get-CimInstance Win32_PnPEntity |
              Where-Object { $_.PNPDeviceID -like 'FTDIBUS*' -and $_.Name -match '\((COM\d+)\)' })
    if ($ftdi.Count -eq 1) {
        $null = $ftdi[0].Name -match '\((COM\d+)\)'
        $PortName = $Matches[1]
    } else {
        $all = ([System.IO.Ports.SerialPort]::GetPortNames() | Sort-Object) -join ', '
        throw "Could not pick the board's COM port automatically; pass it, e.g. send_bin_uart.cmd COM9. Ports: $all"
    }
}

# --- transfer ------------------------------------------------------------------
$port = New-Object System.IO.Ports.SerialPort $PortName, $BaudRate, ([System.IO.Ports.Parity]::None), 8, ([System.IO.Ports.StopBits]::One)
$port.Encoding = [System.Text.Encoding]::GetEncoding(28591)
$port.DtrEnable = $false
$port.RtsEnable = $false
$port.ReadTimeout = 5000
$port.WriteTimeout = 10000
try {
    $port.Open()
} catch {
    throw "Cannot open $PortName ($($_.Exception.Message)). Close any Serial Monitor / terminal using it."
}
try {
    Write-Host "Using $PortName at $BaudRate baud. Start the loader now (Run in Vitis) if it is not running yet."

    $text = ''
    $deadline = (Get-Date).AddSeconds($ReadyTimeout)
    while ($text -cnotmatch "READY\r?\n") {
        if ((Get-Date) -gt $deadline) { throw "Timed out waiting for READY; is the loader running? (start this script first, then the loader)" }
        $chunk = $port.ReadExisting()
        if ($chunk) { Write-Host -NoNewline $chunk; $text += $chunk } else { Start-Sleep -Milliseconds 20 }
    }

    $port.Write([System.BitConverter]::GetBytes([uint32]$payload.Length), 0, 4)
    $blocks = 0
    for ($offset = 0; $offset -lt $payload.Length; $offset += $BlockBytes) {
        $n = [Math]::Min($BlockBytes, $payload.Length - $offset)
        $port.Write($payload, $offset, $n)
        # Skip a READY line the loader may still have been printing when we started.
        do {
            try { $ack = $port.ReadByte() } catch { $ack = -1 }
        } while ($blocks -eq 0 -and $ack -ge 0 -and $ack -ne 0x4B -and "READY`r`n".Contains([string][char]$ack))
        if ($ack -ne 0x4B) { throw "No ACK for bytes $offset-$($offset + $n - 1); got $ack" }
        if (($blocks % 128) -eq 0 -or $offset + $n -eq $payload.Length) {
            Write-Host "Sent $($offset + $n)/$($payload.Length) bytes"
        }
        $blocks++
    }

    Write-Host "Packed event transfer complete; waiting for DMA completion."
    $latin1 = [System.Text.Encoding]::GetEncoding(28591)
    $text = ''
    $deadline = (Get-Date).AddSeconds($ReplayTimeout)
    while ($text -notmatch 'ddr replay dma complete') {
        if ((Get-Date) -gt $deadline) { throw "Timed out waiting for DMA completion." }
        if ($text -match 'failed|invalid event transfer') { throw "Vitis loader reported an error." }
        $chunk = $port.ReadExisting()
        if ($chunk) { Write-Host -NoNewline $chunk; $text += $chunk } else { Start-Sleep -Milliseconds 20 }
    }

    # --- per-event latency dump from the PL LatencyRecorder ---------------------
    # Everything from here on is read as raw bytes: a text header, then binary.
    $buf = New-Object System.Collections.Generic.List[byte]
    $buf.AddRange($latin1.GetBytes($text.Substring($text.ToLower().IndexOf('ddr replay dma complete'))))
    $n = -1; $start = -1; $shown = 0
    $deadline = (Get-Date).AddSeconds($DumpTimeout)
    while ($true) {
        if ((Get-Date) -gt $deadline) {
            throw "Timed out waiting for the latency dump. Was the bitstream with latency_rec_0 programmed?"
        }
        $avail = $port.BytesToRead
        if ($avail -gt 0) {
            $tmp = New-Object byte[] $avail
            $got = $port.Read($tmp, 0, $avail)
            if ($got -lt $avail) { [Array]::Resize([ref]$tmp, $got) }
            $buf.AddRange($tmp)
        } else {
            Start-Sleep -Milliseconds 20
        }
        if ($n -lt 0) {
            $s = $latin1.GetString($buf.ToArray())
            if ($s -match 'LATREC not found[^\r\n]*') { throw $Matches[0] }
            $m = [regex]::Match($s, 'LATDUMP (\d+)\r\n')
            if ($m.Success) {
                $n = [int]$m.Groups[1].Value
                $start = $m.Index + $m.Length
                Write-Host ($s.Substring(0, $m.Index))
                Write-Host "Receiving $n event latencies..."
            }
        } elseif ($buf.Count -ge $start + 2 * $n) {
            break
        } elseif ($buf.Count - $start -ge $shown + 20000) {
            $shown = $buf.Count - $start
            Write-Host "  $([int]($shown / 2))/$n"
        }
    }
    $raw = $buf.ToArray()

    # --- write the latency files --------------------------------------------------
    if (-not $OutDir) { $OutDir = $here }
    New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
    $nsPerCycle = 1000.0 / $ClockMHz
    $typeNames = @{1='submit'; 2='cancel'; 3='delete'; 4='exec_visible'; 5='exec_hidden'; 6='cross'; 7='halt'}
    $cycles = New-Object int[] $n
    $types = New-Object int[] $n
    $groups = @{}
    $txt = New-Object System.IO.StreamWriter((Join-Path $OutDir 'Latency_FPGA.txt'))
    $csv = New-Object System.IO.StreamWriter((Join-Path $OutDir 'latency_fpga_events.csv'))
    $csv.WriteLine('index,lobster_type,latency_cycles,latency_ns')
    for ($i = 0; $i -lt $n; $i++) {
        $c = [int]$raw[$start + 2 * $i] -bor ([int]$raw[$start + 2 * $i + 1] -shl 8)
        $t = if (16 * $i + 15 -lt $payload.Length) { [int]($payload[16 * $i + 15] -shr 5) } else { 0 }
        $cycles[$i] = $c; $types[$i] = $t
        $ns = $c * $nsPerCycle
        $csv.WriteLine(('{0},{1},{2},{3:F1}' -f $i, $t, $c, $ns))
        if ($t -ge 1 -and $t -le 4) { $txt.WriteLine(('{0}ns' -f [math]::Round($ns))) }
        $name = if ($typeNames.ContainsKey($t)) { $typeNames[$t] } else { "type$t" }
        if (-not $groups.ContainsKey($name)) { $groups[$name] = New-Object System.Collections.Generic.List[int] }
        $groups[$name].Add($c)
    }
    $txt.Close(); $csv.Close()

    function Get-Stats([int[]]$v) {
        $s = [int[]]$v.Clone(); [Array]::Sort($s)
        $k = $s.Length
        $pick = { param($p) $s[[Math]::Min($k - 1, [Math]::Max(0, [int][Math]::Ceiling($p / 100.0 * $k) - 1))] }
        $sum = 0.0; foreach ($x in $s) { $sum += $x }
        '{0,8} {1,10:F1} {2,10:F1} {3,10:F1} {4,10:F1} {5,10:F1}' -f $k, ($sum / $k * $nsPerCycle),
            ((& $pick 50) * $nsPerCycle), ((& $pick 95) * $nsPerCycle), ((& $pick 99) * $nsPerCycle), ($s[$k - 1] * $nsPerCycle)
    }
    $lines = @()
    $lines += "FPGA order-book latency, $n events, clock $ClockMHz MHz ($('{0:F3}' -f $nsPerCycle) ns/cycle)"
    $lines += "Latency = cycles from OrderBookDDR accepting the event to update_done (book only)."
    $lines += ''
    $lines += '{0,-14} {1,8} {2,10} {3,10} {4,10} {5,10} {6,10}' -f 'events', 'count', 'avg ns', 'p50 ns', 'p95 ns', 'p99 ns', 'max ns'
    $sel = New-Object System.Collections.Generic.List[int]
    for ($i = 0; $i -lt $n; $i++) { if ($types[$i] -ge 1 -and $types[$i] -le 4) { $sel.Add($cycles[$i]) } }
    if ($sel.Count) { $lines += '{0,-14} {1}' -f 'types 1-4', (Get-Stats $sel.ToArray()) }
    $lines += '{0,-14} {1}' -f 'all', (Get-Stats $cycles)
    foreach ($name in ($groups.Keys | Sort-Object)) { $lines += '{0,-14} {1}' -f $name, (Get-Stats $groups[$name].ToArray()) }
    $lines | Set-Content -Path (Join-Path $OutDir 'latency_fpga_summary.txt')
    Write-Host ''
    $lines | ForEach-Object { Write-Host $_ }
    Write-Host ''
    Write-Host "Wrote Latency_FPGA.txt, latency_fpga_events.csv and latency_fpga_summary.txt to $OutDir"
    Write-Host "Done: $eventCount events are in DDR and were replayed once."
} finally {
    $port.Close()
}
