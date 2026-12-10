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
    Path to a .partXXXX.b64 file, a single .b64 file, a directory containing the parts,
    or an optional .b64.meta.json manifest.

.PARAMETER OutputFile
    Optional full path for the reconstructed output file.
    Defaults to the original filename in the input directory (or OutputDirectory if specified).

.PARAMETER OutputDirectory
    Optional directory where the reconstructed file will be saved when OutputFile is not specified.

.PARAMETER SkipHashVerification
    If specified, skips SHA-256 verification even when a manifest is present.

.PARAMETER Force
    Overwrite OutputFile if it already exists.

.EXAMPLE
    .\decodeFileBase64.ps1 -InputPath "D:\Backups\large_vm.iso.part0001.b64"

.EXAMPLE
    .\decodeFileBase64.ps1 -InputPath ".\encoded" -OutputDirectory ".\restored" -Force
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

$resolvedInput = (Resolve-Path -LiteralPath $InputPath).ProviderPath
$inputItem = Get-Item -LiteralPath $resolvedInput

if ($inputItem.PSIsContainer) {
    $partCandidates = @(Get-ChildItem -LiteralPath $resolvedInput -File | Where-Object { $_.Name -match '^(?<base>.+)\.part\d+\.b64$' })
    if ($partCandidates.Count -gt 0) {
        $baseNames = @($partCandidates | ForEach-Object {
            if ($_.Name -match '^(?<base>.+)\.part\d+\.b64$') { $Matches['base'] }
        } | Select-Object -Unique)
        if ($baseNames.Count -gt 1) {
            throw "Directory '$resolvedInput' contains parts for multiple files ($($baseNames -join ', ')). Please pass a specific .part0001.b64 file."
        }
        $firstCandidate = $partCandidates | Sort-Object {
            if ($_.Name -match '\.part(?<num>\d+)\.b64$') { [int]$Matches['num'] } else { 0 }
        } | Select-Object -First 1
        $resolvedInput = $firstCandidate.FullName
        $inputItem = $firstCandidate
    }
    else {
        $singleCandidates = @(Get-ChildItem -LiteralPath $resolvedInput -File | Where-Object { $_.Name -match '\.b64$' })
        if ($singleCandidates.Count -eq 1) {
            $resolvedInput = $singleCandidates[0].FullName
            $inputItem = $singleCandidates[0]
        }
        elseif ($singleCandidates.Count -gt 1) {
            throw "Directory '$resolvedInput' contains multiple .b64 files. Please pass a specific .b64 file."
        }
        else {
            throw "No .partXXXX.b64 or .b64 files found in directory '$resolvedInput'."
        }
    }
}

$inputDir = $inputItem.DirectoryName
$manifest = $null
$partPaths = New-Object System.Collections.Generic.List[string]
$defaultFileName = $null

