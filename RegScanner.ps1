<#
.SYNOPSIS
    Registry Scanner voor Azure Virtual Desktop Golden Images
.DESCRIPTION
    Dit script scant de Windows registry op een golden image en genereert
    een visueel HTML-rapport. Het kan:
    - Een baseline exporteren van de huidige registry (op de oude image)
    - De huidige registry vergelijken met een opgeslagen baseline
    - Verschillen markeren in groen in een overzichtelijk HTML-rapport
    - Automatisch detecteren of het Windows 11 Enterprise of Multi-session betreft
.NOTES
    Auteur  : Reg-Scanner Project
    Versie  : 1.0.0
    Datum   : 2026-03-01
    Vereist : PowerShell 5.1+ (standaard op Windows 11)
    Rechten : Uitvoeren als Administrator aanbevolen voor volledige registry-toegang
#>

#Requires -Version 5.1

param(
    [Parameter(Position = 0)]
    [ValidateSet("Baseline", "Compare", "Interactive")]
    [string]$Mode = "Interactive",

    [Parameter()]
    [string]$BaselinePath,

    [Parameter()]
    [string]$ConfigPath,

    [Parameter()]
    [string]$OutputFolder,

    [Parameter()]
    [ValidateSet("Enterprise", "MultiSession", "Auto")]
    [string]$Edition = "Auto",

    [Parameter()]
    [int]$MaxDepth = 0
)

# ============================================================================
# GLOBALE VARIABELEN
# ============================================================================
$Script:ScriptVersion = "1.0.0"
$Script:ScriptRoot = $PSScriptRoot
if (-not $Script:ScriptRoot) { $Script:ScriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Path }
if (-not $Script:ScriptRoot) { $Script:ScriptRoot = Get-Location }

$Script:DefaultConfigPath = Join-Path $Script:ScriptRoot "Config.json"
$Script:DefaultOutputFolder = Join-Path $Script:ScriptRoot "Output"
$Script:DetectedEdition = $null
$Script:ScanTimestamp = Get-Date -Format "yyyy-MM-dd_HH-mm-ss"

# ============================================================================
# FUNCTIES - OS DETECTIE
# ============================================================================
function Get-WindowsEditionInfo {
    <#
    .SYNOPSIS
        Detecteert de Windows 11 editie en of het multi-session betreft
    #>
    [CmdletBinding()]
    param()

    $ntCurrentVersion = "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion"

    try {
        $regData = Get-ItemProperty -Path $ntCurrentVersion -ErrorAction Stop
        $editionId = $regData.EditionID
        $productName = $regData.ProductName
        $displayVersion = $regData.DisplayVersion
        $currentBuild = $regData.CurrentBuildNumber
        $ubr = $regData.UBR

        # Detecteer multi-session
        $isMultiSession = $false
        if ($productName -match "Multi-Session" -or $editionId -match "ServerRdsh" -or $editionId -match "EnterpriseMulti") {
            $isMultiSession = $true
        }

        # Controleer ook via Terminal Services
        $tsPath = "HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server"
        if (Test-Path $tsPath) {
            $tsData = Get-ItemProperty -Path $tsPath -ErrorAction SilentlyContinue
            if ($tsData.TSAppCompat -eq 1) {
                $isMultiSession = $true
            }
        }

        $editionType = if ($isMultiSession) { "MultiSession" } else { "Enterprise" }

        return [PSCustomObject]@{
            EditionID      = $editionId
            ProductName    = $productName
            DisplayVersion = $displayVersion
            CurrentBuild   = $currentBuild
            UBR            = $ubr
            FullBuild      = "$currentBuild.$ubr"
            IsMultiSession = $isMultiSession
            EditionType    = $editionType
        }
    }
    catch {
        Write-Warning "Kon Windows editie niet detecteren: $_"
        return [PSCustomObject]@{
            EditionID      = "Onbekend"
            ProductName    = "Onbekend"
            DisplayVersion = "Onbekend"
            CurrentBuild   = "Onbekend"
            UBR            = "Onbekend"
            FullBuild      = "Onbekend"
            IsMultiSession = $false
            EditionType    = "Enterprise"
        }
    }
}

# ============================================================================
# FUNCTIES - CONFIGURATIE
# ============================================================================
function Get-ScanConfiguration {
    <#
    .SYNOPSIS
        Laadt de configuratie uit Config.json
    #>
    [CmdletBinding()]
    param(
        [string]$Path
    )

    if (-not $Path) { $Path = $Script:DefaultConfigPath }

    if (-not (Test-Path $Path)) {
        Write-Warning "Configuratiebestand niet gevonden: $Path"
        Write-Host "Standaard registry-paden worden gebruikt." -ForegroundColor Yellow
        return Get-DefaultConfiguration
    }

    try {
        $config = Get-Content -Path $Path -Raw | ConvertFrom-Json
        Write-Host "Configuratie geladen: $Path" -ForegroundColor Green
        return $config
    }
    catch {
        Write-Warning "Fout bij laden configuratie: $_"
        return Get-DefaultConfiguration
    }
}

function Get-DefaultConfiguration {
    <#
    .SYNOPSIS
        Retourneert een standaardconfiguratie als Config.json ontbreekt
    #>
    return [PSCustomObject]@{
        RegistryPaths = @(
            [PSCustomObject]@{ Path = "HKLM:\SOFTWARE\Policies"; Description = "Group Policy instellingen"; Category = "Policies" }
            [PSCustomObject]@{ Path = "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion"; Description = "Windows versie en configuratie"; Category = "OS Configuration" }
            [PSCustomObject]@{ Path = "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall"; Description = "Geïnstalleerde software (64-bit)"; Category = "Installed Software" }
            [PSCustomObject]@{ Path = "HKLM:\SYSTEM\CurrentControlSet\Services"; Description = "Systeemservices"; Category = "Services" }
            [PSCustomObject]@{ Path = "HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server"; Description = "Terminal Server configuratie"; Category = "AVD Specific" }
            [PSCustomObject]@{ Path = "HKLM:\SOFTWARE\FSLogix"; Description = "FSLogix configuratie"; Category = "AVD Specific" }
        )
        MaxDepth         = 5
        ExcludePatterns  = @()
        DefaultOutputFolder = ".\Output"
    }
}

# ============================================================================
# FUNCTIES - REGISTRY SCANNING
# ============================================================================
function Get-RegistryTree {
    <#
    .SYNOPSIS
        Scant een registry-pad recursief en retourneert een gestructureerd object
    #>
    [CmdletBinding()]
    param(
        [string]$Path,
        [int]$MaxDepth = 5,
        [int]$CurrentDepth = 0,
        [string[]]$ExcludePatterns = @()
    )

    if ($CurrentDepth -ge $MaxDepth) { return $null }

    $node = [PSCustomObject]@{
        Path       = $Path
        Name       = Split-Path $Path -Leaf
        Values     = @()
        Children   = @()
        Depth      = $CurrentDepth
    }

    # Controleer exclude patterns
    foreach ($pattern in $ExcludePatterns) {
        if ($Path -match $pattern) {
            return $null
        }
    }

    try {
        # Lees waarden van de huidige key
        if (Test-Path $Path) {
            $item = Get-Item -Path $Path -ErrorAction SilentlyContinue
            if ($item) {
                foreach ($valueName in $item.GetValueNames()) {
                    try {
                        $valueData = $item.GetValue($valueName)
                        $valueKind = $item.GetValueKind($valueName)

                        # Converteer binaire data naar leesbaar formaat
                        $displayData = $valueData
                        if ($valueKind -eq [Microsoft.Win32.RegistryValueKind]::Binary -and $valueData -is [byte[]]) {
                            $displayData = ($valueData | ForEach-Object { $_.ToString("X2") }) -join " "
                            if ($displayData.Length -gt 200) {
                                $displayData = $displayData.Substring(0, 200) + "..."
                            }
                        }
                        elseif ($valueData -is [string[]]) {
                            $displayData = $valueData -join "; "
                        }
                        elseif ($null -eq $valueData) {
                            $displayData = "(leeg)"
                        }

                        $node.Values += [PSCustomObject]@{
                            Name      = if ([string]::IsNullOrEmpty($valueName)) { "(Default)" } else { $valueName }
                            Data      = [string]$displayData
                            Type      = $valueKind.ToString()
                            RawData   = $valueData
                        }
                    }
                    catch {
                        # Waarde kon niet gelezen worden - sla over
                    }
                }
            }

            # Lees subkeys
            $subKeys = Get-ChildItem -Path $Path -ErrorAction SilentlyContinue
            if ($subKeys) {
                foreach ($subKey in $subKeys) {
                    $childNode = Get-RegistryTree -Path $subKey.PSPath -MaxDepth $MaxDepth -CurrentDepth ($CurrentDepth + 1) -ExcludePatterns $ExcludePatterns
                    if ($childNode) {
                        $node.Children += $childNode
                    }
                }
            }
        }
    }
    catch {
        Write-Verbose "Kan registry-pad niet lezen: $Path - $_"
    }

    return $node
}

