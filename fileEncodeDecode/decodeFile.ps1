<#
.SYNOPSIS
    Decodes Base64-encoded file(s) (single or multi-part) back into the original binary/text file.

.DESCRIPTION
    Streams one or more Base64 part files through FromBase64Transform + CryptoStream so memory
    usage stays constant (~few MB) even for 5GB+ files.

    Accepts:
      - Any part file such as <FileName>.part0001.b64 (auto-discovers and sorts all <FileName>.part*.b64 files)
      - A single unsplit <FileName>.b64 file
      - A directory containing a single encoded file's .part*.b64 (or .b64) files
      - Optionally a .b64.meta.json manifest file if one was created


.PARAMETER InputPath
    Path to a part file, a single .dat file, a directory containing the parts,
    or an optional .meta.json manifest.

.PARAMETER OutputFile
    Full path for the reconstructed output file.
    If omitted, defaults to <Prefix>_restored.bin (or OriginalFileName when a manifest is used)
    in OutputDirectory (or the input directory).

.PARAMETER OutputDirectory
    Optional directory where the reconstructed file will be saved when OutputFile is not specified.

.PARAMETER SkipHashVerification
    If specified, skips SHA-256 computation/verification.

.PARAMETER Force
    Overwrite OutputFile if it already exists.

.EXAMPLE
    .\decodeFileBase64.ps1 -InputPath "D:\staged\data_a1b2c3d4_0001.dat" -OutputFile "D:\restored\secret.zip"

.EXAMPLE
    .\decodeFileBase64.ps1 -InputPath "D:\staged" -OutputFile "D:\restored\secret.zip" -Force
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true, Position = 0)]
    [string]$InputPath,

    [Parameter(Mandatory = $false, Position = 1)]
    [string]$OutputFile,

    [Parameter(Mandatory = $false)]
    [string]$OutputDirectory,

    [Parameter(Mandatory = $false)]
    [switch]$SkipHashVerification,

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

$resolvedInput = (Resolve-Path -LiteralPath $InputPath).ProviderPath
$inputItem = Get-Item -LiteralPath $resolvedInput

if ($inputItem.PSIsContainer) {
    $partCandidates = @(Get-ChildItem -LiteralPath $resolvedInput -File | Where-Object { $_.Name -match '^(?<prefix>.+)_\d{4,}\.dat$' })
    if ($partCandidates.Count -gt 0) {
        $prefixes = @($partCandidates | ForEach-Object {
            if ($_.Name -match '^(?<prefix>.+)_\d{4,}\.dat$') { $Matches['prefix'] }
        } | Select-Object -Unique)
        if ($prefixes.Count -gt 1) {
            throw "Directory '$resolvedInput' contains parts for multiple prefixes ($($prefixes -join ', ')). Please pass a specific _0001.dat file."
        }
        $firstCandidate = $partCandidates | Sort-Object {
            if ($_.Name -match '_(?<num>\d{4,})\.dat$') { [int]$Matches['num'] } else { 0 }
        } | Select-Object -First 1
        $resolvedInput = $firstCandidate.FullName
        $inputItem = $firstCandidate
    }
    else {
        $singleCandidates = @(Get-ChildItem -LiteralPath $resolvedInput -File | Where-Object { $_.Name -match '\.dat$' })
        if ($singleCandidates.Count -eq 1) {
            $resolvedInput = $singleCandidates[0].FullName
            $inputItem = $singleCandidates[0]
        }
        elseif ($singleCandidates.Count -gt 1) {
            throw "Directory '$resolvedInput' contains multiple .dat files. Please pass a specific .dat file."
        }
        else {
            throw "No .dat files found in directory '$resolvedInput'."
        }
    }
}

$inputDir = $inputItem.DirectoryName
$manifest = $null
$partPaths = New-Object System.Collections.Generic.List[string]
$defaultFileName = $null

