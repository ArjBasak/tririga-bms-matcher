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
      Pass 5: Equipment-code match (Tririga prefix code mapped to BMS abbreviation + flexible number)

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
$bmsAll = $csv | Where-Object { $_.'externalIds.mappingKey' -like '*graph-source*' }

$componentSuffixPattern = '-(SupplyFan|ReturnFan|ExhaustFan|FinalFilter|PreFilter|AirFilter|CoolingCoil|HeatingCoil|ReheatCoil|PreheatCoil|OutsideDamper|OutsideAirDamper|MinOutsideAirDamper|EconomizerDamper|FaceAndBypassDamper|Compressor|Evaporator|Condenser|WaterCooledCondenser|EnergyRecoveryDevice|HVACWaterFiltration|Damper|MinOAD|Filter|Fan|HVACFan|HVACDamper)(-\d+)?$'
$bms = @($bmsAll | Where-Object { $_.name -notmatch $componentSuffixPattern })
$bmsSubCount = $bmsAll.Count - $bms.Count
Write-Host "Tririga assets: $($tririga.Count)"
Write-Host "BMS assets: $($bmsAll.Count) ($bmsSubCount sub-components excluded from matching, $($bms.Count) parent equipment)"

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
            'Tririga Name'    = $t.name
            'Tririga ThingID' = $t.id
            'BMS Name'        = $matched.name
            'BMS ThingID'     = $matched.id
            'Entity Type'     = 'Thing'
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
            'Tririga Name'    = $matched.name
            'Tririga ThingID' = $matched.id
            'BMS Name'        = $b.name
            'BMS ThingID'     = $b.id
            'Entity Type'     = 'Thing'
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
                'Tririga Name'    = $t.name
                'Tririga ThingID' = $t.id
                'BMS Name'        = $bObj.name
                'BMS ThingID'     = $bObj.id
                'Entity Type'     = 'Thing'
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
                'Tririga Name'    = $t.name
                'Tririga ThingID' = $t.id
                'BMS Name'        = $bObj.name
                'BMS ThingID'     = $bObj.id
                'Entity Type'     = 'Thing'
            }
            break
        }
    }
}
Write-Host "Pass 3 (prefix): +$pass3 matches"

# --- Pass 4: Equipment-code matching with building awareness ---
# Matches Tririga prefix codes (SITE-LOC-TYPE-SUB-NUM) to BMS abbreviations,
# scoped by building so equipment in Bldg 01 only matches BMS assets in Bldg 01.

# Mapping from Tririga 3rd-segment codes to possible BMS prefixes.
$equipCodeMap = @{
    'AHU' = @('AHU')
    'FCU' = @('FC','RCU')
    'VAV' = @('VAV','RC','MD','3DP-VAV')
    'CHL' = @('CH')
    'FAN' = @('EF','EX','EXF','EFC','PEF')
    'ACU' = @('CRAC','RCU')
    'HTX' = @('Heat-Exchanger')
    'UPS' = @('UPS','FC-UPS')
    'FEX' = @('EF','EXF','EFC')
    'SWB' = @('SWB','Switchboard')
    'SWG' = @('SWB','Switchboard')
    'TRN' = @('Transformer')
    'AIR' = @('Air-Compressor','CDA')
    'VFD' = @('VFD')
    'GEP' = @('GEN')
}

# PMP subtype -> BMS prefix mapping (uses 4th segment of Tririga name)
$pmpSubtypeMap = @{
    'CDW' = @('CWP')
    'PRI' = @('CHP')
    'SCD' = @('CHP')
    'BPS' = @('CHP','CWP')
}

# Helper: strip leading zeros from a numeric string for flexible comparison
function NormalizeNumber([string]$s) {
    $s = $s.Trim()
    if ($s -match '^\d+$') {
        return [string]([int]$s)
    }
    return $s.ToLower()
}

