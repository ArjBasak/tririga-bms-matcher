<#
.SYNOPSIS
    Fuzzy-matches Tririga assets to BMS assets from a Willow Twin CXO Asset export CSV.

.DESCRIPTION
    Reads a CXO Asset export CSV and matches Tririga-sourced assets (ibm-tririga-source)
    to BMS-sourced assets (graph-source) using multi-pass fuzzy matching:
      Pass 1: Exact normalized match (case-insensitive, dash/space normalization)
      Pass 2: Aggressive match (strip all hyphens, spaces, underscores, dots)
      Pass 3: Reverse match (BMS name -> Tririga suffix)
      Pass 4: Prefix match (BMS name found at start of Tririga suffix with word boundary)

    Outputs two CSV files:
      - Matched pairs (Tririga Name, Tririga ID, BMS Name, BMS ID, Entity Type)
      - Unmatched BMS assets (BMS Name, BMS ID, Entity Type)

.PARAMETER InputFile
    Path to the CXO Asset export CSV file.

.PARAMETER OutputMatched
    Path for the matched pairs CSV output. Default: CXO_CSV_Identities.csv in same directory.

.PARAMETER OutputUnmatched
    Path for the unmatched BMS CSV output. Default: CXO_Unmatched_BMS.csv in same directory.

.PARAMETER BmsIdPrefix
    Optional prefix to prepend to BMS IDs (e.g., "urn:willowinc:twin:id:"). Default: none.

.PARAMETER EntityTypeOverride
    Optional value to override all Entity Type values (e.g., "Thing"). Default: use original BMS model.

.EXAMPLE
    .\Match-TririgaBMS.ps1 -InputFile "CXO_Asset_export.csv" -BmsIdPrefix "urn:willowinc:twin:id:" -EntityTypeOverride "Thing"
#>

param(
    [Parameter(Mandatory = $true)]
    [string]$InputFile,

    [string]$OutputMatched,
    [string]$OutputUnmatched,
    [string]$BmsIdPrefix = "",
    [string]$EntityTypeOverride = ""
)

# Default output paths to same directory as input
if (-not $OutputMatched) {
    $dir = Split-Path $InputFile -Parent
    $OutputMatched = Join-Path $dir "CXO_CSV_Identities.csv"
}
if (-not $OutputUnmatched) {
    $dir = Split-Path $InputFile -Parent
    $OutputUnmatched = Join-Path $dir "CXO_Unmatched_BMS.csv"
}

# --- Normalization functions ---

function Normalize([string]$s) {
    $s = $s.Trim().ToLower()
    # Replace unicode dash variants with standard hyphen
    $s = $s -replace '[‐‑‒–—―−­]', '-'
    $s = $s -replace '-+', '-'
    $s = $s -replace '\s*-\s*', '-'
    $s = $s -replace '\s+', ' '
    return $s
}

function Aggressive([string]$s) {
    return ($s -replace '[-\s_\.]', '').ToLower()
}

# --- Load and partition data ---

Write-Host "Loading CSV: $InputFile"
$csv = Import-Csv -LiteralPath $InputFile
Write-Host "Total rows: $($csv.Count)"

$tririga = $csv | Where-Object { $_.'externalIds.mappingKey' -like '*ibm-tririga-source*' }
$bms = $csv | Where-Object { $_.'externalIds.mappingKey' -like '*graph-source*' }
Write-Host "Tririga assets: $($tririga.Count)"
Write-Host "BMS assets: $($bms.Count)"

# --- Build lookups ---

# BMS lookups by normalized and aggressive name
$bmsNorm = @{}
$bmsAgg = @{}
foreach ($b in $bms) {
    $n = Normalize $b.name
    $a = Aggressive $n
    $bmsNorm[$n] = $b
    if (-not $bmsAgg.ContainsKey($a)) { $bmsAgg[$a] = $b }
}

# BMS list sorted by name length descending (for prefix matching - prefer longest match)
$bmsNameList = @()
foreach ($b in $bms) {
    $bmsNameList += ,@((Normalize $b.name), $b)
}
$bmsNameList = $bmsNameList | Sort-Object { $_.Length } -Descending

# Tririga suffix lookups (the part after " - " in the name)
$tririgaSuffixNorm = @{}
$tririgaSuffixAgg = @{}
foreach ($t in $tririga) {
    $parts = $t.name -split ' - ', 2
    if ($parts.Count -lt 2) { continue }
    $n = Normalize $parts[1].Trim()
    $a = Aggressive $n
    $tririgaSuffixNorm[$n] = $t
    if (-not $tririgaSuffixAgg.ContainsKey($a)) { $tririgaSuffixAgg[$a] = $t }
}

# --- Matching ---

$matchedBmsIds = @{}
$matchedTririgaIds = @{}
$results = @()