if ($inputItem.Name -match '\.meta\.json$') {
    $manifest = Get-Content -LiteralPath $resolvedInput -Raw -Encoding UTF8 | ConvertFrom-Json
    $defaultFileName = $manifest.OriginalFileName
    foreach ($partName in $manifest.Parts) {
        $p = Join-Path -Path $inputDir -ChildPath $partName
        if (-not (Test-Path -LiteralPath $p)) {
            throw "Missing part file listed in manifest: '$p'"
        }
        $partPaths.Add($p)
    }
}
elseif ($inputItem.Name -match '^(?<prefix>.+)_(?<num>\d{4,})\.dat$') {
    $prefix = $Matches['prefix']
    $defaultFileName = "{0}_restored.bin" -f $prefix

    $possibleManifest = Join-Path -Path $inputDir -ChildPath "$prefix.meta.json"
    if (Test-Path -LiteralPath $possibleManifest) {
        $manifest = Get-Content -LiteralPath $possibleManifest -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($manifest.OriginalFileName) {
            $defaultFileName = $manifest.OriginalFileName
        }
    }

    $escapedPrefix = [regex]::Escape($prefix)
    $matchingParts = @(Get-ChildItem -LiteralPath $inputDir -File |
        Where-Object { $_.Name -match "^$escapedPrefix`_(?<num>\d{4,})\.dat$" } |
        Sort-Object {
            if ($_.Name -match '_(?<num>\d{4,})\.dat$') { [int]$Matches['num'] } else { 0 }
        })

    for ($idx = 0; $idx -lt $matchingParts.Count; $idx++) {
        $expectedNum = $idx + 1
        if ($matchingParts[$idx].Name -match '_(?<num>\d{4,})\.dat$') {
            $actualNum = [int]$Matches['num']
            if ($actualNum -ne $expectedNum) {
                throw "Missing part $expectedNum for '$prefix' (found part $actualNum instead of $expectedNum)."
            }
        }
        $partPaths.Add($matchingParts[$idx].FullName)
    }
}
elseif ($inputItem.Name -match '^(?<prefix>.+)\.dat$') {
    $prefix = $Matches['prefix']
    $defaultFileName = "{0}_restored.bin" -f $prefix

    $possibleManifest = Join-Path -Path $inputDir -ChildPath "$prefix.meta.json"
    if (Test-Path -LiteralPath $possibleManifest) {
        $manifest = Get-Content -LiteralPath $possibleManifest -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($manifest.OriginalFileName) {
            $defaultFileName = $manifest.OriginalFileName
        }
    }

    $partPaths.Add($resolvedInput)
}
else {
    throw "Unrecognized input file '$($inputItem.Name)'. Expected *_NNNN.dat, *.dat, or *.meta.json."
}

if ($partPaths.Count -eq 0) {
    throw "No part files found to decode."
}

if ([string]::IsNullOrWhiteSpace($OutputFile)) {
    $targetDir = if ([string]::IsNullOrWhiteSpace($OutputDirectory)) { $inputDir } else { $OutputDirectory }
    if (-not (Test-Path -LiteralPath $targetDir)) {
        New-Item -ItemType Directory -Path $targetDir -Force | Out-Null
    }
    $targetDir = (Resolve-Path -LiteralPath $targetDir).ProviderPath
    $OutputFile = Join-Path -Path $targetDir -ChildPath $defaultFileName
}
else {
    $parentDir = Split-Path -Path $OutputFile -Parent
    if (-not [string]::IsNullOrWhiteSpace($parentDir) -and (-not (Test-Path -LiteralPath $parentDir))) {
        New-Item -ItemType Directory -Path $parentDir -Force | Out-Null
    }
}

if ((Test-Path -LiteralPath $OutputFile) -and (-not $Force)) {
    throw "Output file '$OutputFile' already exists. Use -Force to overwrite."
}

[long]$totalEncodedBytes = 0L
foreach ($p in $partPaths) {
    $totalEncodedBytes += (Get-Item -LiteralPath $p).Length
}

$bufferSize = 1048576 # 1 MB read buffer
$readBuffer = New-Object byte[] $bufferSize
$asciiEncoding = [System.Text.Encoding]::ASCII
$carryOver = ""
$headerBuffer = New-Object byte[] 24
$headerCollected = 0
$headerParsed = $false
[uint64[]]$cipherState = @(0UL, 0UL, 0UL, 0UL)

[long]$bytesProcessed = 0L
[long]$lastProgressBytes = 0L
$outStream = $null
$stopwatch = [System.Diagnostics.Stopwatch]::StartNew()

function Process-DecodedBytes {
    param([byte[]]$Decoded)

    if ($Decoded.Length -eq 0) { return }

    $offset = 0
    if (-not $script:headerParsed) {
        $needed = 24 - $script:headerCollected
        $toCopy = [math]::Min($needed, $Decoded.Length)
        [System.Array]::Copy($Decoded, 0, $script:headerBuffer, $script:headerCollected, $toCopy)
        $script:headerCollected += $toCopy
        $offset += $toCopy

        if ($script:headerCollected -eq 24) {
            $script:cipherState[0] = [System.BitConverter]::ToUInt64($script:headerBuffer, 0)
            $script:cipherState[1] = [System.BitConverter]::ToUInt64($script:headerBuffer, 8)
            if ($script:cipherState[0] -eq 0 -and $script:cipherState[1] -eq 0) {
                $script:cipherState[0] = 1
            }
            $script:headerParsed = $true
        }
    }

    $remaining = $Decoded.Length - $offset
    if ($remaining -gt 0) {
        [FileStreamObfuscator]::Transform($Decoded, $offset, $remaining, $script:cipherState)
        $script:outStream.Write($Decoded, $offset, $remaining)
    }
}

