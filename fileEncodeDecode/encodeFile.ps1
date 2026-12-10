<#
.SYNOPSIS
    Streams any file (including very large files such as 5GB+) to Base64-encoded output file(s),
    automatically splitting into parts when exceeding MaxPartSizeMB.

.DESCRIPTION
    Reads the input file in 768 KB (3 * 256 * 1024 bytes) chunks so memory usage stays constant (~few MB)
    regardless of file size. Because 768 KB is an exact multiple of 3 bytes, every intermediate chunk
    encodes to exactly 1 MB (1,048,576 bytes) of Base64 with no '=' padding until the final EOF chunk.

    Creates:
      - <FileName>.part0001.b64, <FileName>.part0002.b64, ... (or <FileName>.b64 when -MaxPartSizeMB 0)
      - Optionally <FileName>.b64.meta.json when -WriteManifest is specified

.PARAMETER InputFile
    Path to the source file to encode.

.PARAMETER OutputDirectory
    Directory where output files will be written. Defaults to the directory of InputFile.

.PARAMETER OutputPrefix
    filename prefix for output files. Defaults to a random 'data_<8hex>' prefix
    so the original filename is never exposed.

.PARAMETER MaxPartSizeMB
    Maximum size of each output part file in MB. Default is 500 MB.
    Set to 0 to write a single unsplit .dat file. Cannot be combined with -Parts.

.PARAMETER Parts
    Split the output into this many parts regardless of file size (useful for testing or fixed part counts).
    Cannot be combined with -MaxPartSizeMB.

.PARAMETER WriteManifest
    If specified, writes an optional .meta.json manifest file alongside the parts.

.PARAMETER Force
    Overwrite existing output files if they already exist.

.EXAMPLE
    .\encodeFileBase64.ps1 -InputFile "D:\Backups\secret.zip" -OutputDirectory "D:\staged" -MaxPartSizeMB 500

.EXAMPLE
    .\encodeFileBase64.ps1 -InputFile ".\sample.zip" -OutputDirectory ".\staged" -Parts 4 -Force
#>