# --- Build dynamic building map: Tririga building number -> BLDG ID ---
# Scans Tririga assets whose locatedIn starts with "BLDG" to learn the mapping.
$bldgMap = @{}
foreach ($t in $tririga) {
    if ($t.locatedIn -like 'BLDG*') {
        $seg2 = ($t.name -split '-')[1]
        if ($seg2.Length -ge 2) {
            $bldgNum = $seg2.Substring(0, 2)
            if (-not $bldgMap.ContainsKey($bldgNum)) {
                $bldgMap[$bldgNum] = $t.locatedIn
            }
        }
    }
}
Write-Host "Building map: $($bldgMap.Count) buildings detected"
foreach ($entry in $bldgMap.GetEnumerator() | Sort-Object Name) {
    Write-Host "  Bldg $($entry.Key) -> $($entry.Value)"
}

# --- Build BMS lookup scoped by building ---
# Key = "BLDGID|prefix-num" for building-scoped lookups
# Also keep a global fallback key "GLOBAL|prefix-num" for assets without building match
$bmsCodeLookup = @{}
foreach ($b in $bms) {
    $bName = $b.name
    if ($bName -match '^(.+?)-(\d+)') {
        $prefix = $matches[1]
        $num = NormalizeNumber $matches[2]
        $codeKey = "$($prefix.ToLower())-$num"

        # Building-scoped key
        $bldgId = $b.locatedIn
        $scopedKey = "$bldgId|$codeKey"
        if (-not $bmsCodeLookup.ContainsKey($scopedKey)) {
            $bmsCodeLookup[$scopedKey] = @()
        }
        $bmsCodeLookup[$scopedKey] += $b

        # Global fallback key
        $globalKey = "GLOBAL|$codeKey"
        if (-not $bmsCodeLookup.ContainsKey($globalKey)) {
            $bmsCodeLookup[$globalKey] = @()
        }
        $bmsCodeLookup[$globalKey] += $b
    }
}

$pass4 = 0
$pass4Fallback = 0
$unmatchedTririga4 = $tririga | Where-Object { -not $matchedTririgaIds.ContainsKey($_.id) }

foreach ($t in $unmatchedTririga4) {
    $nameParts = $t.name -split ' - ', 2
    $prefix = $nameParts[0]
    $segments = $prefix -split '-'

    # Need at least 5 segments: SITE-LOC-TYPE-SUB-NUM (e.g. AGD-02L1-FCU-WAT-004)
    if ($segments.Count -lt 5) { continue }

    $triType = $segments[2].ToUpper()   # e.g. FCU, AHU, PMP
    $triSub  = $segments[3].ToUpper()   # e.g. WAT, CDW, AIR
    $triNum  = $segments[4]             # e.g. 004, 1047

    $triNumNorm = NormalizeNumber $triNum

    # Extract building number from Tririga name (first 2 chars of segment 2)
    $triBldgNum = $segments[1].Substring(0, 2)
    $triBldgId = $null
    if ($bldgMap.ContainsKey($triBldgNum)) {
        $triBldgId = $bldgMap[$triBldgNum]
    }

    # Determine which BMS prefixes to try
    $bmsPrefixes = @()
    if ($triType -eq 'PMP' -and $pmpSubtypeMap.ContainsKey($triSub)) {
        $bmsPrefixes = $pmpSubtypeMap[$triSub]
    }
    elseif ($equipCodeMap.ContainsKey($triType)) {
        $bmsPrefixes = $equipCodeMap[$triType]
    }

    if ($bmsPrefixes.Count -eq 0) { continue }

    # Try building-scoped match first, then fall back to global
    $matched = $null
    $usedFallback = $false

    foreach ($scope in @('building', 'global')) {
        foreach ($bmsPrefix in $bmsPrefixes) {
            $codeKey = "$($bmsPrefix.ToLower())-$triNumNorm"

            if ($scope -eq 'building' -and $triBldgId) {
                $lookupKey = "$triBldgId|$codeKey"
            }
            elseif ($scope -eq 'global') {
                $lookupKey = "GLOBAL|$codeKey"
                $usedFallback = $true
            }
            else { continue }

            if ($bmsCodeLookup.ContainsKey($lookupKey)) {
                foreach ($candidate in $bmsCodeLookup[$lookupKey]) {
                    if (-not $matchedBmsIds.ContainsKey($candidate.id)) {
                        $matched = $candidate
                        break
                    }
                }
                if ($matched) { break }
            }
        }
        if ($matched) { break }
    }

    if ($matched) {
        $matchedBmsIds[$matched.id] = $true
        $matchedTririgaIds[$t.id] = $true
        $pass4++
        if ($usedFallback) { $pass4Fallback++ }
        $results += [PSCustomObject]@{
            'Tririga Name'    = $t.name
            'Tririga ThingID' = $t.id
            'BMS Name'        = $matched.name
            'BMS ThingID'     = $matched.id
            'Entity Type'     = 'Thing'
        }
    }
}
Write-Host "Pass 4 (equipment-code): +$pass4 matches ($($pass4 - $pass4Fallback) building-scoped, $pass4Fallback global fallback)"

