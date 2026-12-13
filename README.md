# WinOptiApp

[![CI](https://github.com/JLSkyzer/WinOptiApp/actions/workflows/ci.yml/badge.svg)](https://github.com/JLSkyzer/WinOptiApp/actions/workflows/ci.yml)

Application graphique d'optimisation de Windows 11 (performances, FPS, latence). Les réglages
sont appliqués uniquement avec des commandes PowerShell et le registre de Windows ; les outils
tiers sont seulement décrits dans le guide, avec leurs liens officiels.

## Utiliser l'application

Télécharger `WinOptiApp-Portable.exe` depuis les
[releases](https://github.com/JLSkyzer/WinOptiApp/releases). L'exécutable demande les droits
administrateur. Il n'est pas signé : Windows SmartScreen peut afficher un avertissement.

L'application modifie des réglages système. Le bouton « Annuler les changements de l'app » remet
les réglages qu'elle a modifiés dans leur état précédent ; il ne couvre pas les listes spéciales
(applications au démarrage, désinstallation, préférence GPU, plein écran, audio). Un point de
restauration Windows est conseillé avant les réglages « avancés », sans être imposé. Chaque
réglage indique s'il demande un redémarrage, une reconnexion ou rien.

## Développer

```powershell
npm ci
npm start
```

L'application doit être lancée depuis un terminal administrateur pour appliquer les réglages.

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File tests\Run-Tests.ps1
```

```powershell
npm run build
```

Les tests ne modifient aucun réglage du PC. L'exécutable est produit dans `dist/`.

## Publier une version

Un tag qui commence par `v` lance les tests, construit l'exécutable et crée la release :

```powershell
git tag v1.1.0
```

```powershell
git push origin v1.1.0
```
