<#
.SYNOPSIS
    Exportiert (kopiert) vDS Portgruppen von einem Cluster/vDS zu einem anderen Cluster/vDS.

.DESCRIPTION
    Interaktives Script:
      1. Verbindung zum vCenter aufbauen (falls noch keine Session besteht)
      2. Quell-Cluster auswählen -> zugehörige(n) vDS ermitteln -> Quell-vDS auswählen
      3. Portgruppen am Quell-vDS auswählen (einzeln, Kommaliste oder "*" für alle)
      4. Ziel-Cluster auswählen -> zugehörige(n) vDS ermitteln -> Ziel-vDS auswählen
      5. Portgruppen am Ziel-vDS neu anlegen, inkl. VLAN, Security-Policy,
         Teaming/Failover-Policy und Traffic-Shaping (volle Config-Kopie über
         die ExtensionData Spec, nicht nur die New-VDPortgroup Basisparameter)

    Bereits am Ziel vorhandene Portgruppen (gleicher Name) werden übersprungen.

.PARAMETER VCenterServer
    Optional. FQDN/IP des vCenter Servers. Wird abgefragt, falls nicht angegeben
    und keine bestehende Verbindung existiert.

.PARAMETER WhatIf
    Zeigt nur an, was getan würde, ohne tatsächlich Portgruppen anzulegen.

.PARAMETER LogPath
    Optional. Pfad zur Log-Datei. Standard: .\Logs\Copy-VDPortgroups_<Zeitstempel>.log
    im Script-Verzeichnis. Wird automatisch angelegt.

.EXAMPLE
    .\Copy-VDPortgroupsBetweenClusters.ps1

.EXAMPLE
    .\Copy-VDPortgroupsBetweenClusters.ps1 -VCenterServer vcenter01.contoso.local -WhatIf

.NOTES
    Autor: Tommes4711
    Benötigt: VMware.PowerCLI Modul
#>

[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [Parameter(Mandatory = $false)]
    [string]$VCenterServer,

    [Parameter(Mandatory = $false)]
    [string]$LogPath
)

#region Konsolen-Encoding --------------------------------------------------------

# Sicherstellen, dass Umlaute in der Konsole korrekt dargestellt werden (Windows PowerShell
# 5.1 nutzt sonst oft die System-Codepage statt UTF-8, wodurch ä/ö/ü/ß verstümmelt werden).
try {
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
    $OutputEncoding = [System.Text.Encoding]::UTF8
}
catch {
    # In manchen Hosts (z.B. ISE) nicht änderbar - dann einfach ignorieren
}

#endregion -----------------------------------------------------------------------

#region Logging ----------------------------------------------------------------

if (-not $LogPath) {
    $logDir = Join-Path -Path $PSScriptRoot -ChildPath "Logs"

    if (-not (Test-Path -Path $logDir -PathType Container)) {
        try {
            New-Item -Path $logDir -ItemType Directory -Force -ErrorAction Stop -WhatIf:$false | Out-Null
        }
        catch {
            Write-Host "Konnte Log-Verzeichnis '$logDir' nicht anlegen ($($_.Exception.Message)). Nutze TEMP-Verzeichnis stattdessen." -ForegroundColor Yellow
            $logDir = $null
        }
    }

    # Nochmal prüfen, ob der Ordner jetzt wirklich existiert (z.B. bei Netzlaufwerken kann
    # New-Item ohne Fehler zurückkommen, ohne dass der Ordner sofort sichtbar ist)
    if (-not $logDir -or -not (Test-Path -Path $logDir -PathType Container)) {
        $logDir = $env:TEMP
        Write-Host "Log-Verzeichnis nicht verfügbar, verwende TEMP-Verzeichnis: $logDir" -ForegroundColor Yellow
    }

    $LogPath = Join-Path -Path $logDir -ChildPath ("Copy-VDPortgroups_{0}.log" -f (Get-Date -Format "yyyyMMdd_HHmmss"))
}

