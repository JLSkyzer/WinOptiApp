param(
    [Parameter(Mandatory = $true)][string]$Action,
    [string]$PayloadPath
)

$ErrorActionPreference = 'Stop'
$ScriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $ScriptRoot 'Common.ps1')

$CatalogPath = Join-Path (Split-Path $ScriptRoot -Parent) 'data\tweaks-catalog.json'
$Script:Catalog = Get-Content $CatalogPath -Raw | ConvertFrom-Json

$Script:Payload = $null
if ($PayloadPath -and (Test-Path $PayloadPath)) {
    $Script:Payload = Get-Content $PayloadPath -Raw | ConvertFrom-Json
}

function Get-CatalogEntry {
    param([string]$Id)
    return $Script:Catalog | Where-Object { $_.id -eq $Id } | Select-Object -First 1
}

# Normalise une valeur DWord pour la comparaison : Get-ItemProperty relit certaines
# valeurs DWord negatives (ex: -1) comme un UInt32 non signe (4294967295), alors que
# le catalogue JSON les ecrit en signe. Sans cette normalisation, la comparaison texte
# echoue toujours et un toggle correctement applique apparait comme "off".
function ConvertTo-DWordCompareValue {
    param($Value)
    if ($null -eq $Value) { return $null }
    try {
        return [int64]([uint32]([int64]$Value -band 4294967295L))
    } catch {
        return $Value
    }
}

# ============================================================
# Etat / application generique (kind: registry | service | handler)
# ============================================================

function Get-ToggleState {
    param($Entry)
    switch ($Entry.kind) {
        'registry' {
            $current = Get-RegValue -Path $Entry.path -Name $Entry.name
            if ($null -eq $current) {
                if ($null -eq $Entry.defaultValue -or "$($Entry.defaultValue)" -eq "$($Entry.offValue)") { return 'off' }
                return 'off'
            }
            if ((ConvertTo-DWordCompareValue $current) -eq (ConvertTo-DWordCompareValue $Entry.onValue)) { return 'on' } else { return 'off' }
        }
        'service' {
            $st = Get-ServiceStartupType -ServiceName $Entry.serviceName
            if ($null -eq $st) { return 'unknown' }
            if ("$st" -eq "$($Entry.onValue)") { return 'on' } else { return 'off' }
        }
        'handler' {
            $fn = "Get-HandlerState_$($Entry.handler)"
            if (Get-Command $fn -ErrorAction SilentlyContinue) { return (& $fn) }
            return 'unknown'
        }
        default { return 'unknown' }
    }
}

function Set-ToggleValue {
    param($Entry, [bool]$Enabled)
    switch ($Entry.kind) {
        'registry' {
            Backup-RegistryKey -KeyPath $Entry.path -BackupName $Entry.id | Out-Null
            $target = if ($Enabled) { $Entry.onValue } else { $Entry.offValue }
            if ($null -eq $target) {
                Remove-RegValue -Path $Entry.path -Name $Entry.name
            } else {
                Set-RegValue -Path $Entry.path -Name $Entry.name -Value $target -Type $Entry.regType
            }
            Write-EngineLog "Toggle registre '$($Entry.id)' -> $Enabled" 'OK'
        }
        'service' {
            $target = if ($Enabled) { $Entry.onValue } else { $Entry.offValue }
            Set-ServiceState -ServiceName $Entry.serviceName -StartupType $target
        }
        'handler' {
            $fn = "Set-HandlerState_$($Entry.handler)"
            if (Get-Command $fn -ErrorAction SilentlyContinue) {
                & $fn -Enabled $Enabled
            } else {
                throw "Handler introuvable: $($Entry.handler)"
            }
        }
        default { throw "Type de tweak inconnu pour '$($Entry.id)'" }
    }
}

# ============================================================
# Journal des etats d'origine (annulation des changements faits par l'app)
# ============================================================
# Avant de modifier un tweak pour la premiere fois, on memorise l'etat REEL de la machine.
# "Annuler les changements" ne touche que les tweaks presents dans ce journal et les remet
# exactement dans cet etat : un reglage jamais modifie par l'app n'est jamais touche.

# Handlers qui reglent un parametre du plan d'alimentation : on memorise les valeurs brutes.
$Script:PowerSettingHandlers = @{
    UsbSelectiveSuspend = @('2a737441-1930-4402-8d77-b2bebba308a3', '48e6b7a6-50f5-4782-a5d4-53bb8f07e226')
    CpuBoostAggressive  = @('54533251-82be-4824-96c1-47b60b740d00', 'be337238-0d82-4146-a960-4f3749d470c7')
    CoreParkingDisable  = @('54533251-82be-4824-96c1-47b60b740d00', '0cc5b647-c1df-4637-891a-dec35c318583')
}
# Handlers qui changent le plan actif : on memorise aussi quel plan etait actif.
$Script:PowerPlanHandlers = @('PowerPlanHighPerf', 'PowerPlanUltimate')
# Handlers DNS : on memorise les serveurs fixes a la main (vide = DNS automatique).
$Script:DnsHandlers = @('DnsFast', 'DnsGoogle', 'DnsQuad9')

function Get-Originals {
    $path = Get-StatePath 'originals'
    $table = @{}
    if (-not (Test-Path $path)) { return $table }
    $raw = Get-EngineState 'originals'
    # Un journal illisible ne doit pas etre ecrase en silence : on perdrait les etats d'origine.
    if ($null -eq $raw) { throw "Journal des etats d'origine illisible : $path" }
    foreach ($p in $raw.PSObject.Properties) { $table[$p.Name] = $p.Value }
    return $table
}

function Save-Originals {
    param([hashtable]$Table)
    Save-EngineState 'originals' $Table
}

# Serveurs DNS saisis en dur sur une interface (vide si l'interface les recoit par DHCP).
function Get-StaticDnsServers {
    param([string]$InterfaceGuid)
    $value = Get-RegValue -Path "HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters\Interfaces\$InterfaceGuid" -Name 'NameServer'
    return @("$value" -split '[,\s]+' | Where-Object { $_ })
}

function Get-ToggleSnapshot {
    param($Entry)
    switch ($Entry.kind) {
        'registry' {
            $value = Get-RegValue -Path $Entry.path -Name $Entry.name
            return [PSCustomObject][ordered]@{ existed = ($null -ne $value); value = $value }
        }
        'service' {
            return [PSCustomObject][ordered]@{ startupType = (Get-ServiceStartupType -ServiceName $Entry.serviceName) }
        }
        'handler' {
            if ($Script:PowerSettingHandlers.ContainsKey($Entry.handler)) {
                $ids = $Script:PowerSettingHandlers[$Entry.handler]
                $v = Get-PowerSettingIndexes -SubGroup $ids[0] -Setting $ids[1]
                if ($v) { return [PSCustomObject][ordered]@{ scheme = (Get-ActiveSchemeGuid); ac = $v.Ac; dc = $v.Dc } }
                return [PSCustomObject][ordered]@{ state = 'unknown' }
            }
            if ($Script:PowerPlanHandlers -contains $Entry.handler) {
                return [PSCustomObject][ordered]@{ state = (Get-ToggleState -Entry $Entry); activeScheme = (Get-ActiveSchemeGuid) }
            }
            if ($Script:DnsHandlers -contains $Entry.handler) {
                $list = @(Get-PhysicalAdapters | Sort-Object InterfaceIndex | ForEach-Object {
                    [PSCustomObject][ordered]@{ ifIndex = [int]$_.InterfaceIndex; servers = @(Get-StaticDnsServers $_.DeviceID) }
                })
                # Une liste vide ne permettrait aucune annulation : on refuse de modifier a l'aveugle.
                if ($list.Count -eq 0) { throw 'Aucun adaptateur reseau physique detecte.' }
                return [PSCustomObject][ordered]@{ adapters = $list }
            }
            return [PSCustomObject][ordered]@{ state = (Get-ToggleState -Entry $Entry) }
        }
        default { throw "Type de tweak inconnu pour '$($Entry.id)'" }
    }
}

function Test-SnapshotEqual {
    param($Left, $Right)
    return ((ConvertTo-Json -InputObject $Left -Depth 6 -Compress) -eq (ConvertTo-Json -InputObject $Right -Depth 6 -Compress))
}

function Restore-ToggleSnapshot {
    param($Entry, $Snapshot)
    if (Test-SnapshotEqual (Get-ToggleSnapshot -Entry $Entry) $Snapshot) { return }
    switch ($Entry.kind) {
        'registry' {
            if ($Snapshot.existed) {
                $value = $Snapshot.value
                # Un DWord relu au-dela de Int32 (ex: 4294967295) doit etre reecrit en signe.
                if ($Entry.regType -eq 'DWord' -and [int64]$value -gt [int]::MaxValue) { $value = [int]([int64]$value - 4294967296L) }
                Set-RegValue -Path $Entry.path -Name $Entry.name -Value $value -Type $Entry.regType
            } else {
                Remove-RegValue -Path $Entry.path -Name $Entry.name
            }
        }
        'service' {
            if (-not $Snapshot.startupType) { throw 'Type de demarrage d''origine inconnu.' }
            $type = if ($Snapshot.startupType -eq 'Auto') { 'Automatic' } else { $Snapshot.startupType }
            Set-ServiceState -ServiceName $Entry.serviceName -StartupType $type
        }
        'handler' {
            if ($Script:PowerSettingHandlers.ContainsKey($Entry.handler) -and $Snapshot.scheme) {
                $ids = $Script:PowerSettingHandlers[$Entry.handler]
                & powercfg /setacvalueindex $Snapshot.scheme $ids[0] $ids[1] ([int]$Snapshot.ac) | Out-Null
                if ($LASTEXITCODE -ne 0) { throw 'powercfg a refuse de restaurer le reglage (plan d''alimentation supprime ?).' }
                & powercfg /setdcvalueindex $Snapshot.scheme $ids[0] $ids[1] ([int]$Snapshot.dc) | Out-Null
                if ($Snapshot.scheme -eq (Get-ActiveSchemeGuid)) { & powercfg /setactive $Snapshot.scheme | Out-Null }
                return
            }
            if ($Script:DnsHandlers -contains $Entry.handler) {
                foreach ($a in @($Snapshot.adapters)) {
                    if (@($a.servers).Count -gt 0) { Set-DnsClientServerAddress -InterfaceIndex $a.ifIndex -ServerAddresses @($a.servers) -ErrorAction Stop }
                    else { Set-DnsClientServerAddress -InterfaceIndex $a.ifIndex -ResetServerAddresses -ErrorAction Stop }
                }
                return
            }
            if ($Snapshot.state -ne 'on' -and $Snapshot.state -ne 'off') { throw 'Etat d''origine inconnu : a regler manuellement.' }
            if ((Get-ToggleState -Entry $Entry) -ne $Snapshot.state) { Set-ToggleValue -Entry $Entry -Enabled ($Snapshot.state -eq 'on') }
            if ($Script:PowerPlanHandlers -contains $Entry.handler -and $Snapshot.activeScheme) {
                & powercfg /setactive $Snapshot.activeScheme | Out-Null
                if ($LASTEXITCODE -ne 0) { throw 'Impossible de reactiver le plan d''alimentation d''origine.' }
            }
        }
        default { throw "Type de tweak inconnu pour '$($Entry.id)'" }
    }
}

# ============================================================
# Lectures reseau directes (CIM)
# ============================================================
# Les cmdlets Get-NetAdapter*, Get-DnsClientServerAddress et Get-NetOffloadGlobalSetting chargent
# chacune leur module (1 a 2 s par module) a chaque lancement du moteur. Pour LIRE l'etat, on
# interroge les memes classes CIM directement. Les ecritures gardent les cmdlets.