function Export-RegistryBaseline {
    <#
    .SYNOPSIS
        Exporteert de huidige registry-status als baseline JSON-bestand
    #>
    [CmdletBinding()]
    param(
        [PSCustomObject]$Config,
        [string]$OutputPath,
        [PSCustomObject]$EditionInfo,
        [int]$OverrideMaxDepth = 0
    )

    $maxDepth = if ($OverrideMaxDepth -gt 0) { $OverrideMaxDepth } else { $Config.MaxDepth }
    $excludePatterns = @()
    if ($Config.ExcludePatterns) { $excludePatterns = $Config.ExcludePatterns }

    $totalPaths = $Config.RegistryPaths.Count
    $currentPath = 0

    $baseline = [PSCustomObject]@{
        MetaData = [PSCustomObject]@{
            ExportDate     = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
            ComputerName   = $env:COMPUTERNAME
            EditionInfo    = $EditionInfo
            ScriptVersion  = $Script:ScriptVersion
            MaxDepth       = $maxDepth
            TotalKeys      = 0
            TotalValues    = 0
        }
        RegistryData = @()
    }

    $totalKeys = 0
    $totalValues = 0

    foreach ($regPath in $Config.RegistryPaths) {
        $currentPath++
        $percentComplete = [math]::Round(($currentPath / $totalPaths) * 100)
        Write-Progress -Activity "Registry Baseline Export" -Status "Scanning: $($regPath.Path)" -PercentComplete $percentComplete

        Write-Host "  [$currentPath/$totalPaths] Scanning: $($regPath.Description)..." -ForegroundColor Cyan -NoNewline

        if (Test-Path $regPath.Path) {
            $tree = Get-RegistryTree -Path $regPath.Path -MaxDepth $maxDepth -ExcludePatterns $excludePatterns
            if ($tree) {
                $keyCount = Get-TreeNodeCount -Node $tree -CountType "Keys"
                $valueCount = Get-TreeNodeCount -Node $tree -CountType "Values"
                $totalKeys += $keyCount
                $totalValues += $valueCount

                $baseline.RegistryData += [PSCustomObject]@{
                    Category    = $regPath.Category
                    Description = $regPath.Description
                    RootPath    = $regPath.Path
                    Tree        = $tree
                    KeyCount    = $keyCount
                    ValueCount  = $valueCount
                }
                Write-Host " OK ($keyCount keys, $valueCount values)" -ForegroundColor Green
            }
            else {
                Write-Host " Leeg" -ForegroundColor Yellow
            }
        }
        else {
            Write-Host " Niet gevonden (overgeslagen)" -ForegroundColor DarkYellow
            $baseline.RegistryData += [PSCustomObject]@{
                Category    = $regPath.Category
                Description = $regPath.Description
                RootPath    = $regPath.Path
                Tree        = $null
                KeyCount    = 0
                ValueCount  = 0
                NotFound    = $true
            }
        }
    }

    Write-Progress -Activity "Registry Baseline Export" -Completed

    $baseline.MetaData.TotalKeys = $totalKeys
    $baseline.MetaData.TotalValues = $totalValues

    # Sla op als JSON
    $jsonContent = $baseline | ConvertTo-Json -Depth 20 -Compress:$false
    $jsonContent | Out-File -FilePath $OutputPath -Encoding UTF8 -Force

    Write-Host ""
    Write-Host "Baseline export voltooid!" -ForegroundColor Green
    Write-Host "  Totaal keys:   $totalKeys" -ForegroundColor White
    Write-Host "  Totaal values: $totalValues" -ForegroundColor White
    Write-Host "  Opgeslagen:    $OutputPath" -ForegroundColor White

    return $baseline
}

function Get-TreeNodeCount {
    <#
    .SYNOPSIS
        Telt het aantal nodes of values in een registry tree
    #>
    param(
        [PSCustomObject]$Node,
        [ValidateSet("Keys", "Values")]
        [string]$CountType = "Keys"
    )

    if (-not $Node) { return 0 }

    $count = 0
    if ($CountType -eq "Keys") {
        $count = 1
    }
    else {
        $count = $Node.Values.Count
    }

    foreach ($child in $Node.Children) {
        $count += Get-TreeNodeCount -Node $child -CountType $CountType
    }

    return $count
}

# ============================================================================
# FUNCTIES - VERGELIJKING
# ============================================================================
function Compare-RegistryBaselines {
    <#
    .SYNOPSIS
        Vergelijkt de huidige registry met een opgeslagen baseline
    #>
    [CmdletBinding()]
    param(
        [PSCustomObject]$Baseline,
        [PSCustomObject]$Current
    )

    $results = @()

    foreach ($baselineEntry in $Baseline.RegistryData) {
        $currentEntry = $Current.RegistryData | Where-Object { $_.RootPath -eq $baselineEntry.RootPath }

        $comparisonResult = [PSCustomObject]@{
            Category    = $baselineEntry.Category
            Description = $baselineEntry.Description
            RootPath    = $baselineEntry.RootPath
            Differences = @()
            Summary     = [PSCustomObject]@{
                Added    = 0
                Removed  = 0
                Modified = 0
                Unchanged = 0
            }
        }

        if ($baselineEntry.NotFound -and (-not $currentEntry -or $currentEntry.NotFound)) {
            # Beide niet gevonden - geen verschil
            $results += $comparisonResult
            continue
        }

        if ($baselineEntry.NotFound -and $currentEntry -and -not $currentEntry.NotFound) {
            # Pad bestaat nu wel maar niet in baseline (alles is nieuw)
            $flatCurrent = Get-FlattenedRegistry -Node $currentEntry.Tree
            foreach ($item in $flatCurrent) {
                $comparisonResult.Differences += [PSCustomObject]@{
                    Type      = "Added"
                    Path      = $item.Path
                    ValueName = $item.Name
                    NewValue  = $item.Data
                    NewType   = $item.Type
                    OldValue  = $null
                    OldType   = $null
                }
                $comparisonResult.Summary.Added++
            }
            $results += $comparisonResult
            continue
        }

        if (-not $baselineEntry.NotFound -and ($null -eq $currentEntry -or $currentEntry.NotFound)) {
            # Pad bestaat niet meer (alles is verwijderd)
            $flatBaseline = Get-FlattenedRegistry -Node $baselineEntry.Tree
            foreach ($item in $flatBaseline) {
                $comparisonResult.Differences += [PSCustomObject]@{
                    Type      = "Removed"
                    Path      = $item.Path
                    ValueName = $item.Name
                    OldValue  = $item.Data
                    OldType   = $item.Type
                    NewValue  = $null
                    NewType   = $null
                }
                $comparisonResult.Summary.Removed++
            }
            $results += $comparisonResult
            continue
        }

        # Beide bestaan - vergelijk details
        $flatBaseline = Get-FlattenedRegistry -Node $baselineEntry.Tree
        $flatCurrent = Get-FlattenedRegistry -Node $currentEntry.Tree

        # Maak lookup hashtables
        $baselineLookup = @{}
        foreach ($item in $flatBaseline) {
            $key = "$($item.Path)|$($item.Name)"
            $baselineLookup[$key] = $item
        }

        $currentLookup = @{}
        foreach ($item in $flatCurrent) {
            $key = "$($item.Path)|$($item.Name)"
            $currentLookup[$key] = $item
        }

        # Vind toegevoegde en gewijzigde items
        foreach ($key in $currentLookup.Keys) {
            if ($baselineLookup.ContainsKey($key)) {
                $baseItem = $baselineLookup[$key]
                $currItem = $currentLookup[$key]
                if ($baseItem.Data -ne $currItem.Data -or $baseItem.Type -ne $currItem.Type) {
                    $comparisonResult.Differences += [PSCustomObject]@{
                        Type      = "Modified"
                        Path      = $currItem.Path
                        ValueName = $currItem.Name
                        OldValue  = $baseItem.Data
                        OldType   = $baseItem.Type
                        NewValue  = $currItem.Data
                        NewType   = $currItem.Type
                    }
                    $comparisonResult.Summary.Modified++
                }
                else {
                    $comparisonResult.Summary.Unchanged++
                }
            }
            else {
                $currItem = $currentLookup[$key]
                $comparisonResult.Differences += [PSCustomObject]@{
                    Type      = "Added"
                    Path      = $currItem.Path
                    ValueName = $currItem.Name
                    NewValue  = $currItem.Data
                    NewType   = $currItem.Type
                    OldValue  = $null
                    OldType   = $null
                }
                $comparisonResult.Summary.Added++
            }
        }

        # Vind verwijderde items
        foreach ($key in $baselineLookup.Keys) {
            if (-not $currentLookup.ContainsKey($key)) {
                $baseItem = $baselineLookup[$key]
                $comparisonResult.Differences += [PSCustomObject]@{
                    Type      = "Removed"
                    Path      = $baseItem.Path
                    ValueName = $baseItem.Name
                    OldValue  = $baseItem.Data
                    OldType   = $baseItem.Type
                    NewValue  = $null
                    NewType   = $null
                }
                $comparisonResult.Summary.Removed++
            }
        }

        $results += $comparisonResult
    }

    # Controleer of er nieuwe registry-paden zijn in current die niet in baseline zitten
    foreach ($currentEntry in $Current.RegistryData) {
        $exists = $Baseline.RegistryData | Where-Object { $_.RootPath -eq $currentEntry.RootPath }
        if (-not $exists -and -not $currentEntry.NotFound) {
            $comparisonResult = [PSCustomObject]@{
                Category    = $currentEntry.Category
                Description = $currentEntry.Description
                RootPath    = $currentEntry.RootPath
                Differences = @()
                Summary     = [PSCustomObject]@{
                    Added     = 0
                    Removed   = 0
                    Modified  = 0
                    Unchanged = 0
                }
            }
            $flatCurrent = Get-FlattenedRegistry -Node $currentEntry.Tree
            foreach ($item in $flatCurrent) {
                $comparisonResult.Differences += [PSCustomObject]@{
                    Type      = "Added"
                    Path      = $item.Path
                    ValueName = $item.Name
                    NewValue  = $item.Data
                    NewType   = $item.Type
                    OldValue  = $null
                    OldType   = $null
                }
                $comparisonResult.Summary.Added++
            }
            $results += $comparisonResult
        }
    }

    return $results
}