# UTF8 mit BOM, damit Umlaute im Log korrekt lesbar sind (z.B. in Notepad)
$logEncoding = New-Object System.Text.UTF8Encoding($true)
try {
    [System.IO.File]::WriteAllText($LogPath, "", $logEncoding)
}
catch {
    Write-Host "Konnte Log-Datei '$LogPath' nicht anlegen ($($_.Exception.Message)). Nutze TEMP-Verzeichnis stattdessen." -ForegroundColor Yellow
    $LogPath = Join-Path -Path $env:TEMP -ChildPath ("Copy-VDPortgroups_{0}.log" -f (Get-Date -Format "yyyyMMdd_HHmmss"))
    [System.IO.File]::WriteAllText($LogPath, "", $logEncoding)
}

function Write-Log {
    <#
        Schreibt eine Meldung gleichzeitig farbig in die Konsole und
        (zeitgestempelt, ohne Farbcodes) in die Log-Datei.
    #>
    param(
        [Parameter(Mandatory = $true)] [string]$Message,
        [ValidateSet('Info', 'OK', 'Hinweis', 'Warnung', 'Fehler', 'WhatIf', 'Section')]
        [string]$Level = 'Info'
    )

    $color = switch ($Level) {
        'OK'      { 'Green' }
        'Hinweis' { 'Yellow' }
        'Warnung' { 'Yellow' }
        'Fehler'  { 'Red' }
        'WhatIf'  { 'DarkCyan' }
        'Section' { 'Cyan' }
        default   { 'Gray' }
    }

    Write-Host $Message -ForegroundColor $color

    $timestamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    $logLine = "[$timestamp] [$Level] $Message"
    Add-Content -Path $LogPath -Value $logLine -Encoding UTF8 -WhatIf:$false
}

#endregion -----------------------------------------------------------------------

#region Hilfsfunktionen -------------------------------------------------------

function Write-Section {
    param([string]$Text)
    Write-Host ""
    Add-Content -Path $script:LogPath -Value "" -Encoding UTF8 -WhatIf:$false
    Write-Log -Message "=== $Text ===" -Level Section
}

function Select-SingleItem {
    <#
        Zeigt eine nummerierte Liste an und lässt genau ein Element auswählen.
        Gibt das ausgewählte Objekt zurück.
    #>
    param(
        [Parameter(Mandatory = $true)] [array]$Items,
        [Parameter(Mandatory = $true)] [string]$DisplayProperty,
        [Parameter(Mandatory = $true)] [string]$Prompt
    )

    if (-not $Items -or $Items.Count -eq 0) {
        throw "Keine Elemente zur Auswahl vorhanden."
    }

    for ($i = 0; $i -lt $Items.Count; $i++) {
        $label = $Items[$i].$DisplayProperty
        Write-Host ("  [{0}] {1}" -f ($i + 1), $label)
    }

    while ($true) {
        $selection = Read-Host $Prompt
        if ($selection -match '^\d+$') {
            $idx = [int]$selection - 1
            if ($idx -ge 0 -and $idx -lt $Items.Count) {
                return $Items[$idx]
            }
        }
        Write-Host "Ungültige Auswahl, bitte Zahl zwischen 1 und $($Items.Count) eingeben." -ForegroundColor Yellow
    }
}

function Select-MultipleItems {
    <#
        Zeigt eine nummerierte Liste an und lässt mehrere Elemente auswählen.
        Eingabe: "1,3,5" oder "*" für alle.
        Gibt ein Array der ausgewählten Objekte zurück.
    #>
    param(
        [Parameter(Mandatory = $true)] [array]$Items,
        [Parameter(Mandatory = $true)] [string]$DisplayProperty,
        [Parameter(Mandatory = $true)] [string]$Prompt
    )

    if (-not $Items -or $Items.Count -eq 0) {
        throw "Keine Elemente zur Auswahl vorhanden."
    }

    for ($i = 0; $i -lt $Items.Count; $i++) {
        $label = $Items[$i].$DisplayProperty
        Write-Host ("  [{0}] {1}" -f ($i + 1), $label)
    }

    while ($true) {
        $selection = Read-Host "$Prompt (z.B. 1,3,5 oder * für alle)"

        if ($selection.Trim() -eq '*') {
            return $Items
        }

        $indices = $selection -split ',' | ForEach-Object { $_.Trim() }
        $valid = $true
        $result = @()

        foreach ($idxStr in $indices) {
            if ($idxStr -match '^\d+$') {
                $idx = [int]$idxStr - 1
                if ($idx -ge 0 -and $idx -lt $Items.Count) {
                    $result += $Items[$idx]
                } else {
                    $valid = $false
                    break
                }
            } else {
                $valid = $false
                break
            }
        }

        if ($valid -and $result.Count -gt 0) {
            return $result
        }

        Write-Host "Ungültige Auswahl. Bitte Zahlen durch Komma getrennt eingeben oder * für alle." -ForegroundColor Yellow
    }
}