$Script:PhysicalAdapters = $null

# Equivalent de Get-NetAdapter -Physical : la meme option de requete CIM que la cmdlet.
function Get-PhysicalAdapters {
    if ($null -eq $Script:PhysicalAdapters) {
        try {
            $session = [Microsoft.Management.Infrastructure.CimSession]::Create([NullString]::Value)
            $options = New-Object Microsoft.Management.Infrastructure.Options.CimOperationOptions
            $options.SetCustomOption('Physical', $true, $false)
            $Script:PhysicalAdapters = @($session.QueryInstances('root/StandardCimv2', 'WQL', 'SELECT * FROM MSFT_NetAdapter', $options))
        } catch {
            Write-EngineLog "Lecture des cartes reseau impossible: $($_.Exception.Message)" 'WARN'
            return @()
        }
    }
    return $Script:PhysicalAdapters
}

function Get-NetCim {
    param([string]$ClassName)
    return @(Get-CimInstance -Namespace 'root/StandardCimv2' -ClassName $ClassName -ErrorAction SilentlyContinue)
}

# Serveurs DNS IPv4 actuellement utilises par une interface (AddressFamily 2 = IPv4).
function Get-CurrentDnsServers {
    param([int]$InterfaceIndex)
    $row = Get-NetCim 'MSFT_DNSClientServerAddress' | Where-Object { $_.InterfaceIndex -eq $InterfaceIndex -and $_.AddressFamily -eq 2 }
    return @($row.ServerAddresses | Where-Object { $_ })
}

# ============================================================
# Handlers nommes : Plans d'alimentation
# ============================================================

$Script:GuidHighPerf = '8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c'
$Script:GuidBalanced = '381b4222-f694-41f0-9685-ff5bb260df2e'
$Script:GuidUltimateHidden = 'e9a42b02-d5df-448d-aa00-03f14749eb61'
$Script:GuidSubUsb = '2a737441-1930-4402-8d77-b2bebba308a3'
$Script:GuidUsbSelectSuspend = '48e6b7a6-50f5-4782-a5d4-53bb8f07e226'

function Get-ActiveSchemeGuid {
    $out = & powercfg /getactivescheme
    if ($out -match '([0-9a-fA-F-]{36})') { return $matches[1] }
    return $null
}

function Get-HandlerState_PowerPlanHighPerf {
    $active = Get-ActiveSchemeGuid
    if ($active -and $active.ToLower() -eq $Script:GuidHighPerf) { return 'on' }
    return 'off'
}

function Set-HandlerState_PowerPlanHighPerf {
    param([bool]$Enabled)
    if ($Enabled) {
        & powercfg /setactive $Script:GuidHighPerf | Out-Null
        Write-EngineLog 'Plan Performances elevees active' 'OK'
    } else {
        $active = Get-ActiveSchemeGuid
        if ($active -and $active.ToLower() -eq $Script:GuidHighPerf) {
            & powercfg /setactive $Script:GuidBalanced | Out-Null
            Write-EngineLog 'Retour au plan Equilibre' 'OK'
        }
    }
}

function Get-HandlerState_PowerPlanUltimate {
    $state = Get-EngineState 'power-plan-ultimate'
    if ($state -and $state.guid) {
        $active = Get-ActiveSchemeGuid
        if ($active -and $active.ToLower() -eq $state.guid.ToLower()) { return 'on' }
    }
    return 'off'
}

function Set-HandlerState_PowerPlanUltimate {
    param([bool]$Enabled)
    if ($Enabled) {
        $out = & powercfg -duplicatescheme $Script:GuidUltimateHidden
        $newGuid = $null
        if ($out -match '([0-9a-fA-F-]{36})') { $newGuid = $matches[1] }
        if (-not $newGuid) { throw 'Impossible de dupliquer le plan Ultimate Performance.' }
        & powercfg /setactive $newGuid | Out-Null
        & powercfg /setacvalueindex $newGuid SUB_PROCESSOR PROCTHROTTLEMIN 100 | Out-Null
        & powercfg /setdcvalueindex $newGuid SUB_PROCESSOR PROCTHROTTLEMIN 100 | Out-Null
        & powercfg /setacvalueindex $newGuid SUB_PCIEXPRESS ASPM 0 | Out-Null
        & powercfg /setacvalueindex $newGuid $Script:GuidSubUsb $Script:GuidUsbSelectSuspend 0 | Out-Null
        & powercfg /setdcvalueindex $newGuid $Script:GuidSubUsb $Script:GuidUsbSelectSuspend 0 | Out-Null
        Save-EngineState 'power-plan-ultimate' @{ guid = $newGuid }
        Write-EngineLog "Plan Ultimate Performance duplique et active ($newGuid)" 'OK'
    } else {
        $state = Get-EngineState 'power-plan-ultimate'
        & powercfg /setactive $Script:GuidBalanced | Out-Null
        if ($state -and $state.guid) {
            & powercfg -delete $state.guid 2>&1 | Out-Null
            Write-EngineLog "Plan Ultimate Performance supprime ($($state.guid))" 'OK'
        }
        Save-EngineState 'power-plan-ultimate' @{ guid = $null }
    }
}

function Get-HandlerState_UsbSelectiveSuspend {
    # Lecture independante de la langue : on ne compare aucun texte affiche par powercfg.
    $v = Get-PowerSettingIndexes -SubGroup $Script:GuidSubUsb -Setting $Script:GuidUsbSelectSuspend
    if (-not $v) { return 'unknown' }
    if ($v.Ac -eq 0) { return 'on' }
    return 'off'
}

function Set-HandlerState_UsbSelectiveSuspend {
    param([bool]$Enabled)
    $value = if ($Enabled) { 0 } else { 1 }
    & powercfg /setacvalueindex SCHEME_CURRENT $Script:GuidSubUsb $Script:GuidUsbSelectSuspend $value | Out-Null
    & powercfg /setdcvalueindex SCHEME_CURRENT $Script:GuidSubUsb $Script:GuidUsbSelectSuspend $value | Out-Null
    & powercfg /setactive SCHEME_CURRENT | Out-Null
    Write-EngineLog "Veille selective USB -> Enabled=$Enabled" 'OK'
}

$Script:GuidSubProcessor = '54533251-82be-4824-96c1-47b60b740d00'
$Script:GuidPerfBoostMode = 'be337238-0d82-4146-a960-4f3749d470c7'

function Get-HandlerState_CpuBoostAggressive {
    $v = Get-PowerSettingIndexes -SubGroup $Script:GuidSubProcessor -Setting $Script:GuidPerfBoostMode
    if (-not $v) { return 'unknown' }
    if ($v.Ac -eq 2) { return 'on' }
    return 'off'
}

function Set-HandlerState_CpuBoostAggressive {
    param([bool]$Enabled)
    $value = if ($Enabled) { 2 } else { 1 }
    & powercfg /setacvalueindex SCHEME_CURRENT $Script:GuidSubProcessor $Script:GuidPerfBoostMode $value | Out-Null
    & powercfg /setdcvalueindex SCHEME_CURRENT $Script:GuidSubProcessor $Script:GuidPerfBoostMode $value | Out-Null
    & powercfg /setactive SCHEME_CURRENT | Out-Null
    Write-EngineLog "Boost CPU agressif -> Enabled=$Enabled" 'OK'
}

# ------------------------------------------------------------
# Helpers : groupes de valeurs registre et reglages d'alimentation caches
# ------------------------------------------------------------

# Vrai si TOUTES les valeurs du groupe sont presentes et egales a la cible.
function Test-RegValueGroup {
    param([string]$Path, [System.Collections.IDictionary]$Values)
    foreach ($name in $Values.Keys) {
        $current = Get-RegValue -Path $Path -Name $name
        if ($null -eq $current) { return $false }
        if ((ConvertTo-DWordCompareValue $current) -ne (ConvertTo-DWordCompareValue $Values[$name])) { return $false }
    }
    return $true
}

# Active : ecrit les valeurs (apres sauvegarde de la cle). Desactive : supprime les valeurs,
# ce qui rend la main a la valeur par defaut de Windows (ces cles de strategie sont absentes d'origine).
function Set-RegValueGroup {
    param([string]$Path, [System.Collections.IDictionary]$Values, [bool]$Enabled, [string]$BackupName)
    if ($Enabled) {
        Backup-RegistryKey -KeyPath $Path -BackupName $BackupName | Out-Null
        foreach ($name in $Values.Keys) { Set-RegValue -Path $Path -Name $name -Value $Values[$name] -Type DWord }
    } else {
        foreach ($name in $Values.Keys) { Remove-RegValue -Path $Path -Name $name }
    }
}

# Lit les index courant alternatif / continu d'un reglage du plan actif. On utilise /qh (et non /q)
# car des reglages comme CPMINCORES sont caches. Les deux DERNIERES valeurs hexadecimales de la
# sortie sont toujours l'index alternatif puis continu, quelle que soit la langue de Windows.
function Get-PowerSettingIndexes {
    param([string]$SubGroup, [string]$Setting)
    $values = @()
    foreach ($line in (& powercfg /qh SCHEME_CURRENT $SubGroup $Setting 2>&1)) {
        if ("$line" -match '0x([0-9a-fA-F]{8})\s*$') { $values += [Convert]::ToInt32($matches[1], 16) }
    }
    if ($values.Count -lt 2) { return $null }
    return [PSCustomObject]@{ Ac = $values[-2]; Dc = $values[-1] }
}

# ------------------------------------------------------------
# Core Parking, Power Throttling, hibernation
# ------------------------------------------------------------

$Script:GuidCpMinCores = '0cc5b647-c1df-4637-891a-dec35c318583'

function Get-HandlerState_CoreParkingDisable {
    $v = Get-PowerSettingIndexes -SubGroup $Script:GuidSubProcessor -Setting $Script:GuidCpMinCores
    if (-not $v) { return 'unknown' }
    if ($v.Ac -eq 100) { return 'on' }
    return 'off'
}

function Set-HandlerState_CoreParkingDisable {
    param([bool]$Enabled)
    $scheme = Get-ActiveSchemeGuid
    if (-not $scheme) { throw 'Plan d''alimentation actif introuvable.' }
    if ($Enabled) {
        $current = Get-PowerSettingIndexes -SubGroup $Script:GuidSubProcessor -Setting $Script:GuidCpMinCores
        if ($current -and $current.Ac -ne 100) {
            Save-EngineState 'core-parking-disable' @{ scheme = $scheme; ac = $current.Ac; dc = $current.Dc }
        }
        $ac = 100; $dc = 100
    } else {
        $saved = Get-EngineState 'core-parking-disable'
        if (-not $saved -or -not $saved.scheme -or $saved.scheme.ToLower() -ne $scheme.ToLower()) {
            throw 'Valeur d''origine du Core Parking inconnue pour ce plan : regle "Coeurs min" a la main dans Options d''alimentation > Parametres avances > Gestion de l''alimentation du processeur.'
        }
        $ac = [int]$saved.ac; $dc = [int]$saved.dc
    }
    & powercfg /setacvalueindex SCHEME_CURRENT $Script:GuidSubProcessor $Script:GuidCpMinCores $ac | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'powercfg a refuse de modifier le Core Parking.' }
    & powercfg /setdcvalueindex SCHEME_CURRENT $Script:GuidSubProcessor $Script:GuidCpMinCores $dc | Out-Null
    & powercfg /setactive SCHEME_CURRENT | Out-Null
    Write-EngineLog "Core Parking (coeurs min AC/DC = $ac/$dc) -> Enabled=$Enabled" 'OK'
}

