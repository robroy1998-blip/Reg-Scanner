# Registry Scanner - Golden Image Analyse Tool

Registry Scanner is een PowerShell-tool voor het analyseren en vergelijken van Windows registry keys op Azure Virtual Desktop (AVD) golden images. Het helpt bij het herbouwen van golden images na feature updates (bijv. 23H2 → 24H2) door een visueel overzicht te bieden van de registry-structuur en wijzigingen.

## Functionaliteiten

- **Automatische OS-detectie** — Herkent automatisch of het een Windows 11 Enterprise (workstation) of Multi-Session (AVD) image betreft
- **Baseline export** — Sla de registry-status van de huidige (oude) golden image op als referentiepunt
- **Vergelijkingsrapport** — Vergelijk de nieuwe image met de opgeslagen baseline
- **Visueel HTML-rapport** — Overzichtelijk rapport met boomstructuur, met groene markering voor nieuwe/gewijzigde registry keys
- **Interactief menu** — Gebruiksvriendelijk console-menu, geen technische kennis vereist
- **Zero dependencies** — Draait volledig op basis van PowerShell 5.1+ (standaard op Windows 11)

## Vereisten

- Windows 11 (Enterprise of Enterprise Multi-Session)
- PowerShell 5.1+ (standaard aanwezig)
- **Aanbevolen:** Als Administrator uitvoeren voor volledige registry-toegang

## Projectstructuur

```
Reg-scanner/
├── RegScanner.ps1       # Hoofdscript
├── Config.json          # Configuratie (welke registry-paden te scannen)
├── Output/              # Gegenereerde rapporten (wordt automatisch aangemaakt)
│   ├── Baseline_*.json  # Baseline exports
│   ├── Baseline_*.html  # Baseline HTML-rapporten
│   ├── Vergelijking_*.html  # Vergelijkingsrapporten
│   └── Current_*.json   # Huidige scans
└── README.md            # Deze documentatie
```

## Gebruik

### Optie 1: Interactief (aanbevolen)

Klik met rechtermuisknop op PowerShell → **Als administrator uitvoeren**, navigeer naar de scriptlocatie en voer uit:

```powershell
.\RegScanner.ps1
```

Het interactieve menu leidt je door de stappen:

1. **Windows editie selecteren** — Enterprise of Multi-Session (of automatisch detecteren)
2. **Actie kiezen:**
   - `[1]` Baseline exporteren (uitvoeren op de **oude** golden image)
   - `[2]` Vergelijken met baseline (uitvoeren op de **nieuwe** golden image)
   - `[3]` Alleen bekijken (registry overzicht genereren)

### Optie 2: Command-line parameters

**Baseline exporteren:**
```powershell
.\RegScanner.ps1 -Mode Baseline -Edition Auto
```

**Vergelijken met baseline:**
```powershell
.\RegScanner.ps1 -Mode Compare -BaselinePath ".\Output\Baseline_Enterprise_2026-03-01_10-00-00.json"
```

**Met aangepaste configuratie en output-locatie:**
```powershell
.\RegScanner.ps1 -Mode Baseline -ConfigPath "C:\CustomConfig.json" -OutputFolder "D:\Reports" -MaxDepth 3
```

### Parameters

| Parameter       | Waarden                              | Standaard     | Beschrijving |
|----------------|--------------------------------------|---------------|--------------|
| `-Mode`        | `Interactive`, `Baseline`, `Compare` | `Interactive` | Werkingsmodus |
| `-BaselinePath`| Pad naar JSON-bestand                | –             | Baseline bestand voor vergelijking |
| `-ConfigPath`  | Pad naar Config.json                 | `.\Config.json` | Aangepaste configuratie |
| `-OutputFolder`| Mappad voor output                   | `.\Output`    | Opslaglocatie voor rapporten |
| `-Edition`     | `Enterprise`, `MultiSession`, `Auto` | `Auto`        | Windows editie |
| `-MaxDepth`    | Getal (1-10)                         | 5 (uit config)| Maximale scan-diepte in registry |