function Get-ClusterVDSwitches {
    <#
        Ermittelt alle vDS, die an mindestens einen Host im angegebenen Cluster
        angebunden sind. Mit Diagnose-Logging und Fallback über ExtensionData,
        falls Get-VDSwitch -VMHost nichts liefert (z.B. bei Rechte-Eigenheiten).
    #>
    param(
        [Parameter(Mandatory = $true)] $Cluster
    )

    $clusterHosts = $null
    try {
        $clusterHosts = Get-VMHost -Location $Cluster -ErrorAction Stop
    }
    catch {
        Write-Log -Message "  Fehler beim Ermitteln der Hosts für Cluster '$($Cluster.Name)': $($_.Exception.Message)" -Level Fehler
        return @()
    }

    if (-not $clusterHosts -or @($clusterHosts).Count -eq 0) {
        Write-Log -Message "  Cluster '$($Cluster.Name)': keine Hosts gefunden." -Level Warnung
        return @()
    }

    $clusterHosts = @($clusterHosts)
    Write-Log -Message "  Cluster '$($Cluster.Name)': $($clusterHosts.Count) Host(s) gefunden: $($clusterHosts.Name -join ', ')" -Level Info

    $vdSwitches = @()
    try {
        $vdSwitches = @(Get-VDSwitch -VMHost $clusterHosts -ErrorAction Stop | Sort-Object Name -Unique)
    }
    catch {
        Write-Log -Message "  Get-VDSwitch -VMHost lieferte einen Fehler: $($_.Exception.Message)" -Level Warnung
    }

    if ($vdSwitches.Count -eq 0) {
        # Fallback: alle vDS im vCenter direkt über ExtensionData/Host-Mitgliedschaft abgleichen,
        # unabhängig von etwaigen Eigenheiten des -VMHost Parameters von Get-VDSwitch.
        Write-Log -Message "  Kein Ergebnis über Get-VDSwitch -VMHost, versuche Fallback über alle vDS im vCenter (Host-Mitgliedschaft via ExtensionData)..." -Level Hinweis

        $allVDS = @(Get-VDSwitch -ErrorAction SilentlyContinue)
        Write-Log -Message "  Insgesamt $($allVDS.Count) vDS im vCenter gefunden." -Level Info

        $hostMoRefValues = $clusterHosts | ForEach-Object { $_.ExtensionData.MoRef.Value }

        $vdSwitches = @($allVDS | Where-Object {
            $dvsHostValues = @($_.ExtensionData.Summary.HostMember | ForEach-Object { $_.Value })
            @($dvsHostValues | Where-Object { $hostMoRefValues -contains $_ }).Count -gt 0
        })

        if ($vdSwitches.Count -gt 0) {
            Write-Log -Message "  Fallback erfolgreich: $($vdSwitches.Count) vDS über Host-Mitgliedschaft gefunden: $($vdSwitches.Name -join ', ')" -Level OK
        }
    }

    if ($vdSwitches.Count -eq 0) {
        Write-Log -Message "  Auch im Fallback keine vDS für Cluster '$($Cluster.Name)' gefunden. Mögliche Ursachen: Hosts nutzen nur Standard vSwitches, oder das verwendete Konto hat keine ausreichenden Rechte auf die vDS/Netzwerk-Objekte." -Level Warnung
    }

    return @($vdSwitches)
}

