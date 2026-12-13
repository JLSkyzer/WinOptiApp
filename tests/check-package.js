// Verifie que chaque module local demande par main.js est bien dans le paquet : electron-builder
// exclut sans rien dire tout fichier absent de build.files.
const fs = require('fs');
const path = require('path');
const asar = require('@electron/asar');

const root = path.join(__dirname, '..');
const packaged = new Set(asar.listPackage(path.join(root, 'dist', 'win-unpacked', 'resources', 'app.asar'))
  .map((f) => f.split('\\').join('/').replace(/^\//, '')));
const main = fs.readFileSync(path.join(root, 'main.js'), 'utf8');
const wanted = ['main.js', 'preload.js'];
for (const m of main.matchAll(/require\('\.\/([^']+)'\)/g)) wanted.push(m[1].endsWith('.js') ? m[1] : `${m[1]}.js`);

const missing = wanted.filter((f) => !packaged.has(f));
if (missing.length) {
  console.error(`Fichiers absents du paquet : ${missing.join(', ')}`);
  process.exit(1);
}
console.log(`paquet : OK (${wanted.join(', ')})`);
