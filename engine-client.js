// Client du moteur PowerShell : un seul processus reste ouvert et traite les requetes dans
// l'ordre ou elles arrivent. Ne depend pas d'Electron, pour etre testable avec Node seul.
const { spawn } = require('child_process');

const MARKER = '@@WOA@@';

function createEngineClient(enginePath) {
  let child = null;
  let nextId = 1;
  const pending = new Map();

  function failAll(message) {
    child = null;
    for (const resolve of pending.values()) resolve({ ok: false, error: message });
    pending.clear();
  }

  function handleLine(line) {
    const at = line.indexOf(MARKER);
    if (at < 0) return;
    const rest = line.slice(at + MARKER.length);
    const space = rest.indexOf(' ');
    const id = Number(rest.slice(0, space));
    const resolve = pending.get(id);
    if (!resolve) return;
    pending.delete(id);
    try {
      resolve(JSON.parse(rest.slice(space + 1)));
    } catch (e) {
      resolve({ ok: false, error: `Reponse moteur illisible : ${e.message}` });
    }
  }

  function start() {
    const proc = spawn('powershell.exe',
      ['-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', enginePath, '-Action', 'Serve'],
      { windowsHide: true });
    let buffer = '';
    let stderr = '';
    proc.stdout.setEncoding('utf8');
    proc.stdout.on('data', (chunk) => {
      buffer += chunk;
      let end;
      while ((end = buffer.indexOf('\n')) >= 0) {
        handleLine(buffer.slice(0, end).trim());
        buffer = buffer.slice(end + 1);
      }
    });
    proc.stderr.on('data', (chunk) => { stderr = (stderr + chunk).slice(-2000); });
    // Une ecriture vers un moteur deja arrete est signalee par 'close' juste apres.
    proc.stdin.on('error', () => {});
    proc.on('error', (e) => { if (child === proc) failAll(`Moteur impossible a lancer : ${e.message}`); });
    proc.on('close', () => { if (child === proc) failAll(`Le moteur s'est arrete. ${stderr.trim()}`); });
    child = proc;
  }

  return {
    // Renvoie toujours { ok, data, error } ; relance le moteur s'il s'est arrete.
    call(action, payload) {
      return new Promise((resolve) => {
        if (!child) start();
        const id = nextId++;
        pending.set(id, resolve);
        child.stdin.write(JSON.stringify({ id, action, payload }) + '\n');
      });
    },
    // Fermer l'entree fait sortir le moteur de sa boucle.
    stop() {
      if (child) child.stdin.end();
    }
  };
}

module.exports = { createEngineClient };