function Select-VDSwitchForCluster {
    <#
        Ermittelt vDS für einen Cluster (über Host-Mitgliedschaft) und lässt einen auswählen.
        Falls kein vDS mit Host-Mitgliedschaft im Cluster gefunden wird (z.B. neuer vDS,
        an dem noch keine Hosts hängen), wird angeboten stattdessen aus ALLEN vDS im
        vCenter zu wählen - Portgruppen lassen sich auch ohne Host-Mitgliedschaft anlegen.
    #>
    param(
        [Parameter(Mandatory = $true)] $Cluster,
        [Parameter(Mandatory = $true)] [string]$RoleLabel   # z.B. "Quell" oder "Ziel"
    )

    $candidates = Get-ClusterVDSwitches -Cluster $Cluster

    if ($candidates.Count -eq 0) {
        Write-Log -Message "Kein vDS gefunden, der aktuell mit Hosts im Cluster '$($Cluster.Name)' verbunden ist (z.B. weil noch keine Hosts am vDS hängen)." -Level Hinweis
        $useAll = Read-Host "Trotzdem aus ALLEN vDS im vCenter wählen? (J/N)"

        if ($useAll -notmatch '^[jJyY]') {
            Write-Log -Message "Kein $RoleLabel-vDS für Cluster '$($Cluster.Name)' ausgewählt. Abbruch." -Level Fehler
            return $null
        }

        $candidates = @(Get-VDSwitch -ErrorAction SilentlyContinue | Sort-Object Name)
        if ($candidates.Count -eq 0) {
            Write-Log -Message "Keine vDS Switches im vCenter gefunden. Abbruch." -Level Fehler
            return $null
        }
    }

    return Select-SingleItem -Items $candidates -DisplayProperty Name -Prompt "$RoleLabel-vDS wählen (Cluster: $($Cluster.Name))"
}

function Get-VDSwitchLagNames {
    <#
        Liefert die Namen der am vDS konfigurierten LACP LAGs (Link Aggregation Groups).
    #>
    param(
        [Parameter(Mandatory = $true)] $VDSwitch
    )

    $lagConfig = $VDSwitch.ExtensionData.Config.LacpGroupConfig
    if ($lagConfig) {
        return @($lagConfig | Select-Object -ExpandProperty Name)
    }
    return @()
}