function Get-HandlerState_HibernationDisable {
    $v = Get-RegValue -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Power' -Name 'HibernateEnabled'
    if ($null -eq $v) { return 'unknown' }
    if ([int]$v -eq 0) { return 'on' }
    return 'off'
}

function Set-HandlerState_HibernationDisable {
    param([bool]$Enabled)
    $arg = if ($Enabled) { 'off' } else { 'on' }
    & powercfg /hibernate $arg | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "powercfg /hibernate $arg a echoue (hibernation non prise en charge sur cette machine ?)." }
    Write-EngineLog "Hibernation -> desactivee=$Enabled" 'OK'
}

# ============================================================
# Handlers nommes : Reseau
# ============================================================

function Get-HandlerState_NetworkNagle {
    $base = 'HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters\Interfaces'
    if (-not (Test-Path $base)) { return 'off' }
    $ifaces = Get-ChildItem $base -ErrorAction SilentlyContinue
    foreach ($i in $ifaces) {
        $v = Get-RegValue -Path $i.PSPath -Name 'TcpAckFrequency'
        if ("$v" -eq '1') { return 'on' }
    }
    return 'off'
}

function Set-HandlerState_NetworkNagle {
    param([bool]$Enabled)
    $base = 'HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters\Interfaces'
    $ifaces = Get-ChildItem $base -ErrorAction SilentlyContinue
    foreach ($i in $ifaces) {
        if ($Enabled) {
            Set-RegValue -Path $i.PSPath -Name 'TcpAckFrequency' -Value 1 -Type DWord
            Set-RegValue -Path $i.PSPath -Name 'TCPNoDelay' -Value 1 -Type DWord
        } else {
            Remove-RegValue -Path $i.PSPath -Name 'TcpAckFrequency'
            Remove-RegValue -Path $i.PSPath -Name 'TCPNoDelay'
        }
    }
    Write-EngineLog "Nagle -> Enabled=$Enabled sur $(@($ifaces).Count) interface(s)" 'OK'
}

function Get-HandlerState_NetworkRSS {
    $adapters = Get-NetCim 'MSFT_NetAdapterRssSettingData'
    if (-not $adapters) { return 'unknown' }
    foreach ($a in $adapters) { if ($a.Enabled) { return 'on' } }
    return 'off'
}

function Set-HandlerState_NetworkRSS {
    param([bool]$Enabled)
    $adapters = Get-NetAdapter -Physical -ErrorAction SilentlyContinue
    if (-not $adapters) { throw 'Aucun adaptateur reseau physique detecte.' }
    $successCount = 0
    foreach ($a in $adapters) {
        try {
            if ($Enabled) { Enable-NetAdapterRss -Name $a.Name -ErrorAction Stop }
            else { Disable-NetAdapterRss -Name $a.Name -ErrorAction Stop }
            $successCount++
        } catch {
            Write-EngineLog "RSS: echec sur $($a.Name): $($_.Exception.Message)" 'WARN'
        }
    }
    Write-EngineLog "RSS -> Enabled=$Enabled ($successCount/$(@($adapters).Count) adaptateur(s))" 'OK'
    if ($Enabled -and $successCount -eq 0) {
        throw 'Le pilote de cette carte reseau ne prend pas en charge le RSS (Receive Side Scaling) : aucune propriete RSS exposee par le pilote. Limitation materielle/pilote, pas un bug de l''application.'
    }
}

function Get-HandlerState_NetworkEEE {
    $props = Get-NetCim 'MSFT_NetAdapterAdvancedPropertySettingData' | Where-Object { $_.DisplayName -like '*Energy Efficient*' }
    if (-not $props) { return 'unknown' }
    foreach ($p in $props) { if ($p.DisplayValue -notmatch 'Disabled|Off|Desactive') { return 'off' } }
    return 'on'
}

function Set-HandlerState_NetworkEEE {
    param([bool]$Enabled)
    $props = Get-NetAdapterAdvancedProperty -DisplayName '*Energy Efficient*' -ErrorAction SilentlyContinue
    if (-not $props) { return }
    if ($Enabled) {
        $captured = @()
        foreach ($p in $props) {
            $captured += [PSCustomObject]@{ AdapterName = $p.Name; DisplayName = $p.DisplayName; OriginalValue = $p.DisplayValue }
            try { Set-NetAdapterAdvancedProperty -Name $p.Name -DisplayName $p.DisplayName -DisplayValue 'Disabled' -ErrorAction SilentlyContinue } catch {}
        }
        Save-EngineState 'network-eee' $captured
        Write-EngineLog "EEE desactive sur $(@($props).Count) propriete(s)" 'OK'
    } else {
        $state = Get-EngineState 'network-eee'
        foreach ($p in $props) {
            $original = $null
            if ($state) { $original = ($state | Where-Object { $_.AdapterName -eq $p.Name -and $_.DisplayName -eq $p.DisplayName }).OriginalValue }
            $restoreValue = if ($original) { $original } else { 'Enabled' }
            try { Set-NetAdapterAdvancedProperty -Name $p.Name -DisplayName $p.DisplayName -DisplayValue $restoreValue -ErrorAction SilentlyContinue } catch {}
        }
        Write-EngineLog 'EEE restaure a son etat original' 'OK'
    }
}

function Get-HandlerState_NetworkIPv6Disable {
    $bindings = Get-NetCim 'MSFT_NetAdapterBindingSettingData' | Where-Object { $_.ComponentID -eq 'ms_tcpip6' }
    if (-not $bindings) { return 'unknown' }
    $anyEnabled = $bindings | Where-Object { $_.Enabled }
    if ($anyEnabled) { return 'off' }
    return 'on'
}

function Set-HandlerState_NetworkIPv6Disable {
    param([bool]$Enabled)
    $bindings = Get-NetAdapterBinding -ComponentID ms_tcpip6 -ErrorAction SilentlyContinue
    foreach ($b in $bindings) {
        try {
            if ($Enabled) { Disable-NetAdapterBinding -Name $b.Name -ComponentID ms_tcpip6 -ErrorAction SilentlyContinue }
            else { Enable-NetAdapterBinding -Name $b.Name -ComponentID ms_tcpip6 -ErrorAction SilentlyContinue }
        } catch {
            Write-EngineLog "IPv6: echec sur $($b.Name): $($_.Exception.Message)" 'WARN'
        }
    }
    Write-EngineLog "IPv6 desactive -> Enabled=$Enabled sur $(@($bindings).Count) interface(s)" 'OK'
}

function Get-HandlerState_NetworkPowerManagementDisable {
    $adapters = Get-NetCim 'MSFT_NetAdapterPowerManagementSettingData'
    if (-not $adapters) { return 'unknown' }
    # Valeur brute : 0 non pris en charge, 1 desactive, 2 active, 3 inactif.
    $anyAllowed = $adapters | Where-Object { $_.AllowComputerToTurnOffDevice -eq 2 }
    if ($anyAllowed) { return 'off' }
    return 'on'
}

function Set-HandlerState_NetworkPowerManagementDisable {
    param([bool]$Enabled)
    $adapters = Get-NetAdapterPowerManagement -ErrorAction SilentlyContinue
    if (-not $adapters) { throw 'Ce pilote de carte reseau ne prend pas en charge la gestion d''energie NDIS (aucune propriete exposee). Limitation materielle/pilote, pas un bug de l''application.' }
    $value = if ($Enabled) { 'Disabled' } else { 'Enabled' }
    $successCount = 0
    foreach ($a in $adapters) {
        try {
            Set-NetAdapterPowerManagement -Name $a.Name -AllowComputerToTurnOffDevice $value -ErrorAction Stop
            $successCount++
        } catch {
            Write-EngineLog "Gestion energie reseau: echec sur $($a.Name): $($_.Exception.Message)" 'WARN'
        }
    }
    Write-EngineLog "Gestion d'energie carte reseau -> Enabled(desactivee)=$Enabled ($successCount/$(@($adapters).Count) adaptateur(s))" 'OK'
    if ($successCount -eq 0) {
        throw 'Impossible de modifier la gestion d''energie de cette carte reseau (echec sur tous les adaptateurs).'
    }
}

function Get-MsiTargetNetworkDevices {
    return @(Get-PresentDevices | Where-Object { $_.Class -eq 'Net' })
}

function Get-HandlerState_MsiModeNetwork {
    $devices = Get-MsiTargetNetworkDevices
    if (@($devices).Count -eq 0) { return 'unknown' }
    foreach ($d in $devices) {
        $path = "HKLM:\SYSTEM\CurrentControlSet\Enum\$($d.InstanceId)\Device Parameters\Interrupt Management\MessageSignaledInterruptProperties"
        $v = Get-RegValue -Path $path -Name 'MSISupported'
        if ("$v" -ne '1') { return 'off' }
    }
    return 'on'
}

function Set-HandlerState_MsiModeNetwork {
    param([bool]$Enabled)
    $devices = Get-MsiTargetNetworkDevices
    $value = if ($Enabled) { 1 } else { 0 }
    foreach ($d in $devices) {
        $path = "HKLM:\SYSTEM\CurrentControlSet\Enum\$($d.InstanceId)\Device Parameters\Interrupt Management\MessageSignaledInterruptProperties"
        if (Test-Path $path) {
            Backup-RegistryKey -KeyPath $path -BackupName "msi-net-$($d.InstanceId -replace '[\\\/]','_')" | Out-Null
            Set-RegValue -Path $path -Name 'MSISupported' -Value $value -Type DWord
        }
    }
    Write-EngineLog "MSI Mode reseau -> Enabled=$Enabled sur $(@($devices).Count) peripherique(s)" 'OK'
}

# --- DNS : plusieurs fournisseurs exclusifs (dns-fast = Cloudflare, dns-google, dns-quad9) ---
# Les serveurs d'origine sont memorises UNE fois par interface dans l'etat 'dns-original' et
# ne sont jamais ecrases par un autre fournisseur de la liste : passer de Cloudflare a Google
# puis tout desactiver doit ramener au DNS d'avant, pas a Cloudflare.

$Script:DnsProviders = [ordered]@{
    cloudflare = @('1.1.1.1', '1.0.0.1')
    google     = @('8.8.8.8', '8.8.4.4')
    quad9      = @('9.9.9.9', '149.112.112.112')
}

function Get-DnsKey {
    param($Servers)
    return ((@($Servers) | Sort-Object) -join ',')
}

function Test-DnsIsKnownProvider {
    param($Servers)
    $key = Get-DnsKey $Servers
    foreach ($p in $Script:DnsProviders.Values) { if ((Get-DnsKey $p) -eq $key) { return $true } }
    return $false
}

function Get-DnsProviderState {
    param([string[]]$Servers)
    $adapters = @(Get-PhysicalAdapters)
    if (-not $adapters) { return 'unknown' }
    $wanted = Get-DnsKey $Servers
    $all = $true
    $any = $false
    foreach ($a in $adapters) {
        $current = @(Get-CurrentDnsServers $a.InterfaceIndex)
        if ($current.Count -eq 0) { continue }
        $any = $true
        if ((Get-DnsKey $current) -ne $wanted) { $all = $false }
    }
    if (-not $any) { return 'unknown' }
    if ($all) { return 'on' }
    return 'off'
}