## Workflow voor Golden Image herbouw

### Stap 1: Baseline maken (op de oude golden image)

1. Kopieer de `Reg-scanner` map naar de **oude** golden image
2. Open PowerShell als Administrator
3. Voer uit: `.\RegScanner.ps1`
4. Kies `[A]` voor automatische editie-detectie
5. Kies `[1]` om een baseline te exporteren
6. Kopieer het gegenereerde JSON-bestand uit de `Output` map

### Stap 2: Vergelijken (op de nieuwe golden image)

1. Kopieer de `Reg-scanner` map + het baseline JSON-bestand naar de **nieuwe** golden image
2. Plaats het JSON-bestand in de `Output` map
3. Open PowerShell als Administrator
4. Voer uit: `.\RegScanner.ps1`
5. Kies `[2]` om te vergelijken met de baseline
6. Selecteer het baseline bestand
7. Het HTML-rapport toont alle verschillen

## Registry-gebieden die gescand worden

De standaardconfiguratie (`Config.json`) scant de volgende gebieden:

| Categorie | Beschrijving |
|-----------|-------------|
| **Policies** | Group Policy en Windows beleidsinstellingen |
| **OS Configuration** | Windows versie, Explorer instellingen |
| **Installed Software** | Geïnstalleerde programma's (32-bit en 64-bit) |
| **Services** | Systeemservices en drivers |
| **System Control** | Systeembeheer configuratie |
| **Startup** | Programma's die starten bij opstarten |
| **Security** | Windows Defender, authenticatie |
| **AVD Specific** | Terminal Services, FSLogix, RDP-instellingen |
| **Applications** | Teams, Office, OneDrive configuratie |

## Configuratie aanpassen

Bewerk `Config.json` om extra registry-paden toe te voegen of bestaande te verwijderen:

```json
{
    "RegistryPaths": [
        {
            "Path": "HKLM:\\SOFTWARE\\MijnApplicatie",
            "Description": "Eigen applicatie instellingen",
            "Category": "Custom"
        }
    ],
    "MaxDepth": 5,
    "ExcludePatterns": [".*\\\\TempKeys$"],
    "DefaultOutputFolder": ".\\Output"
}
```

## HTML-rapport functies

Het gegenereerde HTML-rapport biedt:

- **Donker thema** — Prettig voor de ogen
- **Categorieën** — Inklapbare secties per registry-categorie
- **Zoekfunctie** — Filter op key-naam of waarde (Ctrl+F)
- **Kleurcodering bij vergelijking:**
  - 🟢 **Groen** — Toegevoegde keys/waarden (nieuw op de image)
  - 🔴 **Rood** — Verwijderde keys/waarden (aanwezig in baseline, ontbreekt nu)
  - 🟡 **Geel** — Gewijzigde waarden (andere data dan baseline)
- **Filterknoppen** — Toon alleen toegevoegd/verwijderd/gewijzigd
- **Printbaar** — Geoptimaliseerd voor afdrukken

## Veelgestelde vragen

**V: Moet ik het script als Administrator uitvoeren?**
A: Het is sterk aanbevolen. Zonder admin-rechten zijn sommige registry-paden (met name onder `HKLM:\SYSTEM`) niet volledig leesbaar.

**V: Hoe groot wordt het baseline-bestand?**
A: Afhankelijk van de MaxDepth en het aantal geïnstalleerde applicaties, typisch 1-20 MB.

**V: Kan ik het script automatiseren?**
A: Ja, gebruik de command-line parameters (`-Mode Baseline` of `-Mode Compare`) voor automatisering.

**V: Werkt het ook op Windows Server?**
A: Het script is ontworpen voor Windows 11, maar werkt ook op Windows Server 2022+ images.

## Licentie

Intern gebruik — Golden Image beheer tooling.
