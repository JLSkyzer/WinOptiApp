const { app, BrowserWindow, ipcMain, shell, dialog } = require('electron');
const path = require('path');
const fs = require('fs');
const { createEngineClient } = require('./engine-client');

const ENGINE_PATH = path.join(__dirname, 'engine', 'Engine.ps1').replace('app.asar', 'app.asar.unpacked');
const CATALOG_PATH = path.join(__dirname, 'data', 'tweaks-catalog.json');
const GUIDE_STEPS_PATH = path.join(__dirname, 'data', 'guide-steps.json');

const engine = createEngineClient(ENGINE_PATH);

function createWindow() {
  const win = new BrowserWindow({
    width: 1150,
    height: 780,
    minWidth: 950,
    minHeight: 620,
    backgroundColor: '#111318',
    webPreferences: {
      preload: path.join(__dirname, 'preload.js'),
      contextIsolation: true,
      nodeIntegration: false,
      sandbox: false
    }
  });
  win.setMenuBarVisibility(false);
  win.loadFile(path.join(__dirname, 'renderer', 'index.html'));
}

app.whenReady().then(() => {
  createWindow();
  app.on('activate', () => {
    if (BrowserWindow.getAllWindows().length === 0) createWindow();
  });
});

app.on('window-all-closed', () => {
  if (process.platform !== 'darwin') app.quit();
});

// --- IPC : donnees statiques ---
ipcMain.handle('data:getCatalog', async () => {
  return JSON.parse(fs.readFileSync(CATALOG_PATH, 'utf8'));
});

ipcMain.handle('data:getGuideSteps', async () => {
  return JSON.parse(fs.readFileSync(GUIDE_STEPS_PATH, 'utf8'));
});

// --- IPC : moteur PowerShell (tout ce qui touche reellement au systeme) ---
ipcMain.handle('engine:call', async (_event, action, payload) => {
  return engine.call(action, payload);
});

app.on('will-quit', () => engine.stop());

// --- IPC : utilitaires ---
ipcMain.handle('shell:openExternalSettings', async (_event, uri) => {
  await shell.openExternal(uri);
  return { ok: true };
});

ipcMain.handle('dialog:pickExecutable', async () => {
  const result = await dialog.showOpenDialog({
    title: 'Choisir un executable de jeu',
    filters: [{ name: 'Executables', extensions: ['exe'] }],
    properties: ['openFile']
  });
  if (result.canceled || result.filePaths.length === 0) return { ok: false };
  return { ok: true, path: result.filePaths[0] };
});