# --- Pass 5: Reverse prefix + embedded code matching ---
# Catches cases where:
#   a) Tririga suffix is a prefix of BMS name (e.g. "AHU 1" -> "AHU-1 Quads C & G")
#   b) Tririga suffix code is embedded in BMS name (e.g. "1CL007" -> "EDC CRAH 1CL-007")
#   c) Tririga suffix with site code stripped matches BMS (e.g. "FCU-1 CXO03" -> "FCU-1")

$pass5 = 0
$unmatchedTririga5 = $tririga | Where-Object { -not $matchedTririgaIds.ContainsKey($_.id) }

# Pre-build BMS aggressive lookup list for embedded matching
$bmsAggList = @()
foreach ($b in $bms) {
    if ($matchedBmsIds.ContainsKey($b.id)) { continue }
    $bmsAggList += ,@((Aggressive (Normalize $b.name)), (Normalize $b.name), $b)
}

foreach ($t in $unmatchedTririga5) {
    $parts = $t.name -split ' - ', 2
    if ($parts.Count -lt 2) { continue }
    $suffix = $parts[1].Trim()
    $suffNorm = Normalize $suffix
    $suffAgg = Aggressive $suffNorm

    if ($suffAgg.Length -lt 3) { continue }

    $matched = $null

    # 5a: Tririga suffix is a prefix of BMS name (normalized)
    foreach ($pair in $bmsNameList) {
        $bName = $pair[0]
        $bObj = $pair[1]
        if ($matchedBmsIds.ContainsKey($bObj.id)) { continue }
        if ($bName.StartsWith($suffNorm) -and $bName.Length -gt $suffNorm.Length -and
            ($bName[$suffNorm.Length] -eq ' ' -or $bName[$suffNorm.Length] -eq '-')) {
            $matched = $bObj
            break
        }
    }

    # 5b: Aggressive reverse prefix (e.g. "ahu1" is prefix of "ahu1quadscg")
    if (-not $matched -and $suffAgg.Length -ge 4) {
        foreach ($entry in $bmsAggList) {
            $bAgg = $entry[0]; $bNorm = $entry[1]; $bObj = $entry[2]
            if ($matchedBmsIds.ContainsKey($bObj.id)) { continue }
            if ($bAgg.StartsWith($suffAgg) -and $bAgg.Length -gt $suffAgg.Length -and
                -not ($bAgg[$suffAgg.Length] -match '[0-9]')) {
                $matched = $bObj
                break
            }
        }
    }

    # 5c: Tririga suffix code embedded in BMS name (min 5 chars to avoid false positives)
    if (-not $matched -and $suffAgg.Length -ge 5) {
        foreach ($entry in $bmsAggList) {
            $bAgg = $entry[0]; $bNorm = $entry[1]; $bObj = $entry[2]
            if ($matchedBmsIds.ContainsKey($bObj.id)) { continue }
            # Only match parent-level BMS assets (not sub-components) for embedded codes
            if ($bNorm -match '-(fan|filter|damper|coil|valve|humidifier|compressor|sensor)') { continue }
            if ($bAgg.Contains($suffAgg)) {
                $matched = $bObj
                break
            }
        }
    }

    # 5d: Strip site code from Tririga suffix and retry (e.g. "FCU-1 CXO03" -> "FCU-1")
    if (-not $matched) {
        $siteCode = ($t.name -split '-')[0]
        $stripped = $suffix -replace "\s+$siteCode\d*\s*$", ''
        if ($stripped -ne $suffix -and $stripped.Length -ge 3) {
            $strippedNorm = Normalize $stripped
            $strippedAgg = Aggressive $strippedNorm
            foreach ($pair in $bmsNameList) {
                $bName = $pair[0]; $bObj = $pair[1]
                if ($matchedBmsIds.ContainsKey($bObj.id)) { continue }
                if ($bName -eq $strippedNorm -or (Aggressive $bName) -eq $strippedAgg) {
                    $matched = $bObj
                    break
                }
                if ($bName.StartsWith($strippedNorm) -and $bName.Length -gt $strippedNorm.Length -and
                    ($bName[$strippedNorm.Length] -eq ' ' -or $bName[$strippedNorm.Length] -eq '-')) {
                    $matched = $bObj
                    break
                }
            }
        }
    }

    if ($matched) {
        $matchedBmsIds[$matched.id] = $true
        $matchedTririgaIds[$t.id] = $true
        $pass5++
        $results += [PSCustomObject]@{
            'Tririga Name'    = $t.name
            'Tririga ThingID' = $t.id
            'BMS Name'        = $matched.name
            'BMS ThingID'     = $matched.id
            'Entity Type'     = 'Thing'
        }
    }
}
Write-Host "Pass 5 (reverse-prefix/embedded): +$pass5 matches"