function Copy-VDPortgroupFull {
    <#
        Legt eine Portgruppe am Ziel-vDS an und kopiert die komplette Config
        (VLAN, Security, Teaming/Failover, Traffic Shaping) vom Quell-Portgroup-Objekt.

        Die Analyse der Uplink-/LAG-Teaming-Policy (inkl. Rückfrage bei fehlender LAG)
        läuft IMMER, auch im -WhatIf Modus - nur der tatsächliche Schreibvorgang gegen
        vCenter (New-VDPortgroup / ReconfigureDVPortgroup_Task) wird von -WhatIf gesteuert.
    #>
    [CmdletBinding(SupportsShouldProcess = $true)]
    param(
        [Parameter(Mandatory = $true)] $SourcePortgroup,
        [Parameter(Mandatory = $true)] $SourceVDSwitch,
        [Parameter(Mandatory = $true)] $TargetVDSwitch
    )

    $pgName = $SourcePortgroup.Name

    # Prüfen ob am Ziel bereits vorhanden
    $existing = Get-VDPortgroup -VDSwitch $TargetVDSwitch -Name $pgName -ErrorAction SilentlyContinue
    if ($existing) {
        Write-Log -Message "  [ÜBERSPRUNGEN] '$pgName' existiert bereits am Ziel-vDS." -Level Hinweis
        return
    }

    # -----------------------------------------------------------------------
    # Analyse der Teaming-/LAG-Policy - läuft IMMER (auch bei -WhatIf), damit
    # fehlende Uplinks/LAGs erkannt und ggf. Rückfragen gestellt werden, bevor
    # überhaupt etwas angelegt wird.
    # -----------------------------------------------------------------------
    $srcView = $SourcePortgroup.ExtensionData
    $policy             = $srcView.Config.Policy
    $defaultPortConfig  = $srcView.Config.DefaultPortConfig

    $targetUplinkNames = @($TargetVDSwitch.ExtensionData.Config.UplinkPortPolicy.UplinkPortName)
    $sourceLagNames    = Get-VDSwitchLagNames -VDSwitch $SourceVDSwitch
    $targetLagNames    = Get-VDSwitchLagNames -VDSwitch $TargetVDSwitch

    if ($defaultPortConfig.UplinkTeamingPolicy -and $defaultPortConfig.UplinkTeamingPolicy.UplinkPortOrder) {
        $order = $defaultPortConfig.UplinkTeamingPolicy.UplinkPortOrder

        foreach ($propName in @('ActiveUplinkPort', 'StandbyUplinkPort')) {

            # Wichtig: NICHT ungeprüft in @() wrappen, bevor wir wissen ob die Property
            # wirklich $null ist - @($null) erzeugt in PowerShell ein Array mit einem
            # $null-Element (Count=1), statt eines leeren Arrays. Das würde einen nicht
            # gesetzten Standby-Uplink (ganz normal, wenn keine Standby-Uplinks
            # konfiguriert sind) fälschlich als "leeren Uplink-Eintrag" auswerten.
            $rawValue = $order.$propName
            if ($null -eq $rawValue) {
                # Property ist wirklich nicht gesetzt (z.B. keine Standby-Uplinks definiert) ->
                # unverändert lassen, nichts zu prüfen.
                continue
            }

            $list = @($rawValue)
            if ($list.Count -eq 0) { continue }

            $newList = @()
            foreach ($name in $list) {

                if ([string]::IsNullOrWhiteSpace($name)) {
                    # Sollte durch obige Prüfung eigentlich nicht mehr vorkommen,
                    # zur Sicherheit aber weiterhin unverändert übernehmen.
                    $newList += $name
                    continue
                }

                if ($sourceLagNames -contains $name) {
                    # --- Eintrag ist eine LAG-Referenz ---
                    if ($targetLagNames -contains $name) {
                        # LAG existiert am Ziel unter gleichem Namen -> übernehmen
                        $newList += $name
                    }
                    else {
                        Write-Log -Message "  [HINWEIS] '$pgName': LAG '$name' existiert nicht am Ziel-vDS '$($TargetVDSwitch.Name)'." -Level Hinweis

                        if ($targetLagNames.Count -gt 0) {
                            Write-Log -Message "  Am Ziel-vDS vorhandene LAG(s): $($targetLagNames -join ', ')" -Level Hinweis
                            $lagChoice = Read-Host "  Stattdessen vorhandene LAG setzen? Namen eingeben, oder Enter für 'keine (Standard-Teaming)'"
                            if ($lagChoice -and ($targetLagNames -contains $lagChoice)) {
                                $newList += $lagChoice
                                Write-Log -Message "  -> Verwende LAG '$lagChoice' für '$pgName'." -Level OK
                            }
                            else {
                                Write-Log -Message "  -> Keine LAG gesetzt, Standard-Teaming des Ziel-vDS wird für diesen Eintrag verwendet." -Level Hinweis
                            }
                        }
                        else {
                            Write-Log -Message "  Am Ziel-vDS existiert keine LAG. Bitte ggf. vorher am Ziel-vDS eine LAG anlegen." -Level Hinweis
                        }
                    }
                }
                elseif ($targetUplinkNames -notcontains $name) {
                    # --- Normaler Uplink, existiert am Ziel nicht -> auslassen ---
                    Write-Log -Message "  [HINWEIS] '$pgName': Uplink '$name' existiert nicht am Ziel-vDS und wird aus der Teaming-Reihenfolge entfernt." -Level Hinweis
                }
                else {
                    $newList += $name
                }
            }

            $order.$propName = $newList
        }

        $activeIsEmpty  = ($null -eq $order.ActiveUplinkPort)  -or (@($order.ActiveUplinkPort).Count -eq 0)
        $standbyIsEmpty = ($null -eq $order.StandbyUplinkPort) -or (@($order.StandbyUplinkPort).Count -eq 0)

        if ($activeIsEmpty -and $standbyIsEmpty) {
            # Nichts passt mehr -> Override komplett entfernen, Ziel-Standard greift
            $defaultPortConfig.UplinkTeamingPolicy.UplinkPortOrder = $null
        }
    }

    # -----------------------------------------------------------------------
    # Tatsächlicher Schreibvorgang - wird von -WhatIf gesteuert
    # -----------------------------------------------------------------------
    if ($PSCmdlet.ShouldProcess("$($TargetVDSwitch.Name)", "Portgruppe '$pgName' anlegen")) {

        # 1. Basis-Portgruppe anlegen (Name, Portanzahl, Bindung, Notes)
        $newPgParams = @{
            VDSwitch    = $TargetVDSwitch
            Name        = $pgName
            NumPorts    = $SourcePortgroup.NumPorts
            PortBinding = $SourcePortgroup.PortBinding
            Confirm     = $false
        }
        if ($SourcePortgroup.Notes) {
            $newPgParams['Notes'] = $SourcePortgroup.Notes
        }

        try {
            $newPg = New-VDPortgroup @newPgParams -ErrorAction Stop
        }
        catch {
            Write-Log -Message "  [FEHLER] Anlegen von '$pgName' fehlgeschlagen: $($_.Exception.Message)" -Level Fehler
            return
        }

        # 2. Volle Config (VLAN/Security/Teaming/Shaping, inkl. oben angepasster Policy) übernehmen
        try {
            $newPgView = Get-View -Id $newPg.ExtensionData.MoRef

            $spec = New-Object VMware.Vim.DVPortgroupConfigSpec
            $spec.ConfigVersion     = $newPgView.Config.ConfigVersion
            $spec.DefaultPortConfig = $defaultPortConfig
            $spec.Policy            = $policy
            $spec.Description       = $srcView.Config.Description

            $newPgView.ReconfigureDVPortgroup_Task($spec) | Out-Null

            Write-Log -Message "  [OK] '$pgName' angelegt und Konfiguration (VLAN/Security/Teaming/Shaping) übernommen." -Level OK
        }
        catch {
            Write-Log -Message "  [WARNUNG] '$pgName' wurde angelegt, aber Detail-Konfiguration konnte nicht vollständig übernommen werden: $($_.Exception.Message)" -Level Warnung
            Write-Log -Message "  Hinweis: Häufige Ursache ist ein Uplink/LAG-Name aus der Quell-Teaming-Policy, der am Ziel-vDS nicht existiert. Portgruppe wurde angelegt, Teaming/VLAN/Security bitte manuell prüfen." -Level Hinweis
        }
    }
    else {
        Write-Log -Message "  [WHATIF] Portgruppe '$pgName' würde am Ziel-vDS '$($TargetVDSwitch.Name)' angelegt (inkl. der oben ermittelten Teaming-/LAG-Anpassungen)." -Level WhatIf
    }
}

