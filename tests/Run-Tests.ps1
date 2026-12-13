# Tests de WinOptiApp. Aucun reglage du PC n'est modifie : le journal de l'app est redirige vers
# un dossier temporaire, et les ecritures de registre se font dans une cle de test supprimee a la fin.
# Usage : powershell -NoProfile -ExecutionPolicy Bypass -File tests\Run-Tests.ps1
# Ce fichier doit rester en ASCII (Windows PowerShell 5.1 lit un UTF-8 sans BOM comme de l'ANSI).

$ErrorActionPreference = 'Stop'
$Root = Split-Path -Parent $PSScriptRoot
$engine = Join-Path $Root 'engine\Engine.ps1'

$sandbox = Join-Path ([IO.Path]::GetTempPath()) ('winoptiapp-tests-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $sandbox | Out-Null
$previousLocalAppData = $env:LOCALAPPDATA
$env:LOCALAPPDATA = $sandbox
$testKey = 'HKCU:\Software\WinOptiAppTests'

$script:count = 0
$script:failures = @()
function Check {
    param([string]$Label, $Got, $Want)
    $script:count++
    if ("$Got" -ne "$Want") { $script:failures += "$Label : obtenu '$Got', attendu '$Want'" }
}

try {
    # ------------------------------------------------------------ Sources
    foreach ($file in Get-ChildItem (Join-Path $Root 'engine'), $PSScriptRoot -Filter *.ps1) {
        $errors = $null
        [System.Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$null, [ref]$errors) | Out-Null
        Check "syntaxe $($file.Name)" @($errors).Count 0
        $nonAscii = @([IO.File]::ReadAllBytes($file.FullName) | Where-Object { $_ -gt 127 }).Count
        Check "$($file.Name) en ASCII" $nonAscii 0
    }

    . $engine -Action Test

    # ------------------------------------------------------------ Catalogue et guide
    $toggles = @($Script:Catalog | Where-Object { $_.kind })
    Check 'identifiants du catalogue uniques' @($Script:Catalog | Group-Object id | Where-Object Count -gt 1).Count 0
    foreach ($e in $toggles) {
        Check "$($e.id) : libelle et categorie" ([bool]($e.label -and $e.category -and $e.risk)) $true
        switch ($e.kind) {
            'registry' { Check "$($e.id) : chemin de registre" ([bool]($e.path -and $e.name -and $e.regType)) $true }
            'service' {
                Check "$($e.id) : service" ([bool]($e.serviceName -and $e.onValue -and $e.offValue)) $true
                # L'app change le type de demarrage sans arreter le service.
                Check "$($e.id) : redemarrage signale" ([bool]$e.requiresRestart) $true
            }
            'handler' {
                Check "$($e.id) : lecture" ([bool](Get-Command "Get-HandlerState_$($e.handler)" -ErrorAction SilentlyContinue)) $true
                Check "$($e.id) : ecriture" ([bool](Get-Command "Set-HandlerState_$($e.handler)" -ErrorAction SilentlyContinue)) $true
            }
            default { Check "$($e.id) : type connu" $e.kind 'registry|service|handler' }
        }
    }
    $guide = Get-Content (Join-Path $Root 'data\guide-steps.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    Check 'identifiants du guide uniques' @($guide | Group-Object id | Where-Object Count -gt 1).Count 0
    foreach ($g in $guide | Where-Object { $_.relatedTweakId }) {
        Check "guide $($g.id) : tweak associe" (@($Script:Catalog | Where-Object id -eq $g.relatedTweakId).Count) 1
    }

    # ------------------------------------------------------------ Reglages d'alimentation (toute langue)
    function Get-PowerSettingIndexes { param($SubGroup, $Setting) return $script:fakePower }
    $script:fakePower = [PSCustomObject]@{ Ac = 0; Dc = 1 }
    Check 'veille USB coupee' (Get-HandlerState_UsbSelectiveSuspend) 'on'
    Check 'boost CPU non agressif' (Get-HandlerState_CpuBoostAggressive) 'off'
    $script:fakePower = [PSCustomObject]@{ Ac = 2; Dc = 2 }
    Check 'veille USB active' (Get-HandlerState_UsbSelectiveSuspend) 'off'
    Check 'boost CPU agressif' (Get-HandlerState_CpuBoostAggressive) 'on'
    $script:fakePower = $null
    Check 'reglage USB absent' (Get-HandlerState_UsbSelectiveSuspend) 'unknown'
    Check 'reglage boost absent' (Get-HandlerState_CpuBoostAggressive) 'unknown'

    # ------------------------------------------------------------ Reseau (valeurs simulees)
    $script:fake = @{}
    function Get-NetCim { param([string]$ClassName) return @($script:fake[$ClassName] | Where-Object { $_ }) }
    function O($h) { [PSCustomObject]$h }

    Check 'RSS absent' (Get-HandlerState_NetworkRSS) 'unknown'
    $script:fake.MSFT_NetAdapterRssSettingData = @((O @{ Enabled = $false }), (O @{ Enabled = $true }))
    Check 'RSS actif sur une carte' (Get-HandlerState_NetworkRSS) 'on'
    $script:fake.MSFT_NetAdapterRssSettingData = @((O @{ Enabled = $false }))
    Check 'RSS coupe' (Get-HandlerState_NetworkRSS) 'off'

    Check 'EEE absent' (Get-HandlerState_NetworkEEE) 'unknown'
    $script:fake.MSFT_NetAdapterAdvancedPropertySettingData = @((O @{ DisplayName = 'Energy Efficient Ethernet'; DisplayValue = 'Disabled' }), (O @{ DisplayName = 'Jumbo'; DisplayValue = 'Enabled' }))
    Check 'EEE coupe' (Get-HandlerState_NetworkEEE) 'on'
    $script:fake.MSFT_NetAdapterAdvancedPropertySettingData = @((O @{ DisplayName = 'Energy Efficient Ethernet'; DisplayValue = 'Enabled' }))
    Check 'EEE actif' (Get-HandlerState_NetworkEEE) 'off'

    Check 'alimentation carte absente' (Get-HandlerState_NetworkPowerManagementDisable) 'unknown'
    $script:fake.MSFT_NetAdapterPowerManagementSettingData = @((O @{ AllowComputerToTurnOffDevice = [uint32]2 }))
    Check 'mise en veille permise' (Get-HandlerState_NetworkPowerManagementDisable) 'off'
    $script:fake.MSFT_NetAdapterPowerManagementSettingData = @((O @{ AllowComputerToTurnOffDevice = [uint32]1 }))
    Check 'mise en veille interdite' (Get-HandlerState_NetworkPowerManagementDisable) 'on'

    $script:fake.MSFT_NetOffloadGlobalSetting = @((O @{ ReceiveSegmentCoalescing = [byte]0 }))
    Check 'RSC coupe' (Get-HandlerState_TcpRscDisable) 'on'
    $script:fake.MSFT_NetOffloadGlobalSetting = @((O @{ ReceiveSegmentCoalescing = [byte]1 }))
    Check 'RSC actif' (Get-HandlerState_TcpRscDisable) 'off'

    $Script:PhysicalAdapters = @((O @{ InterfaceIndex = 5; DeviceID = '{a}' }), (O @{ InterfaceIndex = 9; DeviceID = '{b}' }))
    $script:fake.MSFT_DNSClientServerAddress = @(
        (O @{ InterfaceIndex = 5; AddressFamily = 2; ServerAddresses = @('1.0.0.1', '1.1.1.1') }),
        (O @{ InterfaceIndex = 5; AddressFamily = 23; ServerAddresses = @('fe80::1') }),
        (O @{ InterfaceIndex = 9; AddressFamily = 2; ServerAddresses = @() }))
    Check 'DNS Cloudflare' (Get-HandlerState_DnsFast) 'on'
    Check 'DNS Google' (Get-HandlerState_DnsGoogle) 'off'

    # ------------------------------------------------------------ Etats relus apres une modification
    $ids = @((Get-AffectedStates -Ids @('usb-selective-suspend')) | ForEach-Object { $_.id } | Sort-Object)
    Check 'groupe alimentation relu' ($ids -join ',') 'core-parking-disable,cpu-boost-aggressive,power-plan-highperf,power-plan-ultimate,usb-selective-suspend'
    $ids = @((Get-AffectedStates -Ids @('dns-google')) | ForEach-Object { $_.id } | Sort-Object)
    Check 'groupe DNS relu' ($ids -join ',') 'dns-fast,dns-google,dns-quad9'

    # ------------------------------------------------------------ Appliquer puis annuler
    $Script:Catalog = @(
        (O @{ id = 't-absent'; kind = 'registry'; category = 'test'; path = $testKey; name = 'Absent'; regType = 'DWord'; onValue = 1; offValue = 0 }),
        (O @{ id = 't-present'; kind = 'registry'; category = 'test'; path = $testKey; name = 'Present'; regType = 'DWord'; onValue = 1; offValue = 0 }),
        (O @{ id = 't-intact'; kind = 'registry'; category = 'test'; path = $testKey; name = 'Intact'; regType = 'DWord'; onValue = 1; offValue = 0 }))
    Set-RegValue -Path $testKey -Name 'Present' -Value 7
    Set-RegValue -Path $testKey -Name 'Intact' -Value 5

    $applied = Invoke-Apply -Payload @((O @{ id = 't-absent'; enabled = $true }), (O @{ id = 't-present'; enabled = $true }))
    Check 'application reussie' @($applied | Where-Object ok).Count 2
    Check 'valeur creee' (Get-RegValue -Path $testKey -Name 'Absent') 1
    Check 'valeur remplacee' (Get-RegValue -Path $testKey -Name 'Present') 1
    Check 'journal : deux entrees' @((Get-Originals).Keys).Count 2

    $reverted = Invoke-RevertCategory -Payload (O @{ category = 'test' })
    Check 'annulation reussie' @($reverted | Where-Object ok).Count 2
    Check 'valeur absente de nouveau' (Get-RegValue -Path $testKey -Name 'Absent') ''
    Check 'valeur d''origine remise' (Get-RegValue -Path $testKey -Name 'Present') 7
    Check 'reglage non touche' (Get-RegValue -Path $testKey -Name 'Intact') 5
    Check 'journal vide' @((Get-Originals).Keys).Count 0

    $report = New-ChangeReport (Invoke-Apply -Payload @((O @{ id = 't-present'; enabled = $true })))
    Check 'rapport : seul le tweak modifie est relu' (@($report.states | ForEach-Object { $_.id }) -join ',') 't-present'
    Check 'rapport : nouvel etat' $report.states[0].state 'on'
    Check 'rapport : listes meme avec un seul element' (($report | ConvertTo-Json -Depth 5 -Compress) -match '"results":\[.*"states":\[') $true

    # ------------------------------------------------------------ Moteur reel, en lecture seule
    $info = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $engine -Action GetEnvironmentInfo | ConvertFrom-Json
    Check 'GetEnvironmentInfo' $info.ok $true
    $watch = [Diagnostics.Stopwatch]::StartNew()
    $states = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $engine -Action GetAllStates | ConvertFrom-Json
    "lecture de tous les etats : {0:N1} s" -f $watch.Elapsed.TotalSeconds
    Check "GetAllStates $($states.error)" $states.ok $true
    Check 'un etat par tweak' @($states.data).Count $toggles.Count
    "etats inconnus sur cette machine : " + ((@($states.data | Where-Object state -eq 'unknown').id) -join ', ')
} finally {
    $env:LOCALAPPDATA = $previousLocalAppData
    Remove-Item -Path $testKey -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item -Path $sandbox -Recurse -Force -ErrorAction SilentlyContinue
}

"$script:count tests, $($script:failures.Count) echec(s)"
$script:failures
if ($script:failures.Count) { exit 1 }