# --- Apply overrides ---

$bmsUrnPrefix = "urn:willowinc:twin:id:"
$tririgaUrnPrefix = "urn:tririga:asset:id:"
foreach ($row in $results) {
    $row.'BMS ThingID' = "$bmsUrnPrefix$($row.'BMS ThingID')"
    $row.'Tririga ThingID' = "$tririgaUrnPrefix$($row.'Tririga ThingID')"
}
Write-Host "Applied URN prefixes to ThingIDs"

if ($EntityTypeOverride) {
    foreach ($row in $results) { $row.'Entity Type' = $EntityTypeOverride }
    Write-Host "Applied Entity Type override: $EntityTypeOverride"
}

# --- Output ---

$results | Export-Csv -LiteralPath $OutputMatched -NoTypeInformation -Encoding utf8
Write-Host "`nMatched output: $OutputMatched ($($results.Count) rows)"

$unmatchedBms = $bms | Where-Object { -not $matchedBmsIds.ContainsKey($_.id) }

$subComponentModels = @(
    'HVACFan','SupplyFan','ReturnFan',
    'AirFilter','FinalFilter','PreFilter',
    'CoolingCoil','HeatingCoil','ReheatCoil','PreheatCoil',
    'HVACDamper','OutsideAirDamper','MinOutsideAirDamper','EconomizerDamper','FaceAndBypassDamper',
    'Compressor','Evaporator','Condenser','WaterCooledCondenser',
    'Humidifier','EnergyRecoveryDevice','HVACWaterFiltration',
    'TemperatureSensorEquipment','PressureSensorEquipment','LeakDetectorEquipment',
    'BACnetController','ElectricalMeter'
)
$subSet = @{}
foreach ($s in $subComponentModels) { $subSet[$s] = $true }

$unmatchedParents = $unmatchedBms | Where-Object {
    $mdl = $_.model -replace 'dtmi:com:willowinc:','' -replace ';1',''
    -not $subSet.ContainsKey($mdl)
}
$unmatchedSubs = $unmatchedBms.Count - $unmatchedParents.Count

$unmatchedParents | Select-Object @{N='BMS Name';E={$_.name}}, @{N='BMS ThingID';E={"urn:willowinc:twin:id:$($_.id)"}}, @{N='Entity Type';E={$_.model}} |
    Export-Csv -LiteralPath $OutputUnmatched -NoTypeInformation -Encoding utf8
Write-Host "Unmatched BMS output: $OutputUnmatched ($($unmatchedParents.Count) parent equipment, $unmatchedSubs sub-components filtered)"

Write-Host "`nDone. Total matched: $($results.Count) | Unmatched BMS (parent only): $($unmatchedParents.Count) | Sub-components filtered: $unmatchedSubs"