#endregion ---------------------------------------------------------------------

#region Modul & Verbindung ------------------------------------------------------

Write-Section "Vorbereitung"

Write-Log -Message "Log-Datei: $LogPath" -Level Info

$requiredModules = @('VMware.VimAutomation.Core', 'VMware.VimAutomation.Vds')
$missingModules = @()

foreach ($mod in $requiredModules) {
    if (-not (Get-Module -ListAvailable -Name $mod)) {
        $missingModules += $mod
    }
}

if ($missingModules.Count -gt 0) {
    Write-Log -Message "Folgende benötigte PowerCLI Module wurden nicht gefunden: $($missingModules -join ', ')" -Level Fehler
    Write-Log -Message "Installation z.B. mit:" -Level Fehler
    Write-Log -Message "  Install-Module -Name VMware.PowerCLI -Scope CurrentUser" -Level Fehler
    Write-Log -Message "Falls PowerCLI bereits installiert ist, hier zur Kontrolle was gefunden wird:" -Level Hinweis
    Write-Log -Message "  Get-Module -ListAvailable *VMware* | Select-Object Name, Version, ModuleBase" -Level Hinweis
    return
}

try {
    Import-Module VMware.VimAutomation.Core -ErrorAction Stop | Out-Null
    Import-Module VMware.VimAutomation.Vds -ErrorAction Stop | Out-Null
}
catch {
    Write-Log -Message "Fehler beim Import der PowerCLI Module: $($_.Exception.Message)" -Level Fehler
    return
}

# Zertifikatswarnungen unterdrücken (optional, ggf. anpassen an eure Policy)
Set-PowerCLIConfiguration -InvalidCertificateAction Ignore -Confirm:$false | Out-Null