try {
    $outStream = [System.IO.FileStream]::new(
        $OutputFile,
        [System.IO.FileMode]::Create,
        [System.IO.FileAccess]::Write,
        [System.IO.FileShare]::None,
        1048576
    )

    for ($i = 0; $i -lt $partPaths.Count; $i++) {
        $partPath = $partPaths[$i]
        $partStream = $null
        try {
            $partStream = [System.IO.FileStream]::new(
                $partPath,
                [System.IO.FileMode]::Open,
                [System.IO.FileAccess]::Read,
                [System.IO.FileShare]::Read,
                1048576,
                [System.IO.FileOptions]::SequentialScan
            )

            while ($true) {
                $read = $partStream.Read($readBuffer, 0, $readBuffer.Length)
                if ($read -eq 0) {
                    break
                }

                $chunkStr = $carryOver + $asciiEncoding.GetString($readBuffer, 0, $read)
                $chunkStr = $chunkStr -replace '\s+', ''

                $alignedLen = $chunkStr.Length - ($chunkStr.Length % 4)
                if ($alignedLen -gt 0) {
                    $toDecode = $chunkStr.Substring(0, $alignedLen)
                    $carryOver = $chunkStr.Substring($alignedLen)
                    $decodedBytes = [System.Convert]::FromBase64String($toDecode)
                    Process-DecodedBytes -Decoded $decodedBytes
                }
                else {
                    $carryOver = $chunkStr
                }

                $bytesProcessed += $read
                if (($bytesProcessed - $lastProgressBytes) -ge (10 * 1024 * 1024) -or $bytesProcessed -eq $totalEncodedBytes) {
                    $lastProgressBytes = $bytesProcessed
                    $pct = if ($totalEncodedBytes -gt 0) { [int](($bytesProcessed * 100) / $totalEncodedBytes) } else { 100 }
                    $mbDone = [math]::Round($bytesProcessed / 1MB, 2)
                    $mbTotal = [math]::Round($totalEncodedBytes / 1MB, 2)
                    Write-Progress -Activity "Decoding & restoring '$OutputFile'" -Status "$mbDone MB / $mbTotal MB ($pct%) - Part $($i + 1)/$($partPaths.Count)" -PercentComplete $pct
                }
            }
        }
        finally {
            if ($null -ne $partStream) { $partStream.Dispose() }
        }
    }

    if ($carryOver.Length -gt 0) {
        $decodedTail = [System.Convert]::FromBase64String($carryOver)
        Process-DecodedBytes -Decoded $decodedTail
    }

    if (-not $headerParsed) {
        throw "Invalid or truncated encoded stream: missing 24-byte header."
    }

    $outStream.Flush()
    Write-Progress -Activity "Decoding & restoring '$OutputFile'" -Completed
}
finally {
    if ($null -ne $outStream) { $outStream.Dispose() }
}

$outputInfo = Get-Item -LiteralPath $OutputFile
$hashVerified = $null
$actualSha256 = $null

if (-not $SkipHashVerification) {
    $actualSha256 = (Get-FileHash -LiteralPath $OutputFile -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($null -ne $manifest -and $manifest.SHA256) {
        $hashVerified = ($actualSha256 -eq $manifest.SHA256.ToLowerInvariant())
        if (-not $hashVerified) {
            throw "SHA-256 verification FAILED! Expected: $($manifest.SHA256), Actual: $actualSha256"
        }
    }
}

if ($null -ne $manifest -and $null -ne $manifest.OriginalSizeBytes) {
    if ($outputInfo.Length -ne [long]$manifest.OriginalSizeBytes) {
        throw "Size verification FAILED! Expected: $($manifest.OriginalSizeBytes) bytes, Actual: $($outputInfo.Length) bytes"
    }
}

$stopwatch.Stop()
[PSCustomObject]@{
    OutputFile = $outputInfo.FullName
    RestoredSizeBytes = $outputInfo.Length
    PartsProcessed = $partPaths.Count
    SHA256 = $actualSha256
    HashVerified = $hashVerified
    ElapsedSeconds = [math]::Round($stopwatch.Elapsed.TotalSeconds, 2)
}