function Set-DnsProviderState {
    param([string[]]$Servers, [bool]$Enabled, [string]$Label)
    $adapters = @(Get-NetAdapter -Physical -ErrorAction SilentlyContinue)
    if (-not $adapters) { throw 'Aucun adaptateur reseau physique detecte.' }
    $originals = @{}
    foreach ($src in @((Get-EngineState 'dns-original'), (Get-EngineState 'dns-fast'))) {
        foreach ($o in @($src)) {
            if ($o -and $null -ne $o.IfIndex -and -not $originals.ContainsKey([string]$o.IfIndex)) { $originals[[string]$o.IfIndex] = @($o.OriginalServers) }
        }
    }
    $failures = 0
    if ($Enabled) {
        foreach ($a in $adapters) {
            $current = Get-DnsClientServerAddress -InterfaceIndex $a.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue
            # On memorise les serveurs saisis en dur, pas ceux recus par DHCP : les reecrire
            # ensuite les figerait.
            $servers = @(Get-StaticDnsServers $a.InterfaceGuid)
            if (-not (Test-DnsIsKnownProvider $current.ServerAddresses)) { $originals[[string]$a.ifIndex] = $servers }
            try { Set-DnsClientServerAddress -InterfaceIndex $a.ifIndex -ServerAddresses $Servers -ErrorAction Stop }
            catch { $failures++; Write-EngineLog "DNS $Label : echec sur $($a.Name): $($_.Exception.Message)" 'WARN' }
        }
        $saved = @(); foreach ($k in $originals.Keys) { $saved += [PSCustomObject]@{ IfIndex = [int]$k; OriginalServers = @($originals[$k]) } }
        Save-EngineState 'dns-original' $saved
        Write-EngineLog "DNS $Label applique sur $(@($adapters).Count) interface(s)" 'OK'
    } else {
        $wanted = Get-DnsKey $Servers
        foreach ($a in $adapters) {
            $current = Get-DnsClientServerAddress -InterfaceIndex $a.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue
            # On ne touche pas une interface reglee sur un autre DNS que celui qu'on desactive.
            if ((Get-DnsKey $current.ServerAddresses) -ne $wanted) { continue }
            $original = $originals[[string]$a.ifIndex]
            try {
                if ($original -and @($original).Count -gt 0 -and -not (Test-DnsIsKnownProvider $original)) {
                    Set-DnsClientServerAddress -InterfaceIndex $a.ifIndex -ServerAddresses $original -ErrorAction Stop
                } else {
                    Set-DnsClientServerAddress -InterfaceIndex $a.ifIndex -ResetServerAddresses -ErrorAction Stop
                }
            } catch { $failures++; Write-EngineLog "DNS restauration: echec sur $($a.Name): $($_.Exception.Message)" 'WARN' }
        }
        Write-EngineLog "DNS $Label desactive (DNS d'origine / DHCP)" 'OK'
    }
    if ($failures -gt 0) { throw "Le DNS n'a pas pu etre modifie sur $failures interface(s) (voir le journal)." }
}

function Get-HandlerState_DnsFast { return (Get-DnsProviderState -Servers $Script:DnsProviders.cloudflare) }
function Set-HandlerState_DnsFast { param([bool]$Enabled) Set-DnsProviderState -Servers $Script:DnsProviders.cloudflare -Enabled $Enabled -Label 'Cloudflare' }

function Get-HandlerState_DnsGoogle { return (Get-DnsProviderState -Servers $Script:DnsProviders.google) }
function Set-HandlerState_DnsGoogle { param([bool]$Enabled) Set-DnsProviderState -Servers $Script:DnsProviders.google -Enabled $Enabled -Label 'Google' }

function Get-HandlerState_DnsQuad9 { return (Get-DnsProviderState -Servers $Script:DnsProviders.quad9) }
function Set-HandlerState_DnsQuad9 { param([bool]$Enabled) Set-DnsProviderState -Servers $Script:DnsProviders.quad9 -Enabled $Enabled -Label 'Quad9' }

# --- TCP : Receive Segment Coalescing (regroupement des segments recus) ---

function Get-HandlerState_TcpRscDisable {
    $s = Get-NetCim 'MSFT_NetOffloadGlobalSetting' | Select-Object -First 1
    if (-not $s -or $null -eq $s.ReceiveSegmentCoalescing) { return 'unknown' }
    # Valeur brute : 0 desactive, 1 active.
    if ([int]$s.ReceiveSegmentCoalescing -eq 0) { return 'on' }
    return 'off'
}

function Set-HandlerState_TcpRscDisable {
    param([bool]$Enabled)
    $value = if ($Enabled) { 'Disabled' } else { 'Enabled' }
    Set-NetOffloadGlobalSetting -ReceiveSegmentCoalescing $value -ErrorAction Stop
    Write-EngineLog "TCP RSC -> $value" 'OK'
}

# ============================================================
# Handlers nommes : Affichage
# ============================================================

function Get-MsiTargetDevices {
    $gpu = Get-PresentDevices | Where-Object { $_.Class -eq 'Display' }
    $usb = Get-PresentDevices | Where-Object { $_.Class -eq 'USB' -and $_.FriendlyName -match 'Host Controller' }
    return @($gpu) + @($usb)
}

function Get-HandlerState_MsiModeGpuUsb {
    $devices = Get-MsiTargetDevices
    if (@($devices).Count -eq 0) { return 'unknown' }
    foreach ($d in $devices) {
        $path = "HKLM:\SYSTEM\CurrentControlSet\Enum\$($d.InstanceId)\Device Parameters\Interrupt Management\MessageSignaledInterruptProperties"
        $v = Get-RegValue -Path $path -Name 'MSISupported'
        if ("$v" -ne '1') { return 'off' }
    }
    return 'on'
}

function Set-HandlerState_MsiModeGpuUsb {
    param([bool]$Enabled)
    $devices = Get-MsiTargetDevices
    $value = if ($Enabled) { 1 } else { 0 }
    foreach ($d in $devices) {
        $path = "HKLM:\SYSTEM\CurrentControlSet\Enum\$($d.InstanceId)\Device Parameters\Interrupt Management\MessageSignaledInterruptProperties"
        if (Test-Path $path) {
            Backup-RegistryKey -KeyPath $path -BackupName "msi-$($d.InstanceId -replace '[\\\/]','_')" | Out-Null
            Set-RegValue -Path $path -Name 'MSISupported' -Value $value -Type DWord
        }
    }
    Write-EngineLog "MSI Mode -> Enabled=$Enabled sur $(@($devices).Count) peripherique(s)" 'OK'
}

function Get-HandlerState_VisualEffectsPerf {
    $v = Get-RegValue -Path 'HKCU:\Control Panel\Desktop\WindowMetrics' -Name 'MinAnimate'
    if ("$v" -eq '0') { return 'on' }
    return 'off'
}

function Set-HandlerState_VisualEffectsPerf {
    param([bool]$Enabled)
    if ($Enabled) {
        Set-RegValue -Path 'HKCU:\Control Panel\Desktop\WindowMetrics' -Name 'MinAnimate' -Value '0' -Type String
        Set-RegValue -Path 'HKCU:\Control Panel\Desktop' -Name 'MenuShowDelay' -Value '0' -Type String
        Set-RegValue -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced' -Name 'TaskbarAnimations' -Value 0 -Type DWord
        Set-RegValue -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced' -Name 'ListviewAlphaSelect' -Value 0 -Type DWord
        Set-RegValue -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\VisualEffects' -Name 'VisualFXSetting' -Value 3 -Type DWord
    } else {
        Set-RegValue -Path 'HKCU:\Control Panel\Desktop\WindowMetrics' -Name 'MinAnimate' -Value '1' -Type String
        Set-RegValue -Path 'HKCU:\Control Panel\Desktop' -Name 'MenuShowDelay' -Value '400' -Type String
        Set-RegValue -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced' -Name 'TaskbarAnimations' -Value 1 -Type DWord
        Set-RegValue -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced' -Name 'ListviewAlphaSelect' -Value 1 -Type DWord
        Set-RegValue -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\VisualEffects' -Name 'VisualFXSetting' -Value 0 -Type DWord
    }
    Write-EngineLog "Effets visuels -> Enabled=$Enabled" 'OK'
}

# ============================================================
# Handlers nommes : Jeux
# ============================================================

function Get-HandlerState_GameDVROverlay {
    $v = Get-RegValue -Path 'HKCU:\System\GameConfigStore' -Name 'GameDVR_Enabled'
    if ("$v" -eq '0') { return 'on' }
    return 'off'
}

function Set-HandlerState_GameDVROverlay {
    param([bool]$Enabled)
    $dvrValue = if ($Enabled) { 0 } else { 1 }
    Set-RegValue -Path 'HKCU:\System\GameConfigStore' -Name 'GameDVR_Enabled' -Value $dvrValue -Type DWord
    Set-RegValue -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\GameDVR' -Name 'AppCaptureEnabled' -Value $dvrValue -Type DWord
    if ($Enabled) {
        Set-RegValue -Path 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\GameDVR' -Name 'AllowGameDVR' -Value 0 -Type DWord
    } else {
        Remove-RegValue -Path 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\GameDVR' -Name 'AllowGameDVR'
    }
    Write-EngineLog "GameDVR/overlay -> Enabled(desactive)=$Enabled" 'OK'
}

# ============================================================
# Handlers nommes : Confidentialite
# ============================================================

function Get-HandlerState_WidgetsCopilotBing {
    $v = Get-RegValue -Path 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\Windows Feeds' -Name 'EnableFeeds'
    if ("$v" -eq '0') { return 'on' }
    return 'off'
}

function Set-HandlerState_WidgetsCopilotBing {
    param([bool]$Enabled)
    $advPath = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced'
    if ($Enabled) {
        $captured = @{
            TaskbarDa = Get-RegValue -Path $advPath -Name 'TaskbarDa'
            ShowCopilotButton = Get-RegValue -Path $advPath -Name 'ShowCopilotButton'
        }
        Save-EngineState 'widgets-copilot-bing' $captured
        Set-RegValue -Path 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\Windows Feeds' -Name 'EnableFeeds' -Value 0 -Type DWord
        Set-RegValue -Path 'HKCU:\Software\Policies\Microsoft\Windows\WindowsCopilot' -Name 'TurnOffWindowsCopilot' -Value 1 -Type DWord
        Set-RegValue -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Search' -Name 'BingSearchEnabled' -Value 0 -Type DWord
        Set-RegValue -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Search' -Name 'CortanaConsent' -Value 0 -Type DWord
        Set-RegValue -Path $advPath -Name 'TaskbarDa' -Value 0 -Type DWord
        Set-RegValue -Path $advPath -Name 'ShowCopilotButton' -Value 0 -Type DWord
    } else {
        Remove-RegValue -Path 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\Windows Feeds' -Name 'EnableFeeds'
        Remove-RegValue -Path 'HKCU:\Software\Policies\Microsoft\Windows\WindowsCopilot' -Name 'TurnOffWindowsCopilot'
        Remove-RegValue -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Search' -Name 'BingSearchEnabled'
        Remove-RegValue -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Search' -Name 'CortanaConsent'
        $prev = Get-EngineState 'widgets-copilot-bing'
        $taskbarDaRestore = if ($prev -and $null -ne $prev.TaskbarDa) { $prev.TaskbarDa } else { 1 }
        $copilotBtnRestore = if ($prev -and $null -ne $prev.ShowCopilotButton) { $prev.ShowCopilotButton } else { 1 }
        Set-RegValue -Path $advPath -Name 'TaskbarDa' -Value $taskbarDaRestore -Type DWord
        Set-RegValue -Path $advPath -Name 'ShowCopilotButton' -Value $copilotBtnRestore -Type DWord
    }
    Write-EngineLog "Widgets/Copilot/Bing -> Enabled=$Enabled" 'OK'
}