[CmdletBinding(DefaultParameterSetName = 'BySize')]
param(
    [Parameter(Mandatory = $true, Position = 0)]
    [string]$InputFile,

    [Parameter(Mandatory = $false, Position = 1)]
    [string]$OutputDirectory,

    [Parameter(Mandatory = $false)]
    [string]$OutputPrefix,

    [Parameter(Mandatory = $false, ParameterSetName = 'BySize')]
    [ValidateRange(0, 102400)]
    [int]$MaxPartSizeMB = 500,

    [Parameter(Mandatory = $true, ParameterSetName = 'ByParts')]
    [ValidateRange(1, 10000)]
    [int]$Parts,

    [Parameter(Mandatory = $false)]
    [switch]$WriteManifest,

    [Parameter(Mandatory = $false)]
    [switch]$Force
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if (-not ('FileStreamObfuscator' -as [type])) {
    Add-Type -TypeDefinition @'
using System;

public static class FileStreamObfuscator
{
    public static void Transform(byte[] buffer, int offset, int count, ulong[] state)
    {
        ulong s0 = state[0];
        ulong s1 = state[1];
        ulong key = state[2];
        int keyBytesLeft = (int)state[3];

        int end = offset + count;
        for (int i = offset; i < end; i++)
        {
            if (keyBytesLeft == 0)
            {
                ulong x = s0;
                ulong y = s1;
                s0 = y;
                x ^= x << 23;
                s1 = x ^ y ^ (x >> 17) ^ (y >> 26);
                key = s1 + y;
                keyBytesLeft = 8;
            }
            buffer[i] ^= (byte)key;
            key >>= 8;
            keyBytesLeft--;
        }

        state[0] = s0;
        state[1] = s1;
        state[2] = key;
        state[3] = (ulong)keyBytesLeft;
    }
}
'@ -Language CSharp
}

function Read-ExactChunk {
    param(
        [System.IO.Stream]$Stream,
        [byte[]]$Buffer
    )
    $totalRead = 0
    while ($totalRead -lt $Buffer.Length) {
        $read = $Stream.Read($Buffer, $totalRead, $Buffer.Length - $totalRead)
        if ($read -eq 0) {
            break
        }
        $totalRead += $read
    }
    return $totalRead
}

$resolvedInput = (Resolve-Path -LiteralPath $InputFile).ProviderPath
$inputInfo = Get-Item -LiteralPath $resolvedInput
if ($inputInfo.PSIsContainer) {
    throw "InputFile '$resolvedInput' is a directory. Please specify a file."
}

if ([string]::IsNullOrWhiteSpace($OutputDirectory)) {
    $OutputDirectory = $inputInfo.DirectoryName
}
else {
    if (-not (Test-Path -LiteralPath $OutputDirectory)) {
        New-Item -ItemType Directory -Path $OutputDirectory -Force | Out-Null
    }
    $OutputDirectory = (Resolve-Path -LiteralPath $OutputDirectory).ProviderPath
}

if ([string]::IsNullOrWhiteSpace($OutputPrefix)) {
    $idBytes = New-Object byte[] 4
    [System.Security.Cryptography.RandomNumberGenerator]::Fill($idBytes)
    $OutputPrefix = "data_" + ([System.BitConverter]::ToString($idBytes)).Replace('-', '').ToLowerInvariant()
}

$fileName = $inputInfo.Name
$totalInputBytes = $inputInfo.Length

# Default: 768 KB raw bytes = 3 * 256 * 1024 bytes -> encodes to exactly 1 MB (1,048,576 bytes) of Base64
$defaultRawChunkSize = 3 * 256 * 1024
$rawChunkSize = $defaultRawChunkSize

if ($PSCmdlet.ParameterSetName -eq 'ByParts') {
    if ($Parts -eq 1) {
        $splitEnabled = $false
        $maxPartBytes = 0L
    }
    else {
        $splitEnabled = $true
        [long]$rawPerPart = [long][math]::Ceiling($totalInputBytes / [double]$Parts)
        $rem = $rawPerPart % 3L
        if ($rem -ne 0L) {
            $rawPerPart += (3L - $rem)
        }
        if ($rawPerPart -lt 3L) {
            $rawPerPart = 3L
        }
        $maxPartBytes = ($rawPerPart / 3L) * 4L

        if ($rawPerPart -le $defaultRawChunkSize) {
            $rawChunkSize = [int]$rawPerPart
        }
        else {
            # Use 192 KB raw (256 KB Base64) for finer part-size alignment on multi-MB/GB files
            $rawChunkSize = 3 * 64 * 1024
        }
    }
}
else {
    $splitEnabled = ($MaxPartSizeMB -gt 0)
    [long]$maxPartBytes = [long]$MaxPartSizeMB * 1024L * 1024L
}

$rawBuffer = New-Object byte[] $rawChunkSize
$asciiEncoding = [System.Text.Encoding]::ASCII
$sha256 = [System.Security.Cryptography.SHA256]::Create()

# Generate 24-byte random seed/header (multiple of 3 bytes -> 32 Base64 chars with no '=' padding)
$headerBytes = New-Object byte[] 24
[System.Security.Cryptography.RandomNumberGenerator]::Fill($headerBytes)
[uint64[]]$cipherState = @(
    [System.BitConverter]::ToUInt64($headerBytes, 0),
    [System.BitConverter]::ToUInt64($headerBytes, 8),
    0UL,
    0UL
)
if ($cipherState[0] -eq 0 -and $cipherState[1] -eq 0) {
    $cipherState[0] = 1
}

$partNumber = 1
$currentPartBytes = 0L
$totalB64BytesWritten = 0L
$totalRawBytesRead = 0L
$partFiles = New-Object System.Collections.Generic.List[string]

$inStream = $null
$outStream = $null
$stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
$lastProgressBytes = 0L

function Open-PartStream {
    param([int]$PartIndex)

    if ($splitEnabled) {
        $partName = "{0}_{1:D4}.dat" -f $OutputPrefix, $PartIndex
    }
    else {
        $partName = "{0}.dat" -f $OutputPrefix
    }

    $partPath = Join-Path -Path $OutputDirectory -ChildPath $partName
    if ((Test-Path -LiteralPath $partPath) -and (-not $Force)) {
        throw "Output file '$partPath' already exists. Use -Force to overwrite."
    }

    $partFiles.Add($partName)
    return [System.IO.FileStream]::new(
        $partPath,
        [System.IO.FileMode]::Create,
        [System.IO.FileAccess]::Write,
        [System.IO.FileShare]::None,
        1048576
    )
}

try {
    $inStream = [System.IO.FileStream]::new(
        $resolvedInput,
        [System.IO.FileMode]::Open,
        [System.IO.FileAccess]::Read,
        [System.IO.FileShare]::Read,
        1048576,
        [System.IO.FileOptions]::SequentialScan
    )

    $outStream = Open-PartStream -PartIndex $partNumber

    # Write 24-byte random header (32 Base64 chars) first so no file signature is ever exposed
    $headerB64 = $asciiEncoding.GetBytes([System.Convert]::ToBase64String($headerBytes))
    $outStream.Write($headerB64, 0, $headerB64.Length)
    $currentPartBytes += $headerB64.Length
    $totalB64BytesWritten += $headerB64.Length

    while ($true) {
        $bytesRead = Read-ExactChunk -Stream $inStream -Buffer $rawBuffer
        if ($bytesRead -eq 0) {
            break
        }

        $null = $sha256.TransformBlock($rawBuffer, 0, $bytesRead, $null, 0)
        $totalRawBytesRead += $bytesRead

        # Obscure payload bytes (hides ZIP PK, PDF, EXE, internal filenames, etc.)
        [FileStreamObfuscator]::Transform($rawBuffer, 0, $bytesRead, $cipherState)

        $b64String = [System.Convert]::ToBase64String($rawBuffer, 0, $bytesRead)
        $b64Bytes = $asciiEncoding.GetBytes($b64String)

        $canRotate = ($PSCmdlet.ParameterSetName -ne 'ByParts') -or ($partNumber -lt $Parts)
        if ($splitEnabled -and $canRotate -and ($currentPartBytes -gt 0) -and (($currentPartBytes + $b64Bytes.Length) -gt $maxPartBytes)) {
            $outStream.Flush()
            $outStream.Dispose()
            $outStream = $null

            $partNumber++
            $currentPartBytes = 0L
            $outStream = Open-PartStream -PartIndex $partNumber
        }

        $outStream.Write($b64Bytes, 0, $b64Bytes.Length)
        $currentPartBytes += $b64Bytes.Length
        $totalB64BytesWritten += $b64Bytes.Length

        if (($totalRawBytesRead - $lastProgressBytes) -ge (10 * 1024 * 1024) -or $totalRawBytesRead -eq $totalInputBytes) {
            $lastProgressBytes = $totalRawBytesRead
            $pct = if ($totalInputBytes -gt 0) { [int](($totalRawBytesRead * 100) / $totalInputBytes) } else { 100 }
            $mbRead = [math]::Round($totalRawBytesRead / 1MB, 2)
            $mbTotal = [math]::Round($totalInputBytes / 1MB, 2)
            Write-Progress -Activity "Encoding & obscuring '$OutputPrefix'" -Status "$mbRead MB / $mbTotal MB ($pct%) - Part $partNumber" -PercentComplete $pct
        }
    }

    $null = $sha256.TransformFinalBlock([byte[]]::new(0), 0, 0)
    $sha256Hex = ([System.BitConverter]::ToString($sha256.Hash)).Replace('-', '').ToLowerInvariant()

    if ($null -ne $outStream) {
        $outStream.Flush()
        $outStream.Dispose()
        $outStream = $null
    }

    Write-Progress -Activity "Encoding & obscuring '$OutputPrefix'" -Completed

    $manifestPath = $null
    if ($WriteManifest) {
        $manifestName = "{0}.meta.json" -f $OutputPrefix
        $manifestPath = Join-Path -Path $OutputDirectory -ChildPath $manifestName
        if ((Test-Path -LiteralPath $manifestPath) -and (-not $Force)) {
            throw "Manifest file '$manifestPath' already exists. Use -Force to overwrite."
        }

        $manifest = [ordered]@{
            OutputPrefix = $OutputPrefix
            OriginalFileName = $fileName
            OriginalSizeBytes = $totalInputBytes
            SHA256 = $sha256Hex
            TotalBase64Bytes = $totalB64BytesWritten
            PartCount = $partFiles.Count
            Parts = @($partFiles)
            CreatedUtc = (Get-Date).ToUniversalTime().ToString('o')
        }
        $manifest | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $manifestPath -Encoding UTF8
    }

    $stopwatch.Stop()
    [PSCustomObject]@{
        OutputPrefix = $OutputPrefix
        OutputDirectory = $OutputDirectory
        OriginalSizeBytes = $totalInputBytes
        TotalEncodedBytes = $totalB64BytesWritten
        PartCount = $partFiles.Count
        Parts = @($partFiles)
        ManifestFile = $manifestPath
        SHA256 = $sha256Hex
        ElapsedSeconds = [math]::Round($stopwatch.Elapsed.TotalSeconds, 2)
    }
}
finally {
    if ($null -ne $outStream) { $outStream.Dispose() }
    if ($null -ne $inStream) { $inStream.Dispose() }
    if ($null -ne $sha256) { $sha256.Dispose() }
}