# Pass 1: Exact normalized + aggressive match (Tririga -> BMS)
foreach ($t in $tririga) {
    $parts = $t.name -split ' - ', 2
    if ($parts.Count -lt 2) { continue }
    $n = Normalize $parts[1].Trim()
    $a = Aggressive $n
    $matched = $null
    if ($bmsNorm.ContainsKey($n)) { $matched = $bmsNorm[$n] }
    elseif ($bmsAgg.ContainsKey($a)) { $matched = $bmsAgg[$a] }
    if ($matched) {
        $matchedBmsIds[$matched.id] = $true
        $matchedTririgaIds[$t.id] = $true
        $results += [PSCustomObject]@{
            'Tririga Name' = $t.name
            'Tririga ID'   = $t.id
            'BMS Name'     = $matched.name
            'BMS ID'       = $matched.id
            'Entity Type'  = $matched.model
        }
    }
}
Write-Host "Pass 1 (exact/aggressive): $($results.Count) matches"

# Pass 2: Reverse match (BMS -> Tririga suffix)
$pass2 = 0
foreach ($b in $bms) {
    if ($matchedBmsIds.ContainsKey($b.id)) { continue }
    $n = Normalize $b.name
    $a = Aggressive $n
    $matched = $null
    if ($tririgaSuffixNorm.ContainsKey($n)) { $matched = $tririgaSuffixNorm[$n] }
    elseif ($tririgaSuffixAgg.ContainsKey($a)) { $matched = $tririgaSuffixAgg[$a] }
    if ($matched -and -not $matchedTririgaIds.ContainsKey($matched.id)) {
        $matchedBmsIds[$b.id] = $true
        $matchedTririgaIds[$matched.id] = $true
        $pass2++
        $results += [PSCustomObject]@{
            'Tririga Name' = $matched.name
            'Tririga ID'   = $matched.id
            'BMS Name'     = $b.name
            'BMS ID'       = $b.id
            'Entity Type'  = $b.model
        }
    }
}
Write-Host "Pass 2 (reverse): +$pass2 matches"

# Pass 3: Prefix match (BMS name at start of Tririga suffix with word boundary)
$pass3 = 0
$unmatchedTririga = $tririga | Where-Object { -not $matchedTririgaIds.ContainsKey($_.id) }
foreach ($t in $unmatchedTririga) {
    $parts = $t.name -split ' - ', 2
    if ($parts.Count -lt 2) { continue }
    $suffix = Normalize $parts[1].Trim()
    foreach ($pair in $bmsNameList) {
        $bName = $pair[0]
        $bObj = $pair[1]
        if ($matchedBmsIds.ContainsKey($bObj.id)) { continue }
        # Match if suffix starts with BMS name followed by space or end-of-string
        if ($suffix.StartsWith($bName) -and ($suffix.Length -eq $bName.Length -or $suffix[$bName.Length] -eq ' ')) {
            $matchedBmsIds[$bObj.id] = $true
            $matchedTririgaIds[$t.id] = $true
            $pass3++
            $results += [PSCustomObject]@{
                'Tririga Name' = $t.name
                'Tririga ID'   = $t.id
                'BMS Name'     = $bObj.name
                'BMS ID'       = $bObj.id
                'Entity Type'  = $bObj.model
            }
            break
        }
        # Aggressive prefix match with numeric boundary check
        $aSuffix = Aggressive $suffix
        $aBms = Aggressive $bName
        if ($aSuffix.StartsWith($aBms) -and $aSuffix -ne $aBms -and
            ($aSuffix.Length -eq $aBms.Length -or -not ($aSuffix[$aBms.Length] -match '[0-9]'))) {
            $matchedBmsIds[$bObj.id] = $true
            $matchedTririgaIds[$t.id] = $true
            $pass3++
            $results += [PSCustomObject]@{
                'Tririga Name' = $t.name
                'Tririga ID'   = $t.id
                'BMS Name'     = $bObj.name
                'BMS ID'       = $bObj.id
                'Entity Type'  = $bObj.model
            }
            break
        }
    }
}
Write-Host "Pass 3 (prefix): +$pass3 matches"

# --- Apply overrides ---

if ($BmsIdPrefix) {
    foreach ($row in $results) { $row.'BMS ID' = "$BmsIdPrefix$($row.'BMS ID')" }
    Write-Host "Applied BMS ID prefix: $BmsIdPrefix"
}

if ($EntityTypeOverride) {
    foreach ($row in $results) { $row.'Entity Type' = $EntityTypeOverride }
    Write-Host "Applied Entity Type override: $EntityTypeOverride"
}

# --- Output ---

$results | Export-Csv -LiteralPath $OutputMatched -NoTypeInformation -Encoding utf8
Write-Host "`nMatched output: $OutputMatched ($($results.Count) rows)"

$unmatchedBms = $bms | Where-Object { -not $matchedBmsIds.ContainsKey($_.id) }
$unmatchedBms | Select-Object @{N='BMS Name';E={$_.name}}, @{N='BMS ID';E={$_.id}}, @{N='Entity Type';E={$_.model}} |
    Export-Csv -LiteralPath $OutputUnmatched -NoTypeInformation -Encoding utf8
Write-Host "Unmatched BMS output: $OutputUnmatched ($($unmatchedBms.Count) rows)"

Write-Host "`nDone. Total matched: $($results.Count) | Unmatched BMS: $($unmatchedBms.Count)"