function Get-FlattenedRegistry {
    <#
    .SYNOPSIS
        Maakt een platte lijst van alle registry waarden in een tree
    #>
    param(
        [PSCustomObject]$Node
    )

    $flat = @()
    if (-not $Node) { return $flat }

    foreach ($value in $Node.Values) {
        $flat += [PSCustomObject]@{
            Path = $Node.Path
            Name = $value.Name
            Data = $value.Data
            Type = $value.Type
        }
    }

    foreach ($child in $Node.Children) {
        $flat += Get-FlattenedRegistry -Node $child
    }

    return $flat
}

# ============================================================================
# FUNCTIES - HTML RAPPORT
# ============================================================================
function New-HtmlReport {
    <#
    .SYNOPSIS
        Genereert een visueel HTML-rapport
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$ReportType, # "Baseline" of "Comparison"

        [PSCustomObject]$EditionInfo,
        [PSCustomObject]$BaselineData,
        [PSCustomObject]$CurrentData,
        [array]$ComparisonResults,
        [string]$OutputPath
    )

    $htmlContent = Get-HtmlHeader -EditionInfo $EditionInfo -ReportType $ReportType

    if ($ReportType -eq "Baseline") {
        $htmlContent += Get-HtmlBaselineBody -Data $BaselineData -EditionInfo $EditionInfo
    }
    else {
        $htmlContent += Get-HtmlComparisonBody -BaselineData $BaselineData -CurrentData $CurrentData -Results $ComparisonResults -EditionInfo $EditionInfo
    }

    $htmlContent += Get-HtmlFooter

    $htmlContent | Out-File -FilePath $OutputPath -Encoding UTF8 -Force
    Write-Host "HTML-rapport opgeslagen: $OutputPath" -ForegroundColor Green
}