$Script:TelemetryTasks = @(
    '\Microsoft\Windows\Application Experience\Microsoft Compatibility Appraiser',
    '\Microsoft\Windows\Application Experience\ProgramDataUpdater',
    '\Microsoft\Windows\Customer Experience Improvement Program\Consolidator',
    '\Microsoft\Windows\Customer Experience Improvement Program\UsbCeip',
    '\Microsoft\Windows\Feedback\Siuf\DmClient',
    '\Microsoft\Windows\Feedback\Siuf\DmClientOnScenarioDownload'
)

function Get-HandlerState_ScheduledTasksTelemetry {
    $found = 0
    $disabled = 0
    try {
        $scheduler = New-Object -ComObject Schedule.Service
        $scheduler.Connect()
    } catch {
        Write-EngineLog "Planificateur de taches inaccessible: $($_.Exception.Message)" 'WARN'
        return 'unknown'
    }
    foreach ($t in $Script:TelemetryTasks) {
        # GetTask leve une exception si la tache n'existe pas sur ce PC.
        try { $task = $scheduler.GetFolder((Split-Path $t -Parent)).GetTask((Split-Path $t -Leaf)) }
        catch { continue }
        $found++
        if ([int]$task.State -eq 1) { $disabled++ }   # 1 = desactivee
    }
    if ($found -eq 0) { return 'unknown' }
    if ($disabled -eq $found) { return 'on' }
    return 'off'
}

function Set-HandlerState_ScheduledTasksTelemetry {
    param([bool]$Enabled)
    foreach ($t in $Script:TelemetryTasks) {
        $taskPath = Split-Path $t -Parent
        $taskName = Split-Path $t -Leaf
        $task = Get-ScheduledTask -TaskPath "$taskPath\" -TaskName $taskName -ErrorAction SilentlyContinue
        if (-not $task) { continue }
        try {
            if ($Enabled) { Disable-ScheduledTask -InputObject $task | Out-Null }
            else { Enable-ScheduledTask -InputObject $task | Out-Null }
        } catch {
            Write-EngineLog "Tache '$t': $($_.Exception.Message)" 'WARN'
        }
    }
    Write-EngineLog "Taches telemetrie -> Desactivees=$Enabled" 'OK'
}

function Get-HandlerState_StartMenuSuggestionsDisable {
    $v = Get-RegValue -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager' -Name 'SystemPaneSuggestionsEnabled'
    if ("$v" -eq '0') { return 'on' }
    return 'off'
}

function Set-HandlerState_StartMenuSuggestionsDisable {
    param([bool]$Enabled)
    $path = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager'
    $names = @('SystemPaneSuggestionsEnabled', 'SubscribedContent-338388Enabled', 'SubscribedContent-338389Enabled', 'RotatingLockScreenEnabled', 'RotatingLockScreenOverlayEnabled')
    if ($Enabled) {
        $captured = @{}
        foreach ($n in $names) { $captured[$n] = Get-RegValue -Path $path -Name $n }
        Save-EngineState 'start-menu-suggestions-disable' $captured
        foreach ($n in $names) { Set-RegValue -Path $path -Name $n -Value 0 -Type DWord }
    } else {
        $prev = Get-EngineState 'start-menu-suggestions-disable'
        foreach ($n in $names) {
            $restore = if ($prev -and $null -ne $prev.$n) { $prev.$n } else { 1 }
            Set-RegValue -Path $path -Name $n -Value $restore -Type DWord
        }
    }
    Write-EngineLog "Suggestions Start Menu/verrouillage -> Enabled(desactivees)=$Enabled" 'OK'
}

# Historique d'activite (Timeline) : stoppe la collecte, la publication et l'envoi cloud.
$Script:ActivityHistoryPath = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\System'
$Script:ActivityHistoryValues = [ordered]@{ EnableActivityFeed = 0; PublishUserActivities = 0; UploadUserActivities = 0 }

function Get-HandlerState_ActivityHistoryDisable {
    if (Test-RegValueGroup -Path $Script:ActivityHistoryPath -Values $Script:ActivityHistoryValues) { return 'on' }
    return 'off'
}

function Set-HandlerState_ActivityHistoryDisable {
    param([bool]$Enabled)
    Set-RegValueGroup -Path $Script:ActivityHistoryPath -Values $Script:ActivityHistoryValues -Enabled $Enabled -BackupName 'activity-history-disable'
    Write-EngineLog "Historique d'activite -> Enabled(desactive)=$Enabled" 'OK'
}

# Edge : pas de pre-chargement au demarrage de Windows, pas de processus residents apres fermeture.
# Ces deux strategies font afficher "Gere par votre organisation" dans Edge (effet purement cosmetique).
$Script:EdgePolicyPath = 'HKLM:\SOFTWARE\Policies\Microsoft\Edge'
$Script:EdgeBackgroundValues = [ordered]@{ StartupBoostEnabled = 0; BackgroundModeEnabled = 0 }

function Get-HandlerState_EdgeBackgroundDisable {
    if (Test-RegValueGroup -Path $Script:EdgePolicyPath -Values $Script:EdgeBackgroundValues) { return 'on' }
    return 'off'
}

function Set-HandlerState_EdgeBackgroundDisable {
    param([bool]$Enabled)
    Set-RegValueGroup -Path $Script:EdgePolicyPath -Values $Script:EdgeBackgroundValues -Enabled $Enabled -BackupName 'edge-background-disable'
    Write-EngineLog "Edge demarrage/arriere-plan -> Enabled(desactive)=$Enabled" 'OK'
}

# ============================================================
# Handlers nommes : Services (MMCSS)
# ============================================================

function Get-HandlerState_MMCSSGamesPriority {
    $v = Get-RegValue -Path 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile' -Name 'SystemResponsiveness'
    if ("$v" -eq '10') { return 'on' }
    return 'off'
}

function Set-HandlerState_MMCSSGamesPriority {
    param([bool]$Enabled)
    $tasksPath = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile\Tasks\Games'
    if ($Enabled) {
        Set-RegValue -Path 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile' -Name 'SystemResponsiveness' -Value 10 -Type DWord
        Set-RegValue -Path $tasksPath -Name 'GPU Priority' -Value 8 -Type DWord
        Set-RegValue -Path $tasksPath -Name 'Priority' -Value 6 -Type DWord
        Set-RegValue -Path $tasksPath -Name 'Scheduling Category' -Value 'High' -Type String
        Set-RegValue -Path $tasksPath -Name 'SFIO Priority' -Value 'High' -Type String
    } else {
        Set-RegValue -Path 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile' -Name 'SystemResponsiveness' -Value 20 -Type DWord
        Set-RegValue -Path $tasksPath -Name 'GPU Priority' -Value 8 -Type DWord
        Set-RegValue -Path $tasksPath -Name 'Priority' -Value 2 -Type DWord
        Set-RegValue -Path $tasksPath -Name 'Scheduling Category' -Value 'Medium' -Type String
        Set-RegValue -Path $tasksPath -Name 'SFIO Priority' -Value 'Normal' -Type String
    }
    Write-EngineLog "MMCSS jeux -> Enabled=$Enabled" 'OK'
}

# ============================================================
# Handlers nommes : Demarrage
# ============================================================

function Get-HandlerState_ShutdownTimeoutsReduce {
    $v = Get-RegValue -Path 'HKCU:\Control Panel\Desktop' -Name 'HungAppTimeout'
    if ("$v" -eq '1000') { return 'on' }
    return 'off'
}

function Set-HandlerState_ShutdownTimeoutsReduce {
    param([bool]$Enabled)
    Backup-RegistryKey -KeyPath 'HKLM:\SYSTEM\CurrentControlSet\Control' -BackupName 'shutdown-timeouts-reduce-hklm' | Out-Null
    Backup-RegistryKey -KeyPath 'HKCU:\Control Panel\Desktop' -BackupName 'shutdown-timeouts-reduce-hkcu' | Out-Null
    if ($Enabled) {
        Set-RegValue -Path 'HKLM:\SYSTEM\CurrentControlSet\Control' -Name 'WaitToKillServiceTimeout' -Value '2000' -Type String
        Set-RegValue -Path 'HKCU:\Control Panel\Desktop' -Name 'HungAppTimeout' -Value '1000' -Type String
        Set-RegValue -Path 'HKCU:\Control Panel\Desktop' -Name 'WaitToKillAppTimeout' -Value '2000' -Type String
        Set-RegValue -Path 'HKCU:\Control Panel\Desktop' -Name 'AutoEndTasks' -Value '1' -Type String
    } else {
        Set-RegValue -Path 'HKLM:\SYSTEM\CurrentControlSet\Control' -Name 'WaitToKillServiceTimeout' -Value '5000' -Type String
        Set-RegValue -Path 'HKCU:\Control Panel\Desktop' -Name 'HungAppTimeout' -Value '5000' -Type String
        Set-RegValue -Path 'HKCU:\Control Panel\Desktop' -Name 'WaitToKillAppTimeout' -Value '5000' -Type String
        Set-RegValue -Path 'HKCU:\Control Panel\Desktop' -Name 'AutoEndTasks' -Value '0' -Type String
    }
    Write-EngineLog "Delais d'arret -> Enabled=$Enabled" 'OK'
}

function Get-HandlerState_SvchostSplitDynamic {
    $v = Get-RegValue -Path 'HKLM:\SYSTEM\CurrentControlSet\Control' -Name 'SvcHostSplitThresholdInKB'
    if ($null -eq $v) { return 'off' }
    return 'on'
}

