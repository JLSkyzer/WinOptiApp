# Verifie que le lanceur portable demande les droits administrateur.
# L'application a l'interieur les exige ; si le lanceur ne les demande pas, il n'arrive pas a la
# demarrer et se ferme sans aucun message.
param([string]$Exe = (Join-Path (Split-Path -Parent $PSScriptRoot) 'dist\WinOptiApp-Portable.exe'))
$ErrorActionPreference = 'Stop'

# Le manifeste est du texte dans l'executable ; ISO-8859-1 lit chaque octet sans rien perdre.
$text = [Text.Encoding]::GetEncoding(28591).GetString([IO.File]::ReadAllBytes($Exe))
$match = [regex]::Match($text, 'requestedExecutionLevel\s+level="(\w+)"')
"$Exe : niveau demande = $($match.Groups[1].Value)"
if ($match.Groups[1].Value -ne 'requireAdministrator') {
    "ECHEC : le lanceur portable doit demander requireAdministrator."
    exit 1
}