function Get-HtmlHeader {
    param(
        [PSCustomObject]$EditionInfo,
        [string]$ReportType
    )

    $editionBadge = if ($EditionInfo.IsMultiSession) {
        '<span class="badge badge-multi">Multi-Session (AVD)</span>'
    } else {
        '<span class="badge badge-enterprise">Enterprise</span>'
    }

    $reportTitle = if ($ReportType -eq "Baseline") { "Baseline Registry Export" } else { "Registry Vergelijkingsrapport" }

    return @"
<!DOCTYPE html>
<html lang="nl">
<head>
    <meta charset="UTF-8">
    <meta name="viewport" content="width=device-width, initial-scale=1.0">
    <title>Registry Scanner - $reportTitle</title>
    <style>
        :root {
            --bg-primary: #0d1117;
            --bg-secondary: #161b22;
            --bg-tertiary: #21262d;
            --border-color: #30363d;
            --text-primary: #e6edf3;
            --text-secondary: #8b949e;
            --text-muted: #6e7681;
            --accent-blue: #58a6ff;
            --accent-green: #3fb950;
            --accent-green-bg: #0d2818;
            --accent-green-border: #1b5e2f;
            --accent-red: #f85149;
            --accent-red-bg: #2d1215;
            --accent-red-border: #5e1b1f;
            --accent-yellow: #d29922;
            --accent-yellow-bg: #2d2200;
            --accent-yellow-border: #5e4400;
            --accent-purple: #bc8cff;
        }

        * { margin: 0; padding: 0; box-sizing: border-box; }

        body {
            font-family: -apple-system, BlinkMacSystemFont, 'Segoe UI', 'Noto Sans', Helvetica, Arial, sans-serif;
            background-color: var(--bg-primary);
            color: var(--text-primary);
            line-height: 1.6;
            padding: 20px;
        }

        .container { max-width: 1400px; margin: 0 auto; }

        /* Header */
        .header {
            background: linear-gradient(135deg, var(--bg-secondary), var(--bg-tertiary));
            border: 1px solid var(--border-color);
            border-radius: 12px;
            padding: 30px;
            margin-bottom: 24px;
        }

        .header h1 {
            font-size: 28px;
            font-weight: 600;
            margin-bottom: 8px;
            display: flex;
            align-items: center;
            gap: 12px;
        }

        .header .subtitle {
            color: var(--text-secondary);
            font-size: 14px;
        }

        .header-info {
            display: grid;
            grid-template-columns: repeat(auto-fit, minmax(200px, 1fr));
            gap: 16px;
            margin-top: 20px;
            padding-top: 20px;
            border-top: 1px solid var(--border-color);
        }

        .info-item {
            display: flex;
            flex-direction: column;
            gap: 4px;
        }

        .info-item .label {
            font-size: 12px;
            color: var(--text-muted);
            text-transform: uppercase;
            letter-spacing: 0.5px;
        }

        .info-item .value {
            font-size: 14px;
            color: var(--text-primary);
            font-weight: 500;
        }

        /* Badges */
        .badge {
            display: inline-block;
            padding: 4px 12px;
            border-radius: 20px;
            font-size: 12px;
            font-weight: 600;
        }

        .badge-enterprise {
            background-color: #1f3a5f;
            color: var(--accent-blue);
            border: 1px solid #2d5a8e;
        }

        .badge-multi {
            background-color: #2a1f5f;
            color: var(--accent-purple);
            border: 1px solid #4a2d8e;
        }

        /* Summary Cards */
        .summary-grid {
            display: grid;
            grid-template-columns: repeat(auto-fit, minmax(180px, 1fr));
            gap: 16px;
            margin-bottom: 24px;
        }

        .summary-card {
            background: var(--bg-secondary);
            border: 1px solid var(--border-color);
            border-radius: 8px;
            padding: 20px;
            text-align: center;
        }

        .summary-card .number {
            font-size: 32px;
            font-weight: 700;
            line-height: 1.2;
        }

        .summary-card .label {
            font-size: 13px;
            color: var(--text-secondary);
            margin-top: 4px;
        }

        .summary-card.added { border-left: 4px solid var(--accent-green); }
        .summary-card.added .number { color: var(--accent-green); }

        .summary-card.removed { border-left: 4px solid var(--accent-red); }
        .summary-card.removed .number { color: var(--accent-red); }

        .summary-card.modified { border-left: 4px solid var(--accent-yellow); }
        .summary-card.modified .number { color: var(--accent-yellow); }

        .summary-card.unchanged { border-left: 4px solid var(--text-muted); }
        .summary-card.unchanged .number { color: var(--text-secondary); }

        .summary-card.total { border-left: 4px solid var(--accent-blue); }
        .summary-card.total .number { color: var(--accent-blue); }

        /* Filter bar */
        .filter-bar {
            background: var(--bg-secondary);
            border: 1px solid var(--border-color);
            border-radius: 8px;
            padding: 16px;
            margin-bottom: 24px;
            display: flex;
            align-items: center;
            gap: 12px;
            flex-wrap: wrap;
        }

        .filter-bar label {
            font-size: 13px;
            color: var(--text-secondary);
            font-weight: 500;
        }

        .filter-bar input[type="text"] {
            background: var(--bg-tertiary);
            border: 1px solid var(--border-color);
            border-radius: 6px;
            color: var(--text-primary);
            padding: 8px 12px;
            font-size: 13px;
            flex: 1;
            min-width: 200px;
        }

        .filter-bar input[type="text"]::placeholder { color: var(--text-muted); }
        .filter-bar input[type="text"]:focus { outline: none; border-color: var(--accent-blue); }

        .filter-btn {
            background: var(--bg-tertiary);
            border: 1px solid var(--border-color);
            border-radius: 6px;
            color: var(--text-secondary);
            padding: 8px 16px;
            font-size: 13px;
            cursor: pointer;
            transition: all 0.15s;
        }

        .filter-btn:hover { border-color: var(--accent-blue); color: var(--text-primary); }
        .filter-btn.active { border-color: var(--accent-blue); color: var(--accent-blue); background: #1f3a5f33; }

        /* Category Sections */
        .category-section {
            background: var(--bg-secondary);
            border: 1px solid var(--border-color);
            border-radius: 8px;
            margin-bottom: 16px;
            overflow: hidden;
        }

        .category-header {
            display: flex;
            align-items: center;
            justify-content: space-between;
            padding: 16px 20px;
            cursor: pointer;
            user-select: none;
            transition: background 0.15s;
        }

        .category-header:hover { background: var(--bg-tertiary); }

        .category-header h2 {
            font-size: 16px;
            font-weight: 600;
            display: flex;
            align-items: center;
            gap: 10px;
        }

        .category-header .toggle {
            font-size: 18px;
            color: var(--text-muted);
            transition: transform 0.2s;
        }

        .category-header .toggle.open { transform: rotate(90deg); }

        .category-stats {
            display: flex;
            gap: 12px;
            font-size: 12px;
        }

        .stat { color: var(--text-muted); }
        .stat.green { color: var(--accent-green); }
        .stat.red { color: var(--accent-red); }
        .stat.yellow { color: var(--accent-yellow); }

        .category-body {
            border-top: 1px solid var(--border-color);
            display: none;
        }

        .category-body.open { display: block; }

        /* Registry Tree */
        .reg-tree {
            font-family: 'Cascadia Code', 'Fira Code', 'Consolas', monospace;
            font-size: 13px;
            padding: 12px;
        }

        .tree-node {
            margin-left: 20px;
            border-left: 1px solid var(--border-color);
            padding-left: 12px;
        }

        .tree-node.root { margin-left: 0; border-left: none; padding-left: 0; }

        .tree-key {
            display: flex;
            align-items: center;
            gap: 8px;
            padding: 3px 8px;
            border-radius: 4px;
            cursor: pointer;
            transition: background 0.1s;
        }

        .tree-key:hover { background: var(--bg-tertiary); }

        .tree-key .icon { color: var(--accent-yellow); font-size: 14px; }
        .tree-key .key-name { color: var(--text-primary); font-weight: 500; }

        .tree-key .key-toggle {
            color: var(--text-muted);
            font-size: 10px;
            width: 16px;
            text-align: center;
        }

        .tree-values {
            margin-left: 24px;
            display: none;
        }

        .tree-values.open { display: block; }

        .tree-value {
            display: grid;
            grid-template-columns: minmax(180px, 1fr) 80px minmax(200px, 2fr);
            gap: 8px;
            padding: 3px 8px;
            border-radius: 4px;
            font-size: 12px;
            align-items: start;
        }

        .tree-value:hover { background: var(--bg-tertiary); }
        .tree-value .val-name { color: var(--accent-blue); }
        .tree-value .val-type { color: var(--text-muted); font-size: 11px; }
        .tree-value .val-data { color: var(--text-secondary); word-break: break-all; }

        /* Difference Highlighting */
        .diff-added {
            background-color: var(--accent-green-bg) !important;
            border-left: 3px solid var(--accent-green) !important;
        }

        .diff-added .val-name,
        .diff-added .key-name { color: var(--accent-green) !important; }

        .diff-removed {
            background-color: var(--accent-red-bg) !important;
            border-left: 3px solid var(--accent-red) !important;
        }

        .diff-removed .val-name,
        .diff-removed .key-name {
            color: var(--accent-red) !important;
            text-decoration: line-through;
        }

        .diff-modified {
            background-color: var(--accent-yellow-bg) !important;
            border-left: 3px solid var(--accent-yellow) !important;
        }

        .diff-modified .val-name,
        .diff-modified .key-name { color: var(--accent-yellow) !important; }

        .diff-tag {
            display: inline-block;
            padding: 1px 6px;
            border-radius: 3px;
            font-size: 10px;
            font-weight: 600;
            margin-left: 8px;
            text-transform: uppercase;
        }

        .diff-tag.added { background: var(--accent-green-bg); color: var(--accent-green); border: 1px solid var(--accent-green-border); }
        .diff-tag.removed { background: var(--accent-red-bg); color: var(--accent-red); border: 1px solid var(--accent-red-border); }
        .diff-tag.modified { background: var(--accent-yellow-bg); color: var(--accent-yellow); border: 1px solid var(--accent-yellow-border); }

        /* Difference Table */
        .diff-table {
            width: 100%;
            border-collapse: collapse;
            font-size: 13px;
        }

        .diff-table th {
            background: var(--bg-tertiary);
            padding: 10px 14px;
            text-align: left;
            font-weight: 600;
            font-size: 12px;
            color: var(--text-secondary);
            text-transform: uppercase;
            letter-spacing: 0.5px;
            border-bottom: 1px solid var(--border-color);
        }

        .diff-table td {
            padding: 8px 14px;
            border-bottom: 1px solid var(--border-color);
            font-family: 'Cascadia Code', 'Consolas', monospace;
            font-size: 12px;
            vertical-align: top;
        }

        .diff-table tr.added td { background-color: var(--accent-green-bg); }
        .diff-table tr.removed td { background-color: var(--accent-red-bg); }
        .diff-table tr.modified td { background-color: var(--accent-yellow-bg); }

        .diff-table .path-cell {
            max-width: 400px;
            word-break: break-all;
            color: var(--text-secondary);
        }

        .old-value { color: var(--accent-red); }
        .new-value { color: var(--accent-green); }
        .arrow { color: var(--text-muted); margin: 0 4px; }

        /* Footer */
        .footer {
            text-align: center;
            padding: 20px;
            color: var(--text-muted);
            font-size: 12px;
            margin-top: 30px;
            border-top: 1px solid var(--border-color);
        }

        /* Responsive */
        @media (max-width: 768px) {
            body { padding: 10px; }
            .header-info { grid-template-columns: 1fr 1fr; }
            .summary-grid { grid-template-columns: 1fr 1fr; }
            .tree-value { grid-template-columns: 1fr; }
        }

        /* Print */
        @media print {
            body { background: white; color: black; }
            .filter-bar { display: none; }
            .category-body { display: block !important; }
            .tree-values { display: block !important; }
        }
    </style>
</head>
<body>
<div class="container">
    <div class="header">
        <h1>
            &#128209; Registry Scanner
            $editionBadge
        </h1>
        <div class="subtitle">$reportTitle - Golden Image Registry Analyse</div>
        <div class="header-info">
            <div class="info-item">
                <span class="label">Computer</span>
                <span class="value">$($env:COMPUTERNAME)</span>
            </div>
            <div class="info-item">
                <span class="label">Datum</span>
                <span class="value">$(Get-Date -Format 'dd MMMM yyyy HH:mm')</span>
            </div>
            <div class="info-item">
                <span class="label">Windows Editie</span>
                <span class="value">$($EditionInfo.ProductName)</span>
            </div>
            <div class="info-item">
                <span class="label">Versie / Build</span>
                <span class="value">$($EditionInfo.DisplayVersion) ($($EditionInfo.FullBuild))</span>
            </div>
        </div>
    </div>
"@
}

function Get-HtmlBaselineBody {
    param(
        [PSCustomObject]$Data,
        [PSCustomObject]$EditionInfo
    )

    $html = @"
    <!-- Samenvatting -->
    <div class="summary-grid">
        <div class="summary-card total">
            <div class="number">$($Data.MetaData.TotalKeys)</div>
            <div class="label">Registry Keys</div>
        </div>
        <div class="summary-card total">
            <div class="number">$($Data.MetaData.TotalValues)</div>
            <div class="label">Registry Waarden</div>
        </div>
        <div class="summary-card total">
            <div class="number">$($Data.RegistryData.Count)</div>
            <div class="label">Gescande Secties</div>
        </div>
    </div>

    <!-- Filter -->
    <div class="filter-bar">
        <label>Zoeken:</label>
        <input type="text" id="searchBox" placeholder="Filter op key naam of waarde..." onkeyup="filterTree(this.value)">
        <button class="filter-btn" onclick="expandAll()">Alles Uitklappen</button>
        <button class="filter-btn" onclick="collapseAll()">Alles Inklappen</button>
    </div>
"@

    # Groepeer per categorie
    $categories = $Data.RegistryData | Group-Object -Property Category

    foreach ($category in $categories) {
        $totalKeys = ($category.Group | Measure-Object -Property KeyCount -Sum).Sum
        $totalValues = ($category.Group | Measure-Object -Property ValueCount -Sum).Sum

        $html += @"

    <div class="category-section" data-category="$($category.Name)">
        <div class="category-header" onclick="toggleCategory(this)">
            <h2>
                <span class="toggle">&#9654;</span>
                $($category.Name)
            </h2>
            <div class="category-stats">
                <span class="stat">$totalKeys keys</span>
                <span class="stat">$totalValues waarden</span>
            </div>
        </div>
        <div class="category-body">
            <div class="reg-tree">
"@
        foreach ($entry in $category.Group) {
            if ($entry.Tree) {
                $html += Build-HtmlTreeNode -Node $entry.Tree -IsRoot $true
            }
            elseif ($entry.NotFound) {
                $html += "                <div class='tree-key' style='color: var(--text-muted); font-style: italic;'>$($entry.RootPath) - Niet gevonden</div>`n"
            }
        }

        $html += @"
            </div>
        </div>
    </div>
"@
    }

    return $html
}

function Build-HtmlTreeNode {
    param(
        [PSCustomObject]$Node,
        [bool]$IsRoot = $false,
        [string]$DiffClass = "",
        [hashtable]$DiffLookup = @{}
    )

    if (-not $Node) { return "" }

    $rootClass = if ($IsRoot) { " root" } else { "" }
    $nodeId = [System.Guid]::NewGuid().ToString("N").Substring(0, 8)

    $html = "<div class='tree-node$rootClass'>`n"

    # Key naam
    $keyDiffClass = ""
    $diffTag = ""
    if ($DiffLookup.Count -gt 0) {
        $keyPath = $Node.Path
        if ($DiffLookup.ContainsKey("KEY|$keyPath")) {
            $diffType = $DiffLookup["KEY|$keyPath"]
            $keyDiffClass = " diff-$($diffType.ToLower())"
            $diffTag = "<span class='diff-tag $($diffType.ToLower())'>$diffType</span>"
        }
    }

    $hasChildren = ($Node.Children.Count -gt 0) -or ($Node.Values.Count -gt 0)
    $toggleIcon = if ($hasChildren) { "&#9654;" } else { "&bull;" }

    $html += "    <div class='tree-key$keyDiffClass' onclick=""toggleNode('$nodeId')"">`n"
    $html += "        <span class='key-toggle'>$toggleIcon</span>`n"
    $html += "        <span class='icon'>&#128193;</span>`n"
    $html += "        <span class='key-name'>$([System.Web.HttpUtility]::HtmlEncode($Node.Name))</span>`n"
    if ($diffTag) { $html += "        $diffTag`n" }
    $html += "    </div>`n"

    # Waarden
    if ($Node.Values.Count -gt 0) {
        $html += "    <div class='tree-values' id='vals-$nodeId'>`n"
        foreach ($val in $Node.Values) {
            $valDiffClass = ""
            $valDiffTag = ""
            $valKey = "$($Node.Path)|$($val.Name)"
            if ($DiffLookup.ContainsKey($valKey)) {
                $diffInfo = $DiffLookup[$valKey]
                if ($diffInfo -is [hashtable]) {
                    $valDiffClass = " diff-$($diffInfo.Type.ToLower())"
                    $valDiffTag = "<span class='diff-tag $($diffInfo.Type.ToLower())'>$($diffInfo.Type)</span>"
                }
                else {
                    $valDiffClass = " diff-$($diffInfo.ToLower())"
                    $valDiffTag = "<span class='diff-tag $($diffInfo.ToLower())'>$diffInfo</span>"
                }
            }

            $escapedName = [System.Web.HttpUtility]::HtmlEncode($val.Name)
            $escapedData = [System.Web.HttpUtility]::HtmlEncode($val.Data)
            if ($escapedData.Length -gt 300) {
                $escapedData = $escapedData.Substring(0, 300) + "..."
            }

            $html += "        <div class='tree-value$valDiffClass'>`n"
            $html += "            <span class='val-name'>$escapedName $valDiffTag</span>`n"
            $html += "            <span class='val-type'>$($val.Type)</span>`n"
            $html += "            <span class='val-data'>$escapedData</span>`n"
            $html += "        </div>`n"
        }
        $html += "    </div>`n"
    }

    # Subkeys
    if ($Node.Children.Count -gt 0) {
        $html += "    <div class='tree-values' id='children-$nodeId'>`n"
        foreach ($child in $Node.Children) {
            $html += Build-HtmlTreeNode -Node $child -DiffLookup $DiffLookup
        }
        $html += "    </div>`n"
    }

    $html += "</div>`n"
    return $html
}

function Get-HtmlComparisonBody {
    param(
        [PSCustomObject]$BaselineData,
        [PSCustomObject]$CurrentData,
        [array]$Results,
        [PSCustomObject]$EditionInfo
    )

    # Bereken totalen
    $totalAdded = ($Results | ForEach-Object { $_.Summary.Added } | Measure-Object -Sum).Sum
    $totalRemoved = ($Results | ForEach-Object { $_.Summary.Removed } | Measure-Object -Sum).Sum
    $totalModified = ($Results | ForEach-Object { $_.Summary.Modified } | Measure-Object -Sum).Sum
    $totalUnchanged = ($Results | ForEach-Object { $_.Summary.Unchanged } | Measure-Object -Sum).Sum

    $html = @"
    <!-- Vergelijkingsinfo -->
    <div class="summary-grid" style="margin-bottom: 12px;">
        <div class="info-item" style="background: var(--bg-secondary); border: 1px solid var(--border-color); border-radius: 8px; padding: 16px;">
            <span class="label">Baseline</span>
            <span class="value" style="font-size: 12px;">$($BaselineData.MetaData.ComputerName) - $($BaselineData.MetaData.ExportDate)</span>
        </div>
        <div class="info-item" style="background: var(--bg-secondary); border: 1px solid var(--border-color); border-radius: 8px; padding: 16px;">
            <span class="label">Huidige Image</span>
            <span class="value" style="font-size: 12px;">$($CurrentData.MetaData.ComputerName) - $($CurrentData.MetaData.ExportDate)</span>
        </div>
    </div>

    <!-- Samenvatting -->
    <div class="summary-grid">
        <div class="summary-card added">
            <div class="number">$totalAdded</div>
            <div class="label">Toegevoegd</div>
        </div>
        <div class="summary-card removed">
            <div class="number">$totalRemoved</div>
            <div class="label">Verwijderd</div>
        </div>
        <div class="summary-card modified">
            <div class="number">$totalModified</div>
            <div class="label">Gewijzigd</div>
        </div>
        <div class="summary-card unchanged">
            <div class="number">$totalUnchanged</div>
            <div class="label">Ongewijzigd</div>
        </div>
    </div>

    <!-- Filter -->
    <div class="filter-bar">
        <label>Zoeken:</label>
        <input type="text" id="searchBox" placeholder="Filter op key naam of waarde..." onkeyup="filterTree(this.value)">
        <button class="filter-btn active" id="btnAll" onclick="filterDiff('all')">Alles</button>
        <button class="filter-btn" id="btnAdded" onclick="filterDiff('added')">&#10010; Toegevoegd</button>
        <button class="filter-btn" id="btnRemoved" onclick="filterDiff('removed')">&#10006; Verwijderd</button>
        <button class="filter-btn" id="btnModified" onclick="filterDiff('modified')">&#9998; Gewijzigd</button>
        <button class="filter-btn" onclick="expandAll()">Uitklappen</button>
        <button class="filter-btn" onclick="collapseAll()">Inklappen</button>
    </div>
"@

    # Groepeer resultaten per categorie
    $categories = $Results | Group-Object -Property Category

    foreach ($category in $categories) {
        $catAdded = ($category.Group | ForEach-Object { $_.Summary.Added } | Measure-Object -Sum).Sum
        $catRemoved = ($category.Group | ForEach-Object { $_.Summary.Removed } | Measure-Object -Sum).Sum
        $catModified = ($category.Group | ForEach-Object { $_.Summary.Modified } | Measure-Object -Sum).Sum

        $statsHtml = ""
        if ($catAdded -gt 0) { $statsHtml += "<span class='stat green'>+$catAdded</span>" }
        if ($catRemoved -gt 0) { $statsHtml += "<span class='stat red'>-$catRemoved</span>" }
        if ($catModified -gt 0) { $statsHtml += "<span class='stat yellow'>~$catModified</span>" }
        if ($statsHtml -eq "") { $statsHtml = "<span class='stat'>Geen wijzigingen</span>" }

        $html += @"

    <div class="category-section" data-category="$($category.Name)">
        <div class="category-header" onclick="toggleCategory(this)">
            <h2>
                <span class="toggle">&#9654;</span>
                $($category.Name)
            </h2>
            <div class="category-stats">
                $statsHtml
            </div>
        </div>
        <div class="category-body">
"@

        foreach ($entry in $category.Group) {
            if ($entry.Differences.Count -eq 0) {
                $html += "            <div style='padding: 12px 20px; color: var(--text-muted); font-style: italic;'>$($entry.Description) - Geen verschillen gevonden</div>`n"
                continue
            }

            $html += @"
            <div style="padding: 12px;">
                <h3 style="font-size: 14px; color: var(--text-secondary); margin-bottom: 8px; padding: 0 8px;">$($entry.Description)</h3>
                <div style="font-size: 11px; color: var(--text-muted); margin-bottom: 12px; padding: 0 8px;">$($entry.RootPath)</div>
                <table class="diff-table">
                    <thead>
                        <tr>
                            <th style="width: 80px;">Status</th>
                            <th>Registry Pad</th>
                            <th>Waarde Naam</th>
                            <th>Oude Waarde</th>
                            <th>Nieuwe Waarde</th>
                        </tr>
                    </thead>
                    <tbody>
"@

            foreach ($diff in $entry.Differences) {
                $rowClass = $diff.Type.ToLower()
                $statusIcon = switch ($diff.Type) {
                    "Added"    { "&#10010; Nieuw" }
                    "Removed"  { "&#10006; Weg" }
                    "Modified" { "&#9998; Gewijzigd" }
                }

                $escapedPath = [System.Web.HttpUtility]::HtmlEncode($diff.Path)
                $escapedName = [System.Web.HttpUtility]::HtmlEncode($diff.ValueName)
                $escapedOld = if ($diff.OldValue) { [System.Web.HttpUtility]::HtmlEncode([string]$diff.OldValue) } else { "-" }
                $escapedNew = if ($diff.NewValue) { [System.Web.HttpUtility]::HtmlEncode([string]$diff.NewValue) } else { "-" }

                if ($escapedOld.Length -gt 150) { $escapedOld = $escapedOld.Substring(0, 150) + "..." }
                if ($escapedNew.Length -gt 150) { $escapedNew = $escapedNew.Substring(0, 150) + "..." }

                $html += @"
                        <tr class="$rowClass" data-diff-type="$rowClass">
                            <td><span class="diff-tag $rowClass">$statusIcon</span></td>
                            <td class="path-cell">$escapedPath</td>
                            <td>$escapedName</td>
                            <td class="old-value">$escapedOld</td>
                            <td class="new-value">$escapedNew</td>
                        </tr>
"@
            }

            $html += @"
                    </tbody>
                </table>
            </div>
"@
        }

        $html += @"
        </div>
    </div>
"@
    }

    return $html
}

function Get-HtmlFooter {
    return @"

</div>

<div class="footer">
    Registry Scanner v$($Script:ScriptVersion) - Golden Image Registry Analyse Tool
    <br>Gegenereerd op $(Get-Date -Format 'dd-MM-yyyy HH:mm:ss')
</div>

<script>
    // Toggle categorie sectie
    function toggleCategory(header) {
        const body = header.nextElementSibling;
        const toggle = header.querySelector('.toggle');
        body.classList.toggle('open');
        toggle.classList.toggle('open');
    }

    // Toggle tree node
    function toggleNode(nodeId) {
        const vals = document.getElementById('vals-' + nodeId);
        const children = document.getElementById('children-' + nodeId);
        if (vals) vals.classList.toggle('open');
        if (children) children.classList.toggle('open');
    }

    // Alles uitklappen
    function expandAll() {
        document.querySelectorAll('.category-body').forEach(el => el.classList.add('open'));
        document.querySelectorAll('.toggle').forEach(el => el.classList.add('open'));
        document.querySelectorAll('.tree-values').forEach(el => el.classList.add('open'));
    }

    // Alles inklappen
    function collapseAll() {
        document.querySelectorAll('.category-body').forEach(el => el.classList.remove('open'));
        document.querySelectorAll('.toggle').forEach(el => el.classList.remove('open'));
        document.querySelectorAll('.tree-values').forEach(el => el.classList.remove('open'));
    }

    // Filter op zoektekst
    function filterTree(query) {
        query = query.toLowerCase();
        const allValues = document.querySelectorAll('.tree-value, .diff-table tr:not(:first-child)');

        if (query === '') {
            allValues.forEach(el => el.style.display = '');
            return;
        }

        allValues.forEach(el => {
            const text = el.textContent.toLowerCase();
            el.style.display = text.includes(query) ? '' : 'none';
        });
    }

    // Filter op diff type (vergelijkingsrapport)
    function filterDiff(type) {
        // Update actieve knop
        document.querySelectorAll('.filter-btn').forEach(btn => btn.classList.remove('active'));
        const btnId = 'btn' + type.charAt(0).toUpperCase() + type.slice(1);
        const btn = document.getElementById(btnId);
        if (btn) btn.classList.add('active');
        if (type === 'all') document.getElementById('btnAll').classList.add('active');

        // Filter rijen
        const rows = document.querySelectorAll('[data-diff-type]');
        rows.forEach(row => {
            if (type === 'all') {
                row.style.display = '';
            } else {
                row.style.display = row.dataset.diffType === type ? '' : 'none';
            }
        });
    }

    // Toetsenbord snelkoppeling
    document.addEventListener('keydown', function(e) {
        if (e.ctrlKey && e.key === 'f') {
            e.preventDefault();
            document.getElementById('searchBox').focus();
        }
    });
</script>
</body>
</html>
"@
}

# ============================================================================
# FUNCTIES - INTERACTIEF MENU
# ============================================================================
function Show-InteractiveMenu {
    <#
    .SYNOPSIS
        Toont een interactief console-menu
    #>

    # Laad System.Web assembly voor HTML encoding
    Add-Type -AssemblyName System.Web -ErrorAction SilentlyContinue

    Clear-Host
    Write-Host ""
    Write-Host "  ╔══════════════════════════════════════════════════════════════╗" -ForegroundColor Cyan
    Write-Host "  ║                                                              ║" -ForegroundColor Cyan
    Write-Host "  ║        Registry Scanner - Golden Image Analyse Tool          ║" -ForegroundColor Cyan
    Write-Host "  ║                        v$Script:ScriptVersion                             ║" -ForegroundColor Cyan
    Write-Host "  ║                                                              ║" -ForegroundColor Cyan
    Write-Host "  ╚══════════════════════════════════════════════════════════════╝" -ForegroundColor Cyan
    Write-Host ""

    # Detecteer Windows editie
    Write-Host "  Systeem wordt gedetecteerd..." -ForegroundColor Gray
    $editionInfo = Get-WindowsEditionInfo
    $Script:DetectedEdition = $editionInfo

    $editionColor = if ($editionInfo.IsMultiSession) { "Magenta" } else { "Blue" }
    Write-Host ""
    Write-Host "  ┌─ Systeem Informatie ─────────────────────────────────────────┐" -ForegroundColor DarkGray
    Write-Host "  │ Computer:    $($editionInfo.ProductName.PadRight(46))│" -ForegroundColor DarkGray
    Write-Host "  │ Editie:      $($editionInfo.EditionType.PadRight(46))│" -ForegroundColor $editionColor
    Write-Host "  │ Versie:      $("$($editionInfo.DisplayVersion) (Build $($editionInfo.FullBuild))".PadRight(46))│" -ForegroundColor DarkGray
    Write-Host "  └──────────────────────────────────────────────────────────────┘" -ForegroundColor DarkGray
    Write-Host ""

    # OS-type selectie
    Write-Host "  ╔═ Stap 1: Windows Editie ═══════════════════════════════════╗" -ForegroundColor Yellow
    Write-Host "  ║                                                              ║" -ForegroundColor Yellow
    Write-Host "  ║  [1] Windows 11 Enterprise (workstation)                     ║" -ForegroundColor Yellow
    Write-Host "  ║  [2] Windows 11 Enterprise Multi-Session (AVD)               ║" -ForegroundColor Yellow
    Write-Host "  ║  [A] Automatisch detecteren (aanbevolen)                     ║" -ForegroundColor Yellow
    Write-Host "  ║                                                              ║" -ForegroundColor Yellow
    Write-Host "  ╚══════════════════════════════════════════════════════════════╝" -ForegroundColor Yellow

    $autoDetected = if ($editionInfo.IsMultiSession) { "Multi-Session" } else { "Enterprise" }
    Write-Host "  Gedetecteerd: $autoDetected" -ForegroundColor DarkGray
    Write-Host ""

    $editionChoice = Read-Host "  Maak een keuze [1/2/A]"

    switch ($editionChoice.ToUpper()) {
        "1" { $Script:DetectedEdition.EditionType = "Enterprise"; $Script:DetectedEdition.IsMultiSession = $false }
        "2" { $Script:DetectedEdition.EditionType = "MultiSession"; $Script:DetectedEdition.IsMultiSession = $true }
        "A" { <# Gebruik auto-detect #> }
        default { <# Gebruik auto-detect #> }
    }

    Write-Host ""
    Write-Host "  ╔═ Stap 2: Actie Kiezen ═════════════════════════════════════╗" -ForegroundColor Yellow
    Write-Host "  ║                                                              ║" -ForegroundColor Yellow
    Write-Host "  ║  [1] Baseline exporteren                                     ║" -ForegroundColor Yellow
    Write-Host "  ║      Sla de huidige registry op als referentiepunt            ║" -ForegroundColor Yellow
    Write-Host "  ║      (Voer dit uit op de OUDE golden image)                  ║" -ForegroundColor Yellow
    Write-Host "  ║                                                              ║" -ForegroundColor Yellow
    Write-Host "  ║  [2] Vergelijken met baseline                                ║" -ForegroundColor Yellow
    Write-Host "  ║      Vergelijk de huidige registry met een opgeslagen         ║" -ForegroundColor Yellow
    Write-Host "  ║      baseline en genereer een verschilrapport                ║" -ForegroundColor Yellow
    Write-Host "  ║      (Voer dit uit op de NIEUWE golden image)                ║" -ForegroundColor Yellow
    Write-Host "  ║                                                              ║" -ForegroundColor Yellow
    Write-Host "  ║  [3] Alleen bekijken                                         ║" -ForegroundColor Yellow
    Write-Host "  ║      Genereer alleen een overzicht van de huidige registry   ║" -ForegroundColor Yellow
    Write-Host "  ║                                                              ║" -ForegroundColor Yellow
    Write-Host "  ╚══════════════════════════════════════════════════════════════╝" -ForegroundColor Yellow
    Write-Host ""

    $actionChoice = Read-Host "  Maak een keuze [1/2/3]"

    # Laad configuratie
    $configPath = if ($ConfigPath) { $ConfigPath } else { $Script:DefaultConfigPath }
    $config = Get-ScanConfiguration -Path $configPath

    # Output folder
    $outputDir = if ($OutputFolder) { $OutputFolder } else { $Script:DefaultOutputFolder }
    if (-not (Test-Path $outputDir)) {
        New-Item -Path $outputDir -ItemType Directory -Force | Out-Null
    }

    $maxD = if ($MaxDepth -gt 0) { $MaxDepth } else { $config.MaxDepth }

    Write-Host ""

    switch ($actionChoice) {
        "1" {
            # Baseline exporteren
            Write-Host "  ═══ Baseline Export Starten ═══" -ForegroundColor Green
            Write-Host ""

            $timestamp = Get-Date -Format "yyyy-MM-dd_HH-mm-ss"
            $editionSuffix = if ($Script:DetectedEdition.IsMultiSession) { "MultiSession" } else { "Enterprise" }
            $baselineFile = Join-Path $outputDir "Baseline_${editionSuffix}_${timestamp}.json"

            $baseline = Export-RegistryBaseline -Config $config -OutputPath $baselineFile -EditionInfo $Script:DetectedEdition -OverrideMaxDepth $maxD

            # Genereer ook een HTML-rapport van de baseline
            $htmlFile = Join-Path $outputDir "Baseline_${editionSuffix}_${timestamp}.html"
            New-HtmlReport -ReportType "Baseline" -EditionInfo $Script:DetectedEdition -BaselineData $baseline -OutputPath $htmlFile

            Write-Host ""
            Write-Host "  ┌─ Resultaat ──────────────────────────────────────────────┐" -ForegroundColor Green
            Write-Host "  │ Baseline JSON: $baselineFile" -ForegroundColor Green
            Write-Host "  │ Baseline HTML: $htmlFile" -ForegroundColor Green
            Write-Host "  └──────────────────────────────────────────────────────────┘" -ForegroundColor Green
            Write-Host ""
            Write-Host "  TIP: Kopieer het JSON-bestand naar de nieuwe golden image" -ForegroundColor Yellow
            Write-Host "       om daar een vergelijking te kunnen maken." -ForegroundColor Yellow

            # Probeer HTML te openen
            Write-Host ""
            $openHtml = Read-Host "  HTML-rapport openen in browser? [J/N]"
            if ($openHtml -match "^[JjYy]") {
                Start-Process $htmlFile
            }
        }

        "2" {
            # Vergelijken met baseline
            Write-Host "  ═══ Registry Vergelijking ═══" -ForegroundColor Green
            Write-Host ""

            # Baseline bestand selecteren
            if (-not $BaselinePath) {
                $jsonFiles = Get-ChildItem -Path $outputDir -Filter "Baseline_*.json" -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending

                if ($jsonFiles.Count -eq 0) {
                    Write-Host "  FOUT: Geen baseline bestanden gevonden in $outputDir" -ForegroundColor Red
                    Write-Host "  Exporteer eerst een baseline op de oude golden image (optie 1)." -ForegroundColor Red
                    return
                }

                Write-Host "  Beschikbare baselines:" -ForegroundColor Cyan
                $i = 1
                foreach ($file in $jsonFiles) {
                    Write-Host "  [$i] $($file.Name) ($($file.LastWriteTime.ToString('dd-MM-yyyy HH:mm')))" -ForegroundColor White
                    $i++
                }
                Write-Host ""

                $fileChoice = Read-Host "  Kies een baseline [1-$($jsonFiles.Count)]"
                $selectedIndex = [int]$fileChoice - 1

                if ($selectedIndex -lt 0 -or $selectedIndex -ge $jsonFiles.Count) {
                    Write-Host "  Ongeldige keuze." -ForegroundColor Red
                    return
                }

                $BaselinePath = $jsonFiles[$selectedIndex].FullName
            }

            Write-Host "  Baseline laden: $BaselinePath" -ForegroundColor Cyan

            try {
                $baselineData = Get-Content -Path $BaselinePath -Raw | ConvertFrom-Json
            }
            catch {
                Write-Host "  FOUT: Kan baseline niet laden: $_" -ForegroundColor Red
                return
            }

            # Scan huidige registry
            Write-Host ""
            Write-Host "  Huidige registry scannen..." -ForegroundColor Cyan
            Write-Host ""

            $timestamp = Get-Date -Format "yyyy-MM-dd_HH-mm-ss"
            $currentFile = Join-Path $outputDir "Current_${timestamp}.json"
            $currentData = Export-RegistryBaseline -Config $config -OutputPath $currentFile -EditionInfo $Script:DetectedEdition -OverrideMaxDepth $maxD

            # Vergelijk
            Write-Host ""
            Write-Host "  Vergelijking uitvoeren..." -ForegroundColor Cyan
            $comparisonResults = Compare-RegistryBaselines -Baseline $baselineData -Current $currentData

            # Genereer vergelijkings-HTML
            $htmlFile = Join-Path $outputDir "Vergelijking_${timestamp}.html"
            New-HtmlReport -ReportType "Comparison" -EditionInfo $Script:DetectedEdition -BaselineData $baselineData -CurrentData $currentData -ComparisonResults $comparisonResults -OutputPath $htmlFile

            # Samenvatting tonen
            $totalAdded = ($comparisonResults | ForEach-Object { $_.Summary.Added } | Measure-Object -Sum).Sum
            $totalRemoved = ($comparisonResults | ForEach-Object { $_.Summary.Removed } | Measure-Object -Sum).Sum
            $totalModified = ($comparisonResults | ForEach-Object { $_.Summary.Modified } | Measure-Object -Sum).Sum
            $totalUnchanged = ($comparisonResults | ForEach-Object { $_.Summary.Unchanged } | Measure-Object -Sum).Sum

            Write-Host ""
            Write-Host "  ┌─ Vergelijkingsresultaat ─────────────────────────────────┐" -ForegroundColor Green
            Write-Host "  │ Toegevoegd:  $($totalAdded.ToString().PadRight(47))│" -ForegroundColor Green
            Write-Host "  │ Verwijderd:  $($totalRemoved.ToString().PadRight(47))│" -ForegroundColor Red
            Write-Host "  │ Gewijzigd:   $($totalModified.ToString().PadRight(47))│" -ForegroundColor Yellow
            Write-Host "  │ Ongewijzigd: $($totalUnchanged.ToString().PadRight(47))│" -ForegroundColor Gray
            Write-Host "  │                                                          │" -ForegroundColor DarkGray
            Write-Host "  │ Rapport:     $htmlFile" -ForegroundColor Cyan
            Write-Host "  └──────────────────────────────────────────────────────────┘" -ForegroundColor Green

            Write-Host ""
            $openHtml = Read-Host "  HTML-rapport openen in browser? [J/N]"
            if ($openHtml -match "^[JjYy]") {
                Start-Process $htmlFile
            }
        }

        "3" {
            # Alleen bekijken
            Write-Host "  ═══ Registry Overzicht Genereren ═══" -ForegroundColor Green
            Write-Host ""

            $timestamp = Get-Date -Format "yyyy-MM-dd_HH-mm-ss"
            $editionSuffix = if ($Script:DetectedEdition.IsMultiSession) { "MultiSession" } else { "Enterprise" }
            $snapshotFile = Join-Path $outputDir "Overzicht_${editionSuffix}_${timestamp}.json"

            $snapshot = Export-RegistryBaseline -Config $config -OutputPath $snapshotFile -EditionInfo $Script:DetectedEdition -OverrideMaxDepth $maxD

            $htmlFile = Join-Path $outputDir "Overzicht_${editionSuffix}_${timestamp}.html"
            New-HtmlReport -ReportType "Baseline" -EditionInfo $Script:DetectedEdition -BaselineData $snapshot -OutputPath $htmlFile

            Write-Host ""
            Write-Host "  ┌─ Resultaat ──────────────────────────────────────────────┐" -ForegroundColor Green
            Write-Host "  │ JSON: $snapshotFile" -ForegroundColor Green
            Write-Host "  │ HTML: $htmlFile" -ForegroundColor Green
            Write-Host "  └──────────────────────────────────────────────────────────┘" -ForegroundColor Green

            Write-Host ""
            $openHtml = Read-Host "  HTML-rapport openen in browser? [J/N]"
            if ($openHtml -match "^[JjYy]") {
                Start-Process $htmlFile
            }
        }

        default {
            Write-Host "  Ongeldige keuze." -ForegroundColor Red
        }
    }

    Write-Host ""
    Write-Host "  Klaar!" -ForegroundColor Green
    Write-Host ""
}

# ============================================================================
# HOOFDPROGRAMMA
# ============================================================================

# Voeg System.Web assembly toe voor HTML encoding
Add-Type -AssemblyName System.Web -ErrorAction SilentlyContinue

# Controleer admin rechten
$isAdmin = ([Security.Principal.WindowsPrincipal] [Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    Write-Warning "Dit script draait NIET als Administrator. Sommige registry-paden zijn mogelijk niet toegankelijk."
    Write-Warning "Aanbevolen: klik rechts op PowerShell en kies 'Als administrator uitvoeren'."
    Write-Host ""
}

# Maak output folder aan
$outputDir = if ($OutputFolder) { $OutputFolder } else { $Script:DefaultOutputFolder }
if (-not (Test-Path $outputDir)) {
    New-Item -Path $outputDir -ItemType Directory -Force | Out-Null
}

switch ($Mode) {
    "Interactive" {
        Show-InteractiveMenu
    }
    "Baseline" {
        $editionInfo = Get-WindowsEditionInfo
        if ($Edition -eq "Enterprise") { $editionInfo.EditionType = "Enterprise"; $editionInfo.IsMultiSession = $false }
        elseif ($Edition -eq "MultiSession") { $editionInfo.EditionType = "MultiSession"; $editionInfo.IsMultiSession = $true }

        $config = Get-ScanConfiguration -Path (if ($ConfigPath) { $ConfigPath } else { $Script:DefaultConfigPath })

        $timestamp = Get-Date -Format "yyyy-MM-dd_HH-mm-ss"
        $editionSuffix = if ($editionInfo.IsMultiSession) { "MultiSession" } else { "Enterprise" }
        $baselineFile = if ($BaselinePath) { $BaselinePath } else { Join-Path $outputDir "Baseline_${editionSuffix}_${timestamp}.json" }

        $baseline = Export-RegistryBaseline -Config $config -OutputPath $baselineFile -EditionInfo $editionInfo -OverrideMaxDepth $MaxDepth

        $htmlFile = [System.IO.Path]::ChangeExtension($baselineFile, ".html")
        New-HtmlReport -ReportType "Baseline" -EditionInfo $editionInfo -BaselineData $baseline -OutputPath $htmlFile
    }
    "Compare" {
        if (-not $BaselinePath) {
            Write-Error "Bij Compare-modus is -BaselinePath verplicht."
            exit 1
        }

        $editionInfo = Get-WindowsEditionInfo
        if ($Edition -eq "Enterprise") { $editionInfo.EditionType = "Enterprise"; $editionInfo.IsMultiSession = $false }
        elseif ($Edition -eq "MultiSession") { $editionInfo.EditionType = "MultiSession"; $editionInfo.IsMultiSession = $true }

        $config = Get-ScanConfiguration -Path (if ($ConfigPath) { $ConfigPath } else { $Script:DefaultConfigPath })

        $baselineData = Get-Content -Path $BaselinePath -Raw | ConvertFrom-Json

        $timestamp = Get-Date -Format "yyyy-MM-dd_HH-mm-ss"
        $currentFile = Join-Path $outputDir "Current_${timestamp}.json"
        $currentData = Export-RegistryBaseline -Config $config -OutputPath $currentFile -EditionInfo $editionInfo -OverrideMaxDepth $MaxDepth

        $comparisonResults = Compare-RegistryBaselines -Baseline $baselineData -Current $currentData

        $htmlFile = Join-Path $outputDir "Vergelijking_${timestamp}.html"
        New-HtmlReport -ReportType "Comparison" -EditionInfo $editionInfo -BaselineData $baselineData -CurrentData $currentData -ComparisonResults $comparisonResults -OutputPath $htmlFile

        Write-Host "Rapport: $htmlFile" -ForegroundColor Green
    }
}