function Set-HandlerState_SvchostSplitDynamic {
    param([bool]$Enabled)
    if ($Enabled) {
        $ramKb = [int64]((Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory / 1KB)
        $threshold = [int64]($ramKb * 2)
        if ($threshold -gt [int32]::MaxValue) { $threshold = [int32]::MaxValue }
        Backup-RegistryKey -KeyPath 'HKLM:\SYSTEM\CurrentControlSet\Control' -BackupName 'svchost-split-dynamic' | Out-Null
        Set-RegValue -Path 'HKLM:\SYSTEM\CurrentControlSet\Control' -Name 'SvcHostSplitThresholdInKB' -Value ([int32]$threshold) -Type DWord
        Write-EngineLog "SvcHostSplitThresholdInKB -> $threshold (RAM detectee: $ramKb KB, fusion forcee)" 'OK'
    } else {
        Remove-RegValue -Path 'HKLM:\SYSTEM\CurrentControlSet\Control' -Name 'SvcHostSplitThresholdInKB'
        Write-EngineLog 'SvcHostSplitThresholdInKB retire (comportement Windows par defaut)' 'OK'
    }
}

# ============================================================
# Handlers nommes : Audio
# ============================================================

function Get-HandlerState_MmcssAudioPriority {
    $v = Get-RegValue -Path 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile\Tasks\Audio' -Name 'Priority'
    if ("$v" -eq '8') { return 'on' }
    return 'off'
}

function Set-HandlerState_MmcssAudioPriority {
    param([bool]$Enabled)
    $audioPath = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile\Tasks\Audio'
    $proAudioPath = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile\Tasks\Pro Audio'
    if ($Enabled) {
        foreach ($p in @($audioPath, $proAudioPath)) {
            Set-RegValue -Path $p -Name 'Priority' -Value 8 -Type DWord
            Set-RegValue -Path $p -Name 'Scheduling Category' -Value 'High' -Type String
            Set-RegValue -Path $p -Name 'SFIO Priority' -Value 'High' -Type String
        }
    } else {
        foreach ($p in @($audioPath, $proAudioPath)) {
            Set-RegValue -Path $p -Name 'Priority' -Value 6 -Type DWord
            Set-RegValue -Path $p -Name 'Scheduling Category' -Value 'Medium' -Type String
            Set-RegValue -Path $p -Name 'SFIO Priority' -Value 'Normal' -Type String
        }
    }
    Write-EngineLog "Priorite MMCSS Audio/Pro Audio -> Enabled=$Enabled" 'OK'
}

$Script:AudioRenderPath = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\MMDevices\Audio\Render'
$Script:PkeyFriendlyName = '{a45c254e-df1c-4efd-8020-67d146a850e0},14'
$Script:PkeyDisableSysFx = '{1da5d803-d492-4edd-8c23-e0c0ffee7f0e},5'

function Invoke-ListAudioDevices {
    $result = @()
    if (-not (Test-Path $Script:AudioRenderPath)) { return ,$result }
    $deviceKeys = Get-ChildItem -Path $Script:AudioRenderPath -ErrorAction SilentlyContinue
    foreach ($dk in $deviceKeys) {
        $guid = $dk.PSChildName
        $propsPath = Join-Path $dk.PSPath 'Properties'
        $name = Get-RegValue -Path $propsPath -Name $Script:PkeyFriendlyName
        if (-not $name) { $name = $guid }
        $fxPath = Join-Path $dk.PSPath 'FxProperties'
        $disabledVal = Get-RegValue -Path $fxPath -Name $Script:PkeyDisableSysFx
        $disabled = ("$disabledVal" -eq '1')
        $result += [PSCustomObject]@{ id = $guid; name = "$name"; enhancementsDisabled = $disabled }
    }
    return ,$result
}

function Invoke-SetAudioDeviceEffects {
    param($Payload)
    $fxPath = Join-Path $Script:AudioRenderPath "$($Payload.deviceId)\FxProperties"
    if (-not (Test-Path $fxPath)) { New-Item -Path $fxPath -Force | Out-Null }
    Backup-RegistryKey -KeyPath $fxPath -BackupName "audio-fx-$($Payload.deviceId)" | Out-Null
    $value = if ($Payload.disabled) { 1 } else { 0 }
    Set-RegValue -Path $fxPath -Name $Script:PkeyDisableSysFx -Value $value -Type DWord
    Write-EngineLog "Ameliorations audio peripherique $($Payload.deviceId) -> disabled=$($Payload.disabled)" 'OK'
}

# ============================================================
# Handlers nommes : Peripheriques
# ============================================================

# Raccourcis d'accessibilite (Touches remanentes = Maj x5, Touches filtrantes = Maj droite 8 s,
# Touches bascule = Verr Num 5 s) : on coupe uniquement le RACCOURCI CLAVIER (bit 0x04 de Flags,
# HOTKEYACTIVE), pas la fonction elle-meme, qui reste activable depuis les Parametres.
# Valeurs par defaut de Windows : 510 / 126 / 62.
$Script:AccessibilityHotkeys = @(
    @{ Path = 'HKCU:\Control Panel\Accessibility\StickyKeys';        Default = 510 },
    @{ Path = 'HKCU:\Control Panel\Accessibility\Keyboard Response'; Default = 126 },
    @{ Path = 'HKCU:\Control Panel\Accessibility\ToggleKeys';        Default = 62 }
)

function Get-AccessibilityFlags {
    param($Item)
    $raw = Get-RegValue -Path $Item.Path -Name 'Flags'
    $flags = 0
    if ($null -eq $raw -or -not [int]::TryParse("$raw", [ref]$flags)) { return [int]$Item.Default }
    return $flags
}

function Get-HandlerState_AccessibilityShortcutsDisable {
    foreach ($item in $Script:AccessibilityHotkeys) {
        if (((Get-AccessibilityFlags $item) -band 4) -ne 0) { return 'off' }
    }
    return 'on'
}

function Set-HandlerState_AccessibilityShortcutsDisable {
    param([bool]$Enabled)
    foreach ($item in $Script:AccessibilityHotkeys) {
        $flags = Get-AccessibilityFlags $item
        $new = if ($Enabled) { $flags -band (-bnot 4) } else { $flags -bor 4 }
        Set-RegValue -Path $item.Path -Name 'Flags' -Value "$new" -Type String
    }
    Write-EngineLog "Raccourcis d'accessibilite clavier -> Enabled(desactives)=$Enabled" 'OK'
}

function Get-HandlerState_MouseAccelerationDisable {
    $v = Get-RegValue -Path 'HKCU:\Control Panel\Mouse' -Name 'MouseSpeed'
    if ("$v" -eq '0') { return 'on' }
    return 'off'
}

function Set-HandlerState_MouseAccelerationDisable {
    param([bool]$Enabled)
    $path = 'HKCU:\Control Panel\Mouse'
    if ($Enabled) {
        Set-RegValue -Path $path -Name 'MouseSpeed' -Value '0' -Type String
        Set-RegValue -Path $path -Name 'MouseThreshold1' -Value '0' -Type String
        Set-RegValue -Path $path -Name 'MouseThreshold2' -Value '0' -Type String
    } else {
        Set-RegValue -Path $path -Name 'MouseSpeed' -Value '1' -Type String
        Set-RegValue -Path $path -Name 'MouseThreshold1' -Value '6' -Type String
        Set-RegValue -Path $path -Name 'MouseThreshold2' -Value '10' -Type String
    }
    Write-EngineLog "Acceleration souris -> Enabled(desactivee)=$Enabled" 'OK'
}

function Get-HandlerState_UsbThreadPriority {
    $v = Get-RegValue -Path 'HKLM:\SYSTEM\CurrentControlSet\Services\USBXHCI\Parameters' -Name 'ThreadPriority'
    if ("$v" -eq '31') { return 'on' }
    return 'off'
}

function Set-HandlerState_UsbThreadPriority {
    param([bool]$Enabled)
    $paths = @(
        'HKLM:\SYSTEM\CurrentControlSet\Services\USBXHCI\Parameters',
        'HKLM:\SYSTEM\CurrentControlSet\Services\USBHUB3\Parameters'
    )
    foreach ($p in $paths) {
        if ($Enabled) {
            Set-RegValue -Path $p -Name 'ThreadPriority' -Value 31 -Type DWord
        } else {
            Remove-RegValue -Path $p -Name 'ThreadPriority'
        }
    }
    Write-EngineLog "Priorite des threads USB -> Enabled=$Enabled" 'OK'
}

# NB : la priorite de csrss.exe n'est plus un handler. Modifier PriorityClass a chaud est refuse
# par Windows 11 (processus protege) ; le tweak passe par Image File Execution Options\PerfOptions,
# lu par le noyau a la creation du processus (donc effet au prochain demarrage), comme searchindexer-priority-reduce.

# ============================================================
# Handlers nommes : Latence
# ============================================================

function Get-HandlerState_DynamicTickDisable {
    $state = Get-EngineState 'dynamic-tick-disable'
    if ($state -and $state.applied) { return 'on' }
    return 'off'
}

function Set-HandlerState_DynamicTickDisable {
    param([bool]$Enabled)
    if ($Enabled) {
        & bcdedit /set '{current}' disabledynamictick yes | Out-Null
        if ($LASTEXITCODE -ne 0) { throw 'bcdedit a refuse la modification de disabledynamictick (droits administrateur requis ?).' }
    } else {
        & bcdedit /deletevalue '{current}' disabledynamictick 2>&1 | Out-Null
    }
    Save-EngineState 'dynamic-tick-disable' @{ applied = $Enabled }
    Write-EngineLog "Dynamic Tick desactive -> Enabled=$Enabled (effectif au prochain redemarrage)" 'OK'
}

function Get-HandlerState_TscSyncPolicyEnhanced {
    $state = Get-EngineState 'tsc-sync-policy-enhanced'
    if ($state -and $state.applied) { return 'on' }
    return 'off'
}

function Set-HandlerState_TscSyncPolicyEnhanced {
    param([bool]$Enabled)
    if ($Enabled) {
        & bcdedit /set '{current}' tscsyncpolicy Enhanced | Out-Null
        if ($LASTEXITCODE -ne 0) { throw 'bcdedit a refuse la modification de tscsyncpolicy (droits administrateur requis ?).' }
    } else {
        & bcdedit /deletevalue '{current}' tscsyncpolicy 2>&1 | Out-Null
    }
    Save-EngineState 'tsc-sync-policy-enhanced' @{ applied = $Enabled }
    Write-EngineLog "TSC Sync Policy Enhanced -> Enabled=$Enabled (effectif au prochain redemarrage)" 'OK'
}

function Get-HandlerState_HpetDisable {
    $state = Get-EngineState 'hpet-disable'
    if ($state -and $state.applied) { return 'on' }
    return 'off'
}

function Set-HandlerState_HpetDisable {
    param([bool]$Enabled)
    & bcdedit /deletevalue '{current}' useplatformclock 2>&1 | Out-Null
    Save-EngineState 'hpet-disable' @{ applied = $Enabled }
    Write-EngineLog "HPET (useplatformclock) -> desactive=$Enabled (effectif au prochain redemarrage)" 'OK'
}

function Get-GpuIrqNumber {
    $gpu = Get-CimInstance Win32_PNPAllocatedResource -ErrorAction SilentlyContinue | Where-Object {
        $_.Antecedent -match 'Win32_IRQResource' -and $_.Dependent -match 'Win32_PNPEntity'
    }
    $displayDevices = Get-PnpDevice -Class Display -Status OK -ErrorAction SilentlyContinue
    foreach ($d in $displayDevices) {
        $match = $gpu | Where-Object { $_.Dependent -match [regex]::Escape($d.DeviceID) }
        if ($match) {
            $irqMatch = [regex]::Match($match.Antecedent, 'IRQNumber="(\d+)"')
            if ($irqMatch.Success) { return [int]$irqMatch.Groups[1].Value }
        }
    }
    return $null
}

function Get-HandlerState_IrqPriorityTuning {
    $v = Get-RegValue -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\PriorityControl' -Name 'IRQ8Priority'
    if ("$v" -eq '1') { return 'on' }
    return 'off'
}

function Set-HandlerState_IrqPriorityTuning {
    param([bool]$Enabled)
    $path = 'HKLM:\SYSTEM\CurrentControlSet\Control\PriorityControl'
    if ($Enabled) {
        Backup-RegistryKey -KeyPath $path -BackupName 'irq-priority-tuning' | Out-Null
        Set-RegValue -Path $path -Name 'IRQ8Priority' -Value 1 -Type DWord
        $gpuIrq = Get-GpuIrqNumber
        if ($gpuIrq) {
            Set-RegValue -Path $path -Name "IRQ${gpuIrq}Priority" -Value 2 -Type DWord
            Save-EngineState 'irq-priority-tuning' @{ gpuIrq = $gpuIrq }
            Write-EngineLog "Priorite IRQ8 (horloge) + IRQ$gpuIrq (GPU detecte) appliquee" 'OK'
        } else {
            Save-EngineState 'irq-priority-tuning' @{ gpuIrq = $null }
            Write-EngineLog 'Priorite IRQ8 appliquee ; IRQ GPU non detecte (MSI Mode actif ?), ignore' 'WARN'
        }
    } else {
        Remove-RegValue -Path $path -Name 'IRQ8Priority'
        $state = Get-EngineState 'irq-priority-tuning'
        if ($state -and $state.gpuIrq) {
            Remove-RegValue -Path $path -Name "IRQ$($state.gpuIrq)Priority"
        }
        Write-EngineLog 'Priorite IRQ retiree' 'OK'
    }
}

# ============================================================
# Handlers nommes : Productivite
# ============================================================

function Get-HandlerState_TaskbarMultiMonitorShowAll {
    $v = Get-RegValue -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced' -Name 'MMTaskbarEnabled'
    if ("$v" -eq '1') { return 'on' }
    return 'off'
}

function Set-HandlerState_TaskbarMultiMonitorShowAll {
    param([bool]$Enabled)
    $path = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced'
    if ($Enabled) {
        Set-RegValue -Path $path -Name 'MMTaskbarEnabled' -Value 1 -Type DWord
        Set-RegValue -Path $path -Name 'MMTaskbarMode' -Value 0 -Type DWord
        Set-RegValue -Path $path -Name 'MMTaskbarGlomLevel' -Value 0 -Type DWord
    } else {
        Set-RegValue -Path $path -Name 'MMTaskbarEnabled' -Value 0 -Type DWord
        Set-RegValue -Path $path -Name 'MMTaskbarMode' -Value 0 -Type DWord
        Set-RegValue -Path $path -Name 'MMTaskbarGlomLevel' -Value 0 -Type DWord
    }
    Write-EngineLog "Barre des taches multi-ecrans -> Enabled=$Enabled" 'OK'
}

# ============================================================
# Listes dynamiques : demarrage, debloat, preference GPU
# ============================================================

$Script:RunKeys = @(
    @{ Path = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'; Approved = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run'; Hive = 'HKCU' },
    @{ Path = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run'; Approved = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run'; Hive = 'HKLM' }
)

function Get-StartupApprovedEnabled {
    param([string]$ApprovedPath, [string]$Name)
    if (-not (Test-Path $ApprovedPath)) { return $true }
    $raw = Get-RegValue -Path $ApprovedPath -Name $Name
    if ($null -eq $raw) { return $true }
    if ($raw[0] -eq 3) { return $false }
    return $true
}

function Invoke-ListStartupApps {
    $result = @()
    foreach ($rk in $Script:RunKeys) {
        if (-not (Test-Path $rk.Path)) { continue }
        $props = Get-ItemProperty -Path $rk.Path -ErrorAction SilentlyContinue
        if (-not $props) { continue }
        foreach ($prop in $props.PSObject.Properties) {
            if ($prop.Name -like 'PS*') { continue }
            $enabled = Get-StartupApprovedEnabled -ApprovedPath $rk.Approved -Name $prop.Name
            $result += [PSCustomObject]@{ name = $prop.Name; command = "$($prop.Value)"; hive = $rk.Hive; enabled = $enabled }
        }
    }
    return ,$result
}

function Invoke-SetStartupApp {
    param($Payload)
    $rk = $Script:RunKeys | Where-Object { $_.Hive -eq $Payload.hive } | Select-Object -First 1
    if (-not $rk) { throw "Hive de demarrage inconnue: $($Payload.hive)" }
    if (-not (Test-Path $rk.Approved)) { New-Item -Path $rk.Approved -Force | Out-Null }
    $bytes = New-Object byte[] 12
    $bytes[0] = if ($Payload.enabled) { 2 } else { 3 }
    New-ItemProperty -Path $rk.Approved -Name $Payload.name -Value $bytes -PropertyType Binary -Force | Out-Null
    Write-EngineLog "Startup '$($Payload.name)' -> enabled=$($Payload.enabled)" 'OK'
}

$Script:BloatKnownRisk = @{
    'BingNews' = 'faible'; 'BingWeather' = 'faible'; 'GetHelp' = 'faible'; 'Getstarted' = 'faible';
    'MicrosoftOfficeHub' = 'faible'; 'MicrosoftSolitaireCollection' = 'faible'; 'People' = 'faible';
    'WindowsFeedbackHub' = 'faible'; 'YourPhone' = 'faible'; 'ZuneMusic' = 'faible'; 'ZuneVideo' = 'faible';
    'MixedReality.Portal' = 'moyen'; 'Xbox.TCUI' = 'moyen'; 'XboxApp' = 'moyen'; 'XboxGameOverlay' = 'moyen';
    'XboxGamingOverlay' = 'moyen'; 'XboxIdentityProvider' = 'moyen'; 'XboxSpeechToTextOverlay' = 'moyen'
}

function Invoke-ListBloatApps {
    $packages = Get-AppxPackage -ErrorAction SilentlyContinue
    $result = @()
    foreach ($p in $packages) {
        $shortParts = $p.Name -split '\.'
        $short = if ($shortParts.Count -ge 2) { ($shortParts[1..($shortParts.Count - 1)] -join '.') } else { $p.Name }
        if (-not $Script:BloatKnownRisk.ContainsKey($short)) { continue }
        $result += [PSCustomObject]@{ name = $p.Name; packageFullName = $p.PackageFullName; risk = $Script:BloatKnownRisk[$short] }
    }
    return ,$result
}

function Invoke-SetBloatApp {
    param($Payload)
    try {
        Get-AppxPackage -Name $Payload.packageFullName -ErrorAction SilentlyContinue | Remove-AppxPackage -ErrorAction Stop
        Write-EngineLog "App supprimee: $($Payload.packageFullName)" 'OK'
    } catch {
        Write-EngineLog "Echec suppression $($Payload.packageFullName): $($_.Exception.Message)" 'WARN'
        throw
    }
}

$Script:GpuPrefPath = 'HKCU:\Software\Microsoft\DirectX\UserGpuPreferences'

function Invoke-ListGpuPrefApps {
    $result = @()
    if (Test-Path $Script:GpuPrefPath) {
        $props = Get-ItemProperty -Path $Script:GpuPrefPath -ErrorAction SilentlyContinue
        if ($props) {
            foreach ($prop in $props.PSObject.Properties) {
                if ($prop.Name -like 'PS*') { continue }
                if ("$($prop.Value)" -match 'GpuPreference=2') {
                    $result += [PSCustomObject]@{ path = $prop.Name }
                }
            }
        }
    }
    return ,$result
}

function Invoke-AddGpuPrefApp {
    param($Payload)
    if (-not (Test-Path $Script:GpuPrefPath)) { New-Item -Path $Script:GpuPrefPath -Force | Out-Null }
    Set-RegValue -Path $Script:GpuPrefPath -Name $Payload.path -Value 'GpuPreference=2;' -Type String
    Write-EngineLog "Preference GPU haute perf ajoutee: $($Payload.path)" 'OK'
}

function Invoke-RemoveGpuPrefApp {
    param($Payload)
    Remove-RegValue -Path $Script:GpuPrefPath -Name $Payload.path
    Write-EngineLog "Preference GPU haute perf retiree: $($Payload.path)" 'OK'
}

$Script:AppCompatLayersPath = 'HKCU:\Software\Microsoft\Windows NT\CurrentVersion\AppCompatFlags\Layers'
$Script:FullscreenOptFlag = 'DISABLEDXMAXIMIZEDWINDOWEDMODE'

function Invoke-ListFullscreenOptApps {
    $result = @()
    if (Test-Path $Script:AppCompatLayersPath) {
        $props = Get-ItemProperty -Path $Script:AppCompatLayersPath -ErrorAction SilentlyContinue
        if ($props) {
            foreach ($prop in $props.PSObject.Properties) {
                if ($prop.Name -like 'PS*') { continue }
                if ("$($prop.Value)" -match [regex]::Escape($Script:FullscreenOptFlag)) {
                    $result += [PSCustomObject]@{ path = $prop.Name }
                }
            }
        }
    }
    return ,$result
}

function Invoke-AddFullscreenOptApp {
    param($Payload)
    if (-not (Test-Path $Script:AppCompatLayersPath)) { New-Item -Path $Script:AppCompatLayersPath -Force | Out-Null }
    $existing = Get-RegValue -Path $Script:AppCompatLayersPath -Name $Payload.path
    $flags = if ($existing) { "$existing" } else { '~' }
    if ($flags -notmatch [regex]::Escape($Script:FullscreenOptFlag)) {
        $flags = "$flags $($Script:FullscreenOptFlag)".Trim()
    }
    Set-RegValue -Path $Script:AppCompatLayersPath -Name $Payload.path -Value $flags -Type String
    Write-EngineLog "Optimisations plein ecran desactivees: $($Payload.path)" 'OK'
}

function Invoke-RemoveFullscreenOptApp {
    param($Payload)
    $existing = Get-RegValue -Path $Script:AppCompatLayersPath -Name $Payload.path
    if (-not $existing) { return }
    $remaining = (($existing -split '\s+') | Where-Object { $_ -and $_ -ne $Script:FullscreenOptFlag -and $_ -ne '~' }) -join ' '
    if ($remaining) {
        Set-RegValue -Path $Script:AppCompatLayersPath -Name $Payload.path -Value "~ $remaining" -Type String
    } else {
        Remove-RegValue -Path $Script:AppCompatLayersPath -Name $Payload.path
    }
    Write-EngineLog "Optimisations plein ecran reactivees: $($Payload.path)" 'OK'
}

# ============================================================
# Mesure de la precision du timer systeme
# ============================================================

# Mesure ce qu'un processus ordinaire obtient reellement : resolution globale du timer
# (NtQueryTimerResolution, unites de 100 ns) puis duree reelle de Sleep(1) sur N echantillons.
# Ne modifie rien : sert a comparer avant/apres les tweaks de la categorie Latence.
function Invoke-MeasureTimer {
    param($Payload)
    $samples = 200
    if ($Payload -and $Payload.samples) { $samples = [math]::Min([math]::Max([int]$Payload.samples, 20), 1000) }
    if (-not ('WoTimerProbe' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Threading;
public static class WoTimerProbe {
    [DllImport("ntdll.dll")] static extern int NtQueryTimerResolution(out uint minimum, out uint maximum, out uint current);
    public static double[] Resolution() {
        uint mn, mx, cur;
        NtQueryTimerResolution(out mn, out mx, out cur);
        return new double[] { mn / 10000.0, mx / 10000.0, cur / 10000.0 };
    }
    public static double[] SleepOne(int n) {
        double[] r = new double[n];
        Stopwatch sw = new Stopwatch();
        for (int i = 0; i < n; i++) { sw.Restart(); Thread.Sleep(1); sw.Stop(); r[i] = sw.Elapsed.TotalMilliseconds; }
        return r;
    }
}
'@
    }
    $res = [WoTimerProbe]::Resolution()
    $durations = [WoTimerProbe]::SleepOne($samples)
    $stats = $durations | Measure-Object -Average -Minimum -Maximum
    $sorted = $durations | Sort-Object
    return [PSCustomObject]@{
        coarsestMs = [math]::Round($res[0], 3)
        finestMs   = [math]::Round($res[1], 3)
        currentMs  = [math]::Round($res[2], 3)
        samples    = $samples
        sleepAvgMs = [math]::Round($stats.Average, 3)
        sleepMinMs = [math]::Round($stats.Minimum, 3)
        sleepMaxMs = [math]::Round($stats.Maximum, 3)
        sleepP95Ms = [math]::Round($sorted[[int][math]::Floor(($samples - 1) * 0.95)], 3)
    }
}

# ============================================================
# Points de restauration
# ============================================================

# Dernier point de restauration connu (numero + date), ou $null.
function Get-LatestRestorePoint {
    $points = @(Get-ComputerRestorePoint -ErrorAction SilentlyContinue)
    if (-not $points) { return $null }
    $last = $points | Sort-Object SequenceNumber | Select-Object -Last 1
    $date = [System.Management.ManagementDateTimeConverter]::ToDateTime($last.CreationTime)
    return [PSCustomObject]@{ sequence = [int]$last.SequenceNumber; date = $date }
}

# Cree un point de restauration et VERIFIE qu'il existe. Windows refuse (avec un simple
# avertissement) d'en creer un second dans les 24 h : on le dit au lieu d'annoncer un succes.
function Invoke-CreateRestorePoint {
    param($Payload)
    $desc = if ($Payload -and $Payload.description) { $Payload.description } else { 'WinOptiApp' }
    $before = Get-LatestRestorePoint
    if ($before -and $before.date -gt (Get-Date).AddHours(-24)) {
        Write-EngineLog "Point de restauration recent deja present ($($before.date))" 'INFO'
        return [PSCustomObject]@{ status = 'recent'; date = $before.date.ToString('dd/MM/yyyy HH:mm') }
    }
    try { Enable-ComputerRestore -Drive "$env:SystemDrive\" -ErrorAction SilentlyContinue } catch {}
    $warnings = $null
    Checkpoint-Computer -Description $desc -RestorePointType 'MODIFY_SETTINGS' -ErrorAction Stop -WarningVariable warnings -WarningAction SilentlyContinue
    $after = Get-LatestRestorePoint
    if (-not $after -or ($before -and $after.sequence -le $before.sequence)) {
        throw "Windows n'a pas cree de point de restauration. $warnings"
    }
    Write-EngineLog "Point de restauration cree: $desc" 'OK'
    return [PSCustomObject]@{ status = 'created'; date = $after.date.ToString('dd/MM/yyyy HH:mm') }
}

function Invoke-ListRestorePoints {
    $points = @(Get-ComputerRestorePoint -ErrorAction SilentlyContinue | Select-Object SequenceNumber, Description, CreationTime, RestorePointType)
    return ,$points
}

function Invoke-RestartExplorer {
    Stop-Process -Name explorer -Force -ErrorAction SilentlyContinue
    Start-Sleep -Milliseconds 800
    if (-not (Get-Process -Name explorer -ErrorAction SilentlyContinue)) {
        Start-Process explorer.exe
    }
    Write-EngineLog 'Explorateur redemarre' 'OK'
}

# ============================================================
# Etat global / application / annulation
# ============================================================

function Get-EntryState {
    param($Entry, [hashtable]$Originals)
    $state = Get-ToggleState -Entry $Entry
    $guardOk = $true
    if ($Entry.guardNoDeviceClass) {
        $guardOk = -not (Test-DeviceClassPresent -ClassName $Entry.guardNoDeviceClass)
    }
    if ($Entry.guardRequiresDeviceClass) {
        $guardOk = $guardOk -and (Test-DeviceClassPresent -ClassName $Entry.guardRequiresDeviceClass)
    }
    return [PSCustomObject]@{ id = $Entry.id; state = $state; guardOk = $guardOk; changed = $Originals.ContainsKey($Entry.id) }
}

function Invoke-GetAllStates {
    $result = @()
    $originals = Get-Originals
    foreach ($entry in $Script:Catalog) {
        if (-not $entry.kind) { continue }
        $result += Get-EntryState -Entry $entry -Originals $originals
    }
    return ,$result
}

# Etats a relire apres une modification : les tweaks modifies et ceux qui en dependent (les
# plans d'alimentation et leurs reglages, les fournisseurs DNS). Evite de tout relire.
function Get-AffectedStates {
    param([string[]]$Ids)
    $power = @($Script:PowerPlanHandlers) + @($Script:PowerSettingHandlers.Keys)
    $touched = @($Script:Catalog | Where-Object { $_.kind -and $Ids -contains $_.id })
    $touchesPower = @($touched | Where-Object { $power -contains $_.handler }).Count -gt 0
    $touchesDns = @($touched | Where-Object { $Script:DnsHandlers -contains $_.handler }).Count -gt 0
    $originals = Get-Originals
    $result = @()
    foreach ($entry in $Script:Catalog) {
        if (-not $entry.kind) { continue }
        if (($Ids -contains $entry.id) -or ($touchesPower -and $power -contains $entry.handler) -or ($touchesDns -and $Script:DnsHandlers -contains $entry.handler)) {
            $result += Get-EntryState -Entry $entry -Originals $originals
        }
    }
    return ,$result
}

# Resultat d'une modification, accompagne des nouveaux etats.
function New-ChangeReport {
    param($Results)
    $list = @($Results)
    $states = @()
    if ($list.Count) { $states = Get-AffectedStates -Ids @($list | ForEach-Object { $_.id }) }
    return [PSCustomObject]@{ results = $list; states = @($states) }
}

function Invoke-Apply {
    param($Payload)
    $results = @()
    foreach ($item in $Payload) {
        $entry = Get-CatalogEntry -Id $item.id
        if (-not $entry) {
            $results += [PSCustomObject]@{ id = $item.id; ok = $false; error = 'Tweak inconnu' }
            continue
        }
        try {
            # L'etat d'origine est ecrit AVANT la modification : un plantage en cours de route
            # ne doit pas le faire disparaitre.
            $originals = Get-Originals
            if (-not $originals.ContainsKey($entry.id)) {
                $next = 1
                foreach ($record in $originals.Values) { if ([int]$record.seq -ge $next) { $next = [int]$record.seq + 1 } }
                $originals[$entry.id] = [PSCustomObject]@{ seq = $next; snapshot = (Get-ToggleSnapshot -Entry $entry) }
                Save-Originals $originals
            }
            try {
                Set-ToggleValue -Entry $entry -Enabled ([bool]$item.enabled)
            } finally {
                # Revenu a l'origine (ou echec sans effet) : il n'y a plus rien a annuler.
                if (Test-SnapshotEqual (Get-ToggleSnapshot -Entry $entry) $originals[$entry.id].snapshot) {
                    $originals.Remove($entry.id)
                    Save-Originals $originals
                }
            }
            $results += [PSCustomObject]@{ id = $entry.id; ok = $true }
        } catch {
            Write-EngineLog "Echec application '$($entry.id)': $($_.Exception.Message)" 'ERREUR'
            $results += [PSCustomObject]@{ id = $entry.id; ok = $false; error = $_.Exception.Message }
        }
    }
    return ,$results
}

# Remet les tweaks modifies par l'app (d'une categorie) dans leur etat d'origine, du plus
# recent au plus ancien : un reglage fait sur un plan d'alimentation est annule avant que
# le changement de plan lui-meme le soit.
function Invoke-RevertCategory {
    param($Payload)
    $category = if ($Payload) { $Payload.category } else { $null }
    $originals = Get-Originals
    $entries = @($Script:Catalog |
        Where-Object { $_.kind -and (-not $category -or $_.category -eq $category) -and $originals.ContainsKey($_.id) } |
        Sort-Object { [int]$originals[$_.id].seq } -Descending)
    $results = @()
    foreach ($entry in $entries) {
        try {
            Restore-ToggleSnapshot -Entry $entry -Snapshot $originals[$entry.id].snapshot
            $originals.Remove($entry.id)
            Save-Originals $originals
            Write-EngineLog "Annulation '$($entry.id)'" 'OK'
            $results += [PSCustomObject]@{ id = $entry.id; ok = $true }
        } catch {
            Write-EngineLog "Echec annulation '$($entry.id)': $($_.Exception.Message)" 'ERREUR'
            $results += [PSCustomObject]@{ id = $entry.id; ok = $false; error = $_.Exception.Message }
        }
    }
    return ,$results
}

# ============================================================
# Dispatch principal
# ============================================================

# Charge par un test (". .\Engine.ps1 -Action Test") : on s'arrete apres les fonctions.
if ($MyInvocation.InvocationName -eq '.') { return }

function Invoke-EngineAction {
    param([string]$Action)
    try {
        $data = switch ($Action) {
            'GetAllStates' { Invoke-GetAllStates }
            'Apply' { New-ChangeReport (Invoke-Apply -Payload $Script:Payload) }
            'RevertCategory' { New-ChangeReport (Invoke-RevertCategory -Payload $Script:Payload) }
            'ListStartupApps' { Invoke-ListStartupApps }
            'SetStartupApp' { Invoke-SetStartupApp -Payload $Script:Payload; $null }
            'ListBloatApps' { Invoke-ListBloatApps }
            'SetBloatApp' { Invoke-SetBloatApp -Payload $Script:Payload; $null }
            'ListGpuPrefApps' { Invoke-ListGpuPrefApps }
            'AddGpuPrefApp' { Invoke-AddGpuPrefApp -Payload $Script:Payload; $null }
            'RemoveGpuPrefApp' { Invoke-RemoveGpuPrefApp -Payload $Script:Payload; $null }
            'ListFullscreenOptApps' { Invoke-ListFullscreenOptApps }
            'AddFullscreenOptApp' { Invoke-AddFullscreenOptApp -Payload $Script:Payload; $null }
            'RemoveFullscreenOptApp' { Invoke-RemoveFullscreenOptApp -Payload $Script:Payload; $null }
            'ListAudioDevices' { Invoke-ListAudioDevices }
            'SetAudioDeviceEffects' { Invoke-SetAudioDeviceEffects -Payload $Script:Payload; $null }
            'CreateRestorePoint' { Invoke-CreateRestorePoint -Payload $Script:Payload }
            'ListRestorePoints' { Invoke-ListRestorePoints }
            'MeasureTimer' { Invoke-MeasureTimer -Payload $Script:Payload }
            'GetEnvironmentInfo' { [PSCustomObject]@{ isAdmin = (Test-IsElevated) } }
            'RestartExplorer' { Invoke-RestartExplorer; $null }
            default { throw "Action inconnue: $Action" }
        }
        return New-EngineResult -Ok $true -Data $data
    } catch {
        Write-EngineLog "Erreur action '$Action': $($_.Exception.Message)" 'ERREUR'
        return New-EngineResult -Ok $false -ErrorMessage $_.Exception.Message
    }
}

# Mode serveur (utilise par l'application) : le processus reste ouvert et traite une requete
# JSON par ligne. Relancer PowerShell et ses modules a chaque clic coutait plusieurs secondes.
if ($Action -eq 'Serve') {
    $ProgressPreference = 'SilentlyContinue'
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    $reader = New-Object System.IO.StreamReader([Console]::OpenStandardInput(), $utf8)
    $writer = New-Object System.IO.StreamWriter([Console]::OpenStandardOutput(), $utf8)
    $writer.AutoFlush = $true
    while ($null -ne ($line = $reader.ReadLine())) {
        if (-not $line.Trim()) { continue }
        $id = 0
        try {
            $request = $line | ConvertFrom-Json
            $id = $request.id
            $Script:Payload = $request.payload
            # Les listes mises en cache peuvent avoir change depuis la requete precedente.
            $Script:PresentDevices = $null
            $Script:PhysicalAdapters = $null
            $json = Invoke-EngineAction $request.action | ConvertTo-Json -Depth 10 -Compress
        } catch {
            $json = New-EngineResult -Ok $false -ErrorMessage $_.Exception.Message | ConvertTo-Json -Compress
        }
        # Le prefixe distingue la reponse de tout autre texte ecrit par une commande.
        $writer.WriteLine("@@WOA@@$id $json")
    }
    return
}

Invoke-EngineAction $Action | ConvertTo-Json -Depth 10 -Compress
