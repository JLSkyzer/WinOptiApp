// Teste le moteur garde ouvert, comme l'application l'utilise. Aucun reglage du PC n'est
// modifie : une copie du moteur travaille sur un catalogue de test (cle HKCU supprimee a la fin)
// et son journal est redirige vers un dossier temporaire.
const assert = require('assert');
const fs = require('fs');
const os = require('os');
const path = require('path');
const { execFileSync } = require('child_process');
const { createEngineClient } = require('../engine-client');

const root = path.join(__dirname, '..');
const sandbox = fs.mkdtempSync(path.join(os.tmpdir(), 'winoptiapp-client-'));
const testKey = 'HKCU:\\Software\\WinOptiAppClientTests';

async function timed(label, promise) {
  const start = Date.now();
  const result = await promise;
  console.log(`${label} : ${Date.now() - start} ms`);
  return result;
}

async function main() {
  fs.mkdirSync(path.join(sandbox, 'engine'));
  fs.mkdirSync(path.join(sandbox, 'data'));
  for (const f of ['Engine.ps1', 'Common.ps1']) fs.copyFileSync(path.join(root, 'engine', f), path.join(sandbox, 'engine', f));
  const entry = (id, name) => ({ id, kind: 'registry', category: 'test', path: testKey, name, regType: 'DWord', onValue: 1, offValue: 0 });
  fs.writeFileSync(path.join(sandbox, 'data', 'tweaks-catalog.json'), JSON.stringify([entry('t-a', 'A'), entry('t-b', 'B')]));
  process.env.LOCALAPPDATA = sandbox;

  const engine = createEngineClient(path.join(sandbox, 'engine', 'Engine.ps1'));
  try {
    const env = await timed('premier appel (demarrage du moteur)', engine.call('GetEnvironmentInfo'));
    assert.strictEqual(env.ok, true, env.error);

    let res = await timed('lecture', engine.call('GetAllStates'));
    assert.deepStrictEqual(res.data.map((s) => s.state), ['off', 'off']);

    res = await timed('appliquer un tweak', engine.call('Apply', [{ id: 't-a', enabled: true }]));
    assert.strictEqual(res.ok, true, res.error);
    assert.deepStrictEqual(res.data.results, [{ id: 't-a', ok: true }]);
    assert.deepStrictEqual(res.data.states, [{ id: 't-a', state: 'on', guardOk: true, changed: true }]);

    res = await timed('annuler', engine.call('RevertCategory', { category: 'test' }));
    assert.deepStrictEqual(res.data.states, [{ id: 't-a', state: 'off', guardOk: true, changed: false }]);

    // Requetes envoyees sans attendre : chacune recoit sa propre reponse.
    const [a, b] = await Promise.all([engine.call('GetAllStates'), engine.call('Inexistante')]);
    assert.strictEqual(a.data.length, 2);
    assert.strictEqual(b.ok, false);
    assert.ok(b.error.includes('Inexistante'), b.error);

    // Les accents traversent les deux sens.
    res = await engine.call('Apply', [{ id: 'réglage-été', enabled: true }]);
    assert.strictEqual(res.data.results[0].id, 'réglage-été');

    // Le moteur est relance apres un arret.
    engine.stop();
    await new Promise((r) => setTimeout(r, 3000));
    res = await timed('apres relance', engine.call('GetAllStates'));
    assert.strictEqual(res.ok, true, res.error);
  } finally {
    engine.stop();
  }

  const broken = createEngineClient(path.join(sandbox, 'absent.ps1'));
  const res = await broken.call('GetAllStates');
  assert.strictEqual(res.ok, false, 'un moteur qui ne demarre pas doit repondre une erreur');

  console.log('engine-client : OK');
}

main()
  .catch((e) => { console.error(e); process.exitCode = 1; })
  .finally(() => {
    try {
      execFileSync('powershell.exe', ['-NoProfile', '-Command', `Remove-Item -Path '${testKey}' -Recurse -Force -ErrorAction SilentlyContinue`]);
    } catch (e) { /* la cle n'existe pas */ }
    fs.rmSync(sandbox, { recursive: true, force: true });
  });
