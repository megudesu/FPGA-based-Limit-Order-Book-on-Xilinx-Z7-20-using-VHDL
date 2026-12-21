param(
    [Parameter(Mandatory = $true)][string]$PortName,
    [Parameter(Mandatory = $true)][string]$BinaryPath,
    [int]$BaudRate = 115200
)

$ErrorActionPreference = 'Stop'
$resolvedBinary = (Resolve-Path -LiteralPath $BinaryPath).Path
$pythonSender = Join-Path $PSScriptRoot 'send_csv_uart.py'
& py $pythonSender $PortName $resolvedBinary --baud $BaudRate
if ($LASTEXITCODE -ne 0) {
    throw "Binary event transfer failed with exit code $LASTEXITCODE."
}