if ($inputItem.Name -match '\.b64\.meta\.json$') {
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
elseif ($inputItem.Name -match '^(?<base>.+)\.part(?<num>\d+)\.b64$') {
    $baseName = $Matches['base']
    $defaultFileName = $baseName

    # Optional: use companion manifest if present for SHA-256 verification
    $possibleManifest = Join-Path -Path $inputDir -ChildPath "$baseName.b64.meta.json"
    if (Test-Path -LiteralPath $possibleManifest) {
        $manifest = Get-Content -LiteralPath $possibleManifest -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($manifest.OriginalFileName) {
            $defaultFileName = $manifest.OriginalFileName
        }
    }

    $escapedBase = [regex]::Escape($baseName)
    $matchingParts = @(Get-ChildItem -LiteralPath $inputDir -File |
        Where-Object { $_.Name -match "^$escapedBase\.part(?<num>\d+)\.b64$" } |
        Sort-Object {
            if ($_.Name -match '\.part(?<num>\d+)\.b64$') { [int]$Matches['num'] } else { 0 }
        })

    # Verify contiguous part numbering starting at 1 (e.g. part0001..partNNNN)
    for ($idx = 0; $idx -lt $matchingParts.Count; $idx++) {
        $expectedNum = $idx + 1
        if ($matchingParts[$idx].Name -match '\.part(?<num>\d+)\.b64$') {
            $actualNum = [int]$Matches['num']
            if ($actualNum -ne $expectedNum) {
                throw "Missing part $($expectedNum) for '$baseName' (found part $actualNum instead of $expectedNum)."
            }
        }
        $partPaths.Add($matchingParts[$idx].FullName)
    }
}
elseif ($inputItem.Name -match '^(?<base>.+)\.b64$') {
    $baseName = $Matches['base']
    $defaultFileName = $baseName

    $possibleManifest = Join-Path -Path $inputDir -ChildPath "$baseName.b64.meta.json"
    if (Test-Path -LiteralPath $possibleManifest) {
        $manifest = Get-Content -LiteralPath $possibleManifest -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($manifest.OriginalFileName) {
            $defaultFileName = $manifest.OriginalFileName
        }
    }

    $partPaths.Add($resolvedInput)
}
else {
    throw "Unrecognized input file '$($inputItem.Name)'. Expected .b64.meta.json, .partXXXX.b64, or .b64."
}

if ($partPaths.Count -eq 0) {
    throw "No Base64 part files found to decode."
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

[long]$totalB64Bytes = 0L
foreach ($p in $partPaths) {
    $totalB64Bytes += (Get-Item -LiteralPath $p).Length
}

$bufferSize = 1048576 # 1 MB read buffer
$buffer = New-Object byte[] $bufferSize
[long]$bytesProcessed = 0L
[long]$lastProgressBytes = 0L

$outStream = $null
$b64Transform = $null
$cryptoStream = $null
$stopwatch = [System.Diagnostics.Stopwatch]::StartNew()

try {
    $outStream = [System.IO.FileStream]::new(
        $OutputFile,
        [System.IO.FileMode]::Create,
        [System.IO.FileAccess]::Write,
        [System.IO.FileShare]::None,
        1048576
    )

    $b64Transform = [System.Security.Cryptography.FromBase64Transform]::new(
        [System.Security.Cryptography.FromBase64TransformMode]::IgnoreWhiteSpaces
    )

    $cryptoStream = [System.Security.Cryptography.CryptoStream]::new(
        $outStream,
        $b64Transform,
        [System.Security.Cryptography.CryptoStreamMode]::Write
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
                $read = $partStream.Read($buffer, 0, $buffer.Length)
                if ($read -eq 0) {
                    break
                }

                $cryptoStream.Write($buffer, 0, $read)
                $bytesProcessed += $read

                if (($bytesProcessed - $lastProgressBytes) -ge (10 * 1024 * 1024) -or $bytesProcessed -eq $totalB64Bytes) {
                    $lastProgressBytes = $bytesProcessed
                    $pct = if ($totalB64Bytes -gt 0) { [int](($bytesProcessed * 100) / $totalB64Bytes) } else { 100 }
                    $mbDone = [math]::Round($bytesProcessed / 1MB, 2)
                    $mbTotal = [math]::Round($totalB64Bytes / 1MB, 2)
                    Write-Progress -Activity "Decoding Base64 to '$OutputFile'" -Status "$mbDone MB / $mbTotal MB ($pct%) - Part $($i + 1)/$($partPaths.Count)" -PercentComplete $pct
                }
            }
        }
        finally {
            if ($null -ne $partStream) { $partStream.Dispose() }
        }
    }

    $cryptoStream.FlushFinalBlock()
    $outStream.Flush()
    Write-Progress -Activity "Decoding Base64 to '$OutputFile'" -Completed
}
finally {
    if ($null -ne $cryptoStream) { $cryptoStream.Dispose() }
    if ($null -ne $b64Transform) { $b64Transform.Dispose() }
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