$existingConnection = $global:DefaultVIServer
if (-not $existingConnection -or -not $existingConnection.IsConnected) {
    if (-not $VCenterServer) {
        $VCenterServer = Read-Host "vCenter Server (FQDN/IP)"
    }
    Write-Log -Message "Verbinde mit $VCenterServer ..." -Level Info
    Connect-VIServer -Server $VCenterServer -ErrorAction Stop | Out-Null
}
else {
    Write-Log -Message "Bestehende Verbindung zu $($existingConnection.Name) wird verwendet." -Level OK
}

#endregion -----------------------------------------------------------------------

#region Haupt-Schleife: Portgruppen kopieren (ggf. mehrfach) -----------------------

$allClusters = Get-Cluster | Sort-Object Name
$runAgain = $true

while ($runAgain) {

#region Quelle auswählen ----------------------------------------------------------

Write-Section "Quelle: Cluster auswählen"
$sourceCluster = Select-SingleItem -Items $allClusters -DisplayProperty Name -Prompt "Quell-Cluster wählen"

Write-Section "Quelle: vDS auswählen"
$sourceVDS = Select-VDSwitchForCluster -Cluster $sourceCluster -RoleLabel "Quell"
if (-not $sourceVDS) { return }

Write-Section "Quelle: Portgruppen auswählen"
$sourcePortgroups = Get-VDPortgroup -VDSwitch $sourceVDS | Where-Object { -not $_.IsUplink } | Sort-Object Name
if ($sourcePortgroups.Count -eq 0) {
    Write-Log -Message "Keine (Nicht-Uplink) Portgruppen am vDS '$($sourceVDS.Name)' gefunden. Abbruch." -Level Fehler
    return
}
$selectedPortgroups = Select-MultipleItems -Items $sourcePortgroups -DisplayProperty Name -Prompt "Zu kopierende Portgruppe(n) wählen"

#endregion -------------------------------------------------------------------------

#region Ziel auswählen ---------------------------------------------------------------

Write-Section "Ziel: Cluster auswählen"
$targetCluster = Select-SingleItem -Items $allClusters -DisplayProperty Name -Prompt "Ziel-Cluster wählen"

Write-Section "Ziel: vDS auswählen"
$targetVDS = Select-VDSwitchForCluster -Cluster $targetCluster -RoleLabel "Ziel"
if (-not $targetVDS) { return }

#endregion -----------------------------------------------------------------------------

#region Zusammenfassung & Bestätigung ---------------------------------------------------

Write-Section "Zusammenfassung"
Write-Log -Message "Quelle : Cluster '$($sourceCluster.Name)' / vDS '$($sourceVDS.Name)'" -Level Info
Write-Log -Message "Ziel   : Cluster '$($targetCluster.Name)' / vDS '$($targetVDS.Name)'" -Level Info
Write-Log -Message "Portgruppen ($($selectedPortgroups.Count)):" -Level Info
$selectedPortgroups | ForEach-Object { Write-Log -Message "  - $($_.Name)" -Level Info }

$confirm = Read-Host "`nFortfahren und Portgruppen am Ziel anlegen? (J/N)"
if ($confirm -notmatch '^[jJyY]') {
    Write-Log -Message "Durchlauf abgebrochen." -Level Hinweis
}
else {

    #region Ausführung ------------------------------------------------------------------------

    Write-Section "Kopiervorgang"

    foreach ($pg in $selectedPortgroups) {
        Copy-VDPortgroupFull -SourcePortgroup $pg -SourceVDSwitch $sourceVDS -TargetVDSwitch $targetVDS -WhatIf:$WhatIfPreference
    }

    Write-Section "Fertig"

    #endregion
}

#endregion -------------------------------------------------------------------------------

#region Weitere Portgruppen kopieren? -------------------------------------------------------

$again = Read-Host "`nMöchtest du weitere Portgruppen kopieren? (J/N)"
if ($again -match '^[jJyY]') {
    $runAgain = $true
}
else {
    $runAgain = $false
    Write-Log -Message "Beende Script." -Level Section
}

#endregion

} # Ende while ($runAgain)

Write-Log -Message "Log-Datei gespeichert unter: $LogPath" -Level Info

#endregion Haupt-Schleife
