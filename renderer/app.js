(function () {
  const CATEGORY_META = {
    alimentation: { label: 'Alimentation', desc: 'Plans d\'alimentation et gestion de l\'energie du CPU/USB.' },
    reseau: { label: 'Reseau', desc: 'Latence, Nagle, RSS et economie d\'energie de la carte reseau.' },
    affichage: { label: 'Affichage', desc: 'HAGS, MSI Mode et effets visuels pour la fluidite et la visibilite.' },
    jeux: { label: 'Jeux', desc: 'Mode Jeu, GameDVR/overlay et preference GPU par executable.' },
    demarrage: { label: 'Demarrage', desc: 'Applications au demarrage de Windows et desinstallation du bloatware.' },
    services: { label: 'Services', desc: 'Services Windows non essentiels et priorite MMCSS pour le jeu au premier plan.' },
    confidentialite: { label: 'Confidentialite', desc: 'Widgets, Copilot, suggestions Bing et taches planifiees de telemetrie produit (jamais Windows Update / Defender).' },
    audio: { label: 'Audio', desc: 'Latence audio et priorite MMCSS pour la capture/lecture son.' },
    peripheriques: { label: 'Peripheriques', desc: 'Souris, clavier et USB : latence d\'entree et acceleration.' },
    latence: { label: 'Latence', desc: 'Timers systeme, IRQ et synchronisation horloge pour la reactivite CPU.' },
    productivite: { label: 'Productivite', desc: 'Alt+Tab, Snap Assist et barre des taches multi-ecrans.' }
  };
  const CATEGORY_ORDER = ['alimentation', 'reseau', 'affichage', 'jeux', 'demarrage', 'services', 'confidentialite', 'audio', 'peripheriques', 'latence', 'productivite'];
  const EFFECTS = {
    restart: { badge: 'Redémarrage requis', css: 'badge-restart', todo: 'Redémarre le PC pour que ces réglages prennent effet' },
    logoff: { badge: 'Reconnexion Windows requise', css: 'badge-restart', todo: 'Déconnecte-toi de Windows puis reconnecte-toi pour' },
    explorer: { badge: 'Redémarrage Explorateur requis', css: 'badge-restart', todo: 'Redémarre l\'Explorateur Windows pour' },
    none: { badge: 'Sans redémarrage', css: 'badge-live', todo: '' }
  };
  const RISK_LABEL = { basique: 'Basique', intermediaire: 'Intermediaire', avance: 'Avance' };

  const state = {
    catalog: [],
    statesById: {},
    statesLoaded: false,
    // Etat avant la premiere modification de la session, pour savoir ce qui attend un redemarrage.
    sessionChanges: {},
    restorePointDone: false,
    creatingRestorePoint: false,
    pending: {},
    guideSteps: [],
    currentPage: 'dashboard',
    currentGuideEntryId: null,
    guideSearchQuery: '',
    guideCollapsedCategories: new Set(),
    isAdmin: true,
    busy: null
  };

  const sidebarEl = document.getElementById('sidebar');
  const contentEl = document.getElementById('content');

  function toast(message, ok) {
    let stack = document.querySelector('.toast-stack');
    if (!stack) {
      stack = document.createElement('div');
      stack.className = 'toast-stack';
      document.body.appendChild(stack);
    }
    const el = document.createElement('div');
    el.className = 'toast ' + (ok ? 'ok' : 'err');
    el.textContent = message;
    stack.appendChild(el);
    setTimeout(() => el.remove(), 4200);
  }

  function entriesForCategory(cat) {
    return state.catalog.filter((e) => e.category === cat);
  }

  function toggleEntriesForCategory(cat) {
    // Un tweak "retired" n'est plus propose, sauf s'il est actuellement actif : on le laisse
    // visible pour que l'utilisateur puisse le desactiver.
    return entriesForCategory(cat).filter((e) => {
      if (!e.kind) return false;
      if (!e.retired) return true;
      const s = state.statesById[e.id];
      return !!s && s.state === 'on';
    });
  }

  function categoryCounts(cat) {
    const entries = toggleEntriesForCategory(cat).filter((e) => {
      if (!e.guardRequiresDeviceClass) return true;
      const s = state.statesById[e.id];
      return s ? s.guardOk : true;
    });
    let on = 0;
    entries.forEach((e) => {
      const eff = effectiveState(e.id);
      if (eff === 'on') on++;
    });
    return { on, total: entries.length };
  }

  function effectiveState(id) {
    if (Object.prototype.hasOwnProperty.call(state.pending, id)) {
      return state.pending[id] ? 'on' : 'off';
    }
    const s = state.statesById[id];
    return s ? s.state : 'unknown';
  }

  function isDirty(id) {
    return Object.prototype.hasOwnProperty.call(state.pending, id);
  }

  async function refreshStates() {
    const res = await window.api.callEngine('GetAllStates');
    if (!res.ok) { toast('Erreur de lecture des etats: ' + res.error, false); return; }
    const map = {};
    res.data.forEach((s) => { map[s.id] = s; });
    state.statesById = map;
  }

  async function init() {
    const [catalog, guideSteps] = await Promise.all([
      window.api.getCatalog(),
      window.api.getGuideSteps()
    ]);
    state.catalog = catalog;
    state.guideSteps = guideSteps;
    // L'interface s'affiche tout de suite ; l'etat du PC arrive quelques secondes plus tard.
    renderSidebar();
    renderPage();
    window.api.callEngine('GetEnvironmentInfo').then((envInfo) => {
      state.isAdmin = envInfo.ok ? !!envInfo.data.isAdmin : true;
      renderAdminBanner();
    });
    await refreshStates();
    state.statesLoaded = true;
    renderSidebar();
    // Le guide et les points de restauration ne dependent pas des etats : ne pas les redessiner,
    // on perdrait la position et la recherche en cours.
    if (state.currentPage !== 'guide' && state.currentPage !== 'restore') renderPage();
  }

  function renderAdminBanner() {
    if (state.isAdmin) return;
    const banner = document.createElement('div');
    banner.className = 'admin-banner';
    banner.textContent = 'WinOptiApp n\'est pas lance en administrateur : les reglages touchant HKLM (Widgets/Copilot, MSI Mode, MMCSS, taches planifiees...) vont echouer. Ferme l\'app et relance-la avec "Executer en tant qu\'administrateur".';
    document.body.insertBefore(banner, document.body.firstChild);
  }

  function renderSidebar() {
    sidebarEl.innerHTML = '';
    const title = document.createElement('div');
    title.className = 'sidebar-title';
    title.textContent = 'WinOptiApp';
    sidebarEl.appendChild(title);

    addNavItem('dashboard', 'Tableau de bord');

    const groupLabel = document.createElement('div');
    groupLabel.className = 'sidebar-group-label';
    groupLabel.textContent = 'Categories';
    sidebarEl.appendChild(groupLabel);

    CATEGORY_ORDER.forEach((cat) => {
      const meta = CATEGORY_META[cat];
      const counts = categoryCounts(cat);
      addNavItem(cat, meta.label, state.statesLoaded && counts.total ? `${counts.on}/${counts.total}` : null);
    });

    const groupLabel2 = document.createElement('div');
    groupLabel2.className = 'sidebar-group-label';
    groupLabel2.textContent = 'Autres';
    sidebarEl.appendChild(groupLabel2);

    addNavItem('guide', 'Guide manuel');
    addNavItem('restore', 'Points de restauration');
  }

  function addNavItem(key, label, badge) {
    const item = document.createElement('div');
    item.className = 'nav-item' + (state.currentPage === key ? ' active' : '');
    const span = document.createElement('span');
    span.textContent = label;
    item.appendChild(span);
    if (badge) {
      const b = document.createElement('span');
      b.className = 'nav-badge';
      b.textContent = badge;
      item.appendChild(b);
    }
    item.addEventListener('click', () => {
      state.currentPage = key;
      state.pending = {};
      renderSidebar();
      renderPage();
    });
    sidebarEl.appendChild(item);
  }

  function renderPage() {
    contentEl.innerHTML = '';
    if (state.currentPage === 'dashboard') return renderDashboard();
    if (state.currentPage === 'guide') return renderGuide();
    if (state.currentPage === 'restore') return renderRestorePage();
    return renderCategoryPage(state.currentPage);
  }

  function header(titleText, descText) {
    const h = document.createElement('div');
    h.className = 'page-header';
    const left = document.createElement('div');
    const t = document.createElement('h1');
    t.className = 'page-title';
    t.textContent = titleText;
    left.appendChild(t);
    h.appendChild(left);
    contentEl.appendChild(h);
    if (descText) {
      const d = document.createElement('p');
      d.className = 'page-desc';
      d.textContent = descText;
      contentEl.appendChild(d);
    }
    return h;
  }

  function renderDashboard() {
    header('Tableau de bord', 'Vue d\'ensemble de tous les tweaks appliques sur cette machine.');
    const grid = document.createElement('div');
    grid.className = 'dashboard-grid';
    CATEGORY_ORDER.forEach((cat) => {
      const meta = CATEGORY_META[cat];
      const counts = categoryCounts(cat);
      const card = document.createElement('div');
      card.className = 'dash-card';
      const countsText = state.statesLoaded
        ? `<span class="count-on">${counts.on}</span> / ${counts.total} actives`
        : 'Lecture en cours...';
      card.innerHTML = `<div class="dash-card-title">${meta.label}</div>
        <div class="dash-card-counts">${countsText}</div>`;
      card.addEventListener('click', () => { state.currentPage = cat; state.pending = {}; renderSidebar(); renderPage(); });
      grid.appendChild(card);
    });
    renderRestartReminder();
    contentEl.appendChild(grid);
  }

  function switchEl(id, currentOn, disabled, unknown) {
    const sw = document.createElement('div');
    sw.className = 'switch' + (currentOn ? ' on' : '') + (disabled ? ' disabled' : '') + (unknown ? ' unknown' : '');
    const knob = document.createElement('div');
    knob.className = 'switch-knob';
    sw.appendChild(knob);
    if (!disabled) {
      sw.addEventListener('click', () => {
        if (state.busy) return;
        const nowOn = effectiveState(id) === 'on';
        state.pending[id] = !nowOn;
        renderPage();
      });
    }
    return sw;
  }

  function renderCategoryPage(cat) {
    const meta = CATEGORY_META[cat];
    header(meta.label, meta.desc);

    if (!state.statesLoaded) {
      const note = document.createElement('div');
      note.className = 'spinner-note';
      note.textContent = 'Lecture de l\'etat actuel du PC...';
      contentEl.appendChild(note);
      return;
    }

    const actions = document.createElement('div');
    actions.className = 'page-actions';
    actions.style.marginBottom = '18px';

    const dirtyCount = Object.keys(state.pending).length;
    const applyBtn = document.createElement('button');
    applyBtn.className = 'btn btn-primary';
    applyBtn.textContent = state.busy || (dirtyCount ? `Appliquer (${dirtyCount})` : 'Appliquer');
    applyBtn.disabled = !!state.busy || dirtyCount === 0;
    applyBtn.addEventListener('click', () => applyPending(cat));
    actions.appendChild(applyBtn);

    const changed = changedEntries(cat);
    const revertBtn = document.createElement('button');
    revertBtn.className = 'btn';
    revertBtn.textContent = changed.length ? `Annuler les changements de l'app (${changed.length})` : 'Annuler les changements de l\'app';
    revertBtn.title = 'Remet les reglages modifies par l\'app dans l\'etat ou ils etaient avant. Les autres ne sont pas touches.';
    revertBtn.disabled = !!state.busy || changed.length === 0;
    revertBtn.addEventListener('click', () => revertCategory(cat));
    actions.appendChild(revertBtn);

    if (toggleEntriesForCategory(cat).some((e) => e.requiresExplorerRestart)) {
      const explorerBtn = document.createElement('button');
      explorerBtn.className = 'btn';
      explorerBtn.textContent = 'Redemarrer l\'Explorateur Windows';
      explorerBtn.addEventListener('click', async () => {
        if (!confirm('Ca va fermer et rouvrir la barre des taches et les fenetres de l\'Explorateur quelques secondes. Continuer ?')) return;
        explorerBtn.disabled = true;
        const r = await window.api.callEngine('RestartExplorer');
        explorerBtn.disabled = false;
        if (!r.ok) { toast('Echec: ' + r.error, false); return; }
        toast('Explorateur redemarre.', true);
        Object.keys(state.sessionChanges).forEach((id) => {
          if (effectKind(catalogEntry(id)) === 'explorer') delete state.sessionChanges[id];
        });
        renderPage();
      });
      actions.appendChild(explorerBtn);
    }

    contentEl.appendChild(actions);
    renderRestoreAdvice();
    renderRestartReminder();

    toggleEntriesForCategory(cat).forEach((entry) => {
      if (entry.guardRequiresDeviceClass) {
        const s = state.statesById[entry.id];
        if (s && !s.guardOk) return;
      }
      renderToggleCard(entry);
    });

    const specialEntries = entriesForCategory(cat).filter((e) => !e.kind);
    specialEntries.forEach((entry) => renderSpecialWidget(entry));
  }

  function renderToggleCard(entry) {
    const eff = effectiveState(entry.id);
    const dirty = isDirty(entry.id);
    const guardOk = state.statesById[entry.id] ? state.statesById[entry.id].guardOk : true;
    const wantsOn = dirty ? state.pending[entry.id] : eff === 'on';
    const blockedByGuard = !guardOk && wantsOn === false && eff === 'on';
    const disabled = (!guardOk && eff === 'off');

    const card = document.createElement('div');
    card.className = 'card' + (dirty ? ' dirty' : '');

    const main = document.createElement('div');
    main.className = 'card-main';
    const row = document.createElement('div');
    row.className = 'card-label-row';
    const label = document.createElement('span');
    label.className = 'card-label';
    label.textContent = entry.label;
    row.appendChild(label);
    const riskBadge = document.createElement('span');
    riskBadge.className = 'badge badge-' + entry.risk;
    riskBadge.textContent = RISK_LABEL[entry.risk] || entry.risk;
    row.appendChild(riskBadge);
    const effect = EFFECTS[effectKind(entry)];
    const effectBadge = document.createElement('span');
    effectBadge.className = 'badge ' + effect.css;
    effectBadge.textContent = effect.badge;
    row.appendChild(effectBadge);
    main.appendChild(row);
    const desc = document.createElement('div');
    desc.className = 'card-desc';
    desc.textContent = entry.description;
    main.appendChild(desc);
    if (entry.guardNoDeviceClass && !guardOk) {
      const guardNote = document.createElement('div');
      guardNote.className = 'guard-note';
      guardNote.textContent = entry.guardNote || `Peripherique ${entry.guardNoDeviceClass} detecte : desactivation bloquee par securite.`;
      main.appendChild(guardNote);
    }
    card.appendChild(main);

    const sw = switchEl(entry.id, eff === 'on', disabled, eff === 'unknown');
    card.appendChild(sw);

    contentEl.appendChild(card);
  }

  async function applyPending(cat) {
    const ids = Object.keys(state.pending).filter((id) => {
      const e = state.catalog.find((x) => x.id === id);
      return e && e.category === cat;
    });
    if (!ids.length) return;
    // Fige avant toute attente : changer de page vide state.pending.
    const payload = ids.map((id) => ({ id, enabled: state.pending[id] }));
    setBusy('Application...');
    try {
      const res = await window.api.callEngine('Apply', payload);
      if (!res.ok) { toast('Echec de l\'application: ' + res.error, false); return; }
      const results = res.data.results || [];
      let okCount = 0;
      results.forEach((r) => {
        if (r.ok) okCount++; else toast(`${labelOf(r.id)} : ${r.error}`, false);
        delete state.pending[r.id];
      });
      mergeReport(res.data);
      if (okCount) toast(`${okCount} tweak(s) applique(s).`, true);
    } finally {
      setBusy(null);
    }
  }

  // Met a jour uniquement les reglages que le moteur vient de modifier (et ceux qui en dependent).
  function mergeReport(report) {
    const changedIds = (report.results || []).filter((r) => r.ok).map((r) => r.id);
    changedIds.forEach((id) => {
      if (!(id in state.sessionChanges) && state.statesById[id]) state.sessionChanges[id] = state.statesById[id].state;
    });
    (report.states || []).forEach((s) => { state.statesById[s.id] = s; });
    changedIds.forEach((id) => {
      // Revenu a l'etat de depart : il n'y a plus rien a faire prendre en compte.
      if (state.statesById[id] && state.statesById[id].state === state.sessionChanges[id]) delete state.sessionChanges[id];
    });
  }

  function catalogEntry(id) {
    return state.catalog.find((x) => x.id === id);
  }

  // Quand le changement prend effet, du plus contraignant au moins contraignant.
  function effectKind(entry) {
    if (!entry) return 'none';
    if (entry.requiresRestart) return 'restart';
    if (entry.requiresLogoff) return 'logoff';
    if (entry.requiresExplorerRestart) return 'explorer';
    return 'none';
  }

  function renderRestartReminder() {
    const ids = Object.keys(state.sessionChanges);
    const lines = ['restart', 'logoff', 'explorer'].map((kind) => {
      const labels = ids.filter((id) => effectKind(catalogEntry(id)) === kind).map(labelOf);
      return labels.length ? `${EFFECTS[kind].todo} : ${labels.join(', ')}.` : null;
    }).filter(Boolean);
    if (!lines.length) return;
    const box = document.createElement('div');
    box.className = 'notice notice-restart';
    lines.forEach((text) => {
      const line = document.createElement('div');
      line.textContent = text;
      box.appendChild(line);
    });
    contentEl.appendChild(box);
  }

  // Conseil, jamais une obligation : affiche quand un reglage avance va etre active.
  function renderRestoreAdvice() {
    if (state.restorePointDone) return;
    const advanced = Object.keys(state.pending).some((id) => {
      const e = catalogEntry(id);
      return state.pending[id] === true && e && e.risk === 'avance';
    });
    if (!advanced) return;
    const box = document.createElement('div');
    box.className = 'notice';
    const text = document.createElement('span');
    text.textContent = 'Réglage avancé sélectionné : un point de restauration est conseillé, pas obligatoire.';
    box.appendChild(text);
    const btn = document.createElement('button');
    btn.className = 'btn';
    btn.textContent = state.creatingRestorePoint ? 'Création en cours...' : 'Créer un point de restauration';
    btn.disabled = state.creatingRestorePoint || !!state.busy;
    btn.addEventListener('click', () => createRestorePoint('WinOptiApp - avant modifications'));
    box.appendChild(btn);
    contentEl.appendChild(box);
  }

  async function createRestorePoint(description) {
    state.creatingRestorePoint = true;
    renderPage();
    const res = await window.api.callEngine('CreateRestorePoint', { description });
    state.creatingRestorePoint = false;
    if (res.ok) {
      state.restorePointDone = true;
      toast(restorePointMessage(res.data), true);
    } else {
      toast('Impossible de creer un point de restauration : ' + res.error, false);
    }
    renderPage();
  }

  function restorePointMessage(data) {
    if (data && data.status === 'recent') return `Un point de restauration du ${data.date} existe deja (Windows n'en cree qu'un par 24 h).`;
    return 'Point de restauration cree.';
  }

  // Un seul travail du moteur a la fois : le libelle remplace celui du bouton Appliquer.
  function setBusy(label) {
    state.busy = label;
    renderSidebar();
    renderPage();
  }

  function labelOf(id) {
    const e = state.catalog.find((x) => x.id === id);
    return e ? e.label : id;
  }

  // Tweaks de la categorie que l'app a modifies (donc annulables).
  function changedEntries(cat) {
    return entriesForCategory(cat).filter((e) => state.statesById[e.id] && state.statesById[e.id].changed);
  }

  async function revertCategory(cat) {
    const entries = changedEntries(cat);
    if (!entries.length) return;
    const list = entries.map((e) => '- ' + e.label).join('\n');
    if (!confirm(`Remettre ces reglages dans l'etat ou ils etaient avant que l'app les modifie ?\n\n${list}`)) return;
    state.pending = {};
    setBusy('Annulation...');
    try {
      const res = await window.api.callEngine('RevertCategory', { category: cat });
      if (!res.ok) { toast('Echec de l\'annulation: ' + res.error, false); return; }
      const results = res.data.results || [];
      mergeReport(res.data);
      results.filter((r) => !r.ok).forEach((r) => toast(`${labelOf(r.id)} : ${r.error}`, false));
      const okCount = results.filter((r) => r.ok).length;
      if (okCount) toast(`${okCount} reglage(s) remis dans leur etat d'origine.`, true);
    } finally {
      setBusy(null);
    }
  }

  function renderSpecialWidget(entry) {
    if (entry.type === 'startup-list') return renderStartupList(entry);
    if (entry.type === 'bloat-list') return renderBloatList(entry);
    if (entry.type === 'exe-list') return renderGpuPrefList(entry);
    if (entry.type === 'fullscreen-opt-list') return renderFullscreenOptList(entry);
    if (entry.type === 'audio-device-list') return renderAudioDeviceList(entry);
    if (entry.type === 'timer-test') return renderTimerTest(entry);
  }

  // Derniere mesure du timer, gardee en memoire pour afficher l'ecart avant/apres un tweak.
  let lastTimerMeasure = null;

  function renderTimerTest(entry) {
    sectionTitle(entry.label);
    const intro = document.createElement('div');
    intro.className = 'card-desc';
    intro.textContent = entry.description;
    contentEl.appendChild(intro);

    const row = document.createElement('div');
    row.className = 'list-row';
    const main = document.createElement('div');
    main.className = 'list-row-main';
    const out = document.createElement('div');
    out.className = 'list-row-sub';
    out.textContent = lastTimerMeasure ? formatTimerMeasure(lastTimerMeasure, null) : 'Aucune mesure pour l\'instant.';
    main.appendChild(out);
    row.appendChild(main);

    const btn = document.createElement('button');
    btn.className = 'btn';
    btn.textContent = 'Lancer la mesure';
    btn.addEventListener('click', async () => {
      btn.disabled = true;
      out.textContent = 'Mesure en cours (environ 3 secondes)...';
      const res = await window.api.callEngine('MeasureTimer', { samples: 200 });
      btn.disabled = false;
      if (!res.ok) { out.textContent = ''; toast('Echec de la mesure: ' + res.error, false); return; }
      const previous = lastTimerMeasure;
      lastTimerMeasure = res.data;
      out.textContent = formatTimerMeasure(res.data, previous);
    });
    row.appendChild(btn);
    contentEl.appendChild(row);
  }

  function formatTimerMeasure(m, previous) {
    const fmt = (v) => String(v).replace('.', ',');
    let text = `Resolution du timer : ${fmt(m.currentMs)} ms (la plus fine possible : ${fmt(m.finestMs)} ms). `
      + `Pause de 1 ms mesuree sur ${m.samples} essais : moyenne ${fmt(m.sleepAvgMs)} ms, `
      + `95 % des essais sous ${fmt(m.sleepP95Ms)} ms, pire cas ${fmt(m.sleepMaxMs)} ms.`;
    if (m.sleepAvgMs > m.currentMs * 3) {
      text += ' La pause reelle est bien plus longue que la resolution du timer : un programme normal n\'en profite pas tant que "Resolution globale du timer" n\'est pas activee (puis redemarrage).';
    }
    if (previous) {
      const delta = Math.round((m.sleepAvgMs - previous.sleepAvgMs) * 1000) / 1000;
      const sign = delta > 0 ? '+' : '';
      text += ` Par rapport a la mesure precedente : ${sign}${fmt(delta)} ms sur la moyenne.`;
    }
    return text;
  }

  function sectionTitle(text) {
    const t = document.createElement('div');
    t.className = 'section-title';
    t.textContent = text;
    contentEl.appendChild(t);
  }

  async function renderStartupList(entry) {
    sectionTitle(entry.label);
    const holder = document.createElement('div');
    holder.className = 'spinner-note';
    holder.textContent = 'Chargement...';
    contentEl.appendChild(holder);
    const res = await window.api.callEngine('ListStartupApps');
    holder.remove();
    if (!res.ok) { const e = document.createElement('div'); e.className = 'empty-state'; e.textContent = res.error; contentEl.appendChild(e); return; }
    if (!res.data || !res.data.length) { const e = document.createElement('div'); e.className = 'empty-state'; e.textContent = 'Aucune application au demarrage detectee.'; contentEl.appendChild(e); return; }
    res.data.forEach((app) => {
      const row = document.createElement('div');
      row.className = 'list-row';
      const main = document.createElement('div');
      main.className = 'list-row-main';
      const title = document.createElement('div');
      title.className = 'list-row-title';
      title.textContent = app.name;
      main.appendChild(title);
      const sub = document.createElement('div');
      sub.className = 'list-row-sub';
      sub.title = app.command;
      sub.textContent = app.command;
      main.appendChild(sub);
      row.appendChild(main);
      const sw = document.createElement('div');
      sw.className = 'switch' + (app.enabled ? ' on' : '');
      const knob = document.createElement('div');
      knob.className = 'switch-knob';
      sw.appendChild(knob);
      sw.addEventListener('click', async () => {
        const newEnabled = !(sw.classList.contains('on'));
        const r = await window.api.callEngine('SetStartupApp', { name: app.name, hive: app.hive, enabled: newEnabled });
        if (!r.ok) { toast('Echec: ' + r.error, false); return; }
        sw.classList.toggle('on', newEnabled);
      });
      row.appendChild(sw);
      contentEl.appendChild(row);
    });
  }

  async function renderBloatList(entry) {
    sectionTitle(entry.label);
    const holder = document.createElement('div');
    holder.className = 'spinner-note';
    holder.textContent = 'Chargement...';
    contentEl.appendChild(holder);
    const res = await window.api.callEngine('ListBloatApps');
    holder.remove();
    if (!res.ok) { const e = document.createElement('div'); e.className = 'empty-state'; e.textContent = res.error; contentEl.appendChild(e); return; }
    if (!res.data || !res.data.length) { const e = document.createElement('div'); e.className = 'empty-state'; e.textContent = 'Aucune application desinstallable detectee.'; contentEl.appendChild(e); return; }
    res.data.forEach((app) => {
      const row = document.createElement('div');
      row.className = 'list-row';
      const main = document.createElement('div');
      main.className = 'list-row-main';
      const title = document.createElement('div');
      title.className = 'list-row-title';
      title.textContent = app.name;
      main.appendChild(title);
      row.appendChild(main);
      const badge = document.createElement('span');
      badge.className = 'badge badge-' + (app.risk === 'faible' ? 'basique' : app.risk === 'eleve' ? 'avance' : 'intermediaire');
      badge.textContent = app.risk;
      row.appendChild(badge);
      const btn = document.createElement('button');
      btn.className = 'btn btn-danger';
      btn.textContent = 'Desinstaller';
      btn.addEventListener('click', async () => {
        if (!confirm(`Desinstaller ${app.name} ? Cette action est irreversible depuis l'app.`)) return;
        btn.disabled = true;
        const r = await window.api.callEngine('SetBloatApp', { packageFullName: app.packageFullName });
        if (!r.ok) { toast('Echec: ' + r.error, false); btn.disabled = false; return; }
        row.remove();
        toast(`${app.name} desinstalle.`, true);
      });
      row.appendChild(btn);
      contentEl.appendChild(row);
    });
  }

  async function renderGpuPrefList(entry) {
    sectionTitle(entry.label);
    const wrapper = document.createElement('div');
    contentEl.appendChild(wrapper);
    const listHolder = document.createElement('div');
    wrapper.appendChild(listHolder);

    const addBtn = document.createElement('button');
    addBtn.className = 'btn';
    addBtn.textContent = 'Ajouter un executable...';
    addBtn.addEventListener('click', async () => {
      const picked = await window.api.pickExecutable();
      if (!picked.ok) return;
      const r = await window.api.callEngine('AddGpuPrefApp', { path: picked.path });
      if (!r.ok) { toast('Echec: ' + r.error, false); return; }
      await load();
    });
    wrapper.appendChild(addBtn);

    async function load() {
      listHolder.innerHTML = '<div class="spinner-note">Chargement...</div>';
      const res = await window.api.callEngine('ListGpuPrefApps');
      listHolder.innerHTML = '';
      if (!res.ok) { listHolder.innerHTML = `<div class="empty-state">${res.error}</div>`; return; }
      if (!res.data || !res.data.length) { listHolder.innerHTML = '<div class="empty-state">Aucun executable configure.</div>'; return; }
      res.data.forEach((item) => {
        const row = document.createElement('div');
        row.className = 'list-row';
        const main = document.createElement('div');
        main.className = 'list-row-main';
        main.innerHTML = `<div class="list-row-sub" title="${item.path}">${item.path}</div>`;
        row.appendChild(main);
        const btn = document.createElement('button');
        btn.className = 'btn btn-ghost';
        btn.textContent = 'Retirer';
        btn.addEventListener('click', async () => {
          const r = await window.api.callEngine('RemoveGpuPrefApp', { path: item.path });
          if (!r.ok) { toast('Echec: ' + r.error, false); return; }
          await load();
        });
        row.appendChild(btn);
        listHolder.appendChild(row);
      });
    }
    await load();
  }

  async function renderFullscreenOptList(entry) {
    sectionTitle(entry.label);
    const wrapper = document.createElement('div');
    contentEl.appendChild(wrapper);
    const listHolder = document.createElement('div');
    wrapper.appendChild(listHolder);

    const addBtn = document.createElement('button');
    addBtn.className = 'btn';
    addBtn.textContent = 'Ajouter un executable...';
    addBtn.addEventListener('click', async () => {
      const picked = await window.api.pickExecutable();
      if (!picked.ok) return;
      const r = await window.api.callEngine('AddFullscreenOptApp', { path: picked.path });
      if (!r.ok) { toast('Echec: ' + r.error, false); return; }
      await load();
    });
    wrapper.appendChild(addBtn);

    async function load() {
      listHolder.innerHTML = '<div class="spinner-note">Chargement...</div>';
      const res = await window.api.callEngine('ListFullscreenOptApps');
      listHolder.innerHTML = '';
      if (!res.ok) { listHolder.innerHTML = `<div class="empty-state">${res.error}</div>`; return; }
      if (!res.data || !res.data.length) { listHolder.innerHTML = '<div class="empty-state">Aucun executable configure.</div>'; return; }
      res.data.forEach((item) => {
        const row = document.createElement('div');
        row.className = 'list-row';
        const main = document.createElement('div');
        main.className = 'list-row-main';
        main.innerHTML = `<div class="list-row-sub" title="${item.path}">${item.path}</div>`;
        row.appendChild(main);
        const btn = document.createElement('button');
        btn.className = 'btn btn-ghost';
        btn.textContent = 'Retirer';
        btn.addEventListener('click', async () => {
          const r = await window.api.callEngine('RemoveFullscreenOptApp', { path: item.path });
          if (!r.ok) { toast('Echec: ' + r.error, false); return; }
          await load();
        });
        row.appendChild(btn);
        listHolder.appendChild(row);
      });
    }
    await load();
  }

  async function renderAudioDeviceList(entry) {
    sectionTitle(entry.label);
    const listHolder = document.createElement('div');
    contentEl.appendChild(listHolder);

    async function load() {
      listHolder.innerHTML = '<div class="spinner-note">Chargement...</div>';
      const res = await window.api.callEngine('ListAudioDevices');
      listHolder.innerHTML = '';
      if (!res.ok) { listHolder.innerHTML = `<div class="empty-state">${res.error}</div>`; return; }
      if (!res.data || !res.data.length) { listHolder.innerHTML = '<div class="empty-state">Aucun peripherique de sortie audio detecte.</div>'; return; }
      res.data.forEach((device) => {
        const row = document.createElement('div');
        row.className = 'list-row';
        const main = document.createElement('div');
        main.className = 'list-row-main';
        const title = document.createElement('div');
        title.className = 'list-row-title';
        title.textContent = device.name;
        main.appendChild(title);
        row.appendChild(main);
        const sw = document.createElement('div');
        sw.className = 'switch' + (device.enhancementsDisabled ? ' on' : '');
        const knob = document.createElement('div');
        knob.className = 'switch-knob';
        sw.appendChild(knob);
        sw.addEventListener('click', async () => {
          const newDisabled = !(sw.classList.contains('on'));
          const r = await window.api.callEngine('SetAudioDeviceEffects', { deviceId: device.id, disabled: newDisabled });
          if (!r.ok) { toast('Echec: ' + r.error, false); return; }
          sw.classList.toggle('on', newDisabled);
        });
        row.appendChild(sw);
        listHolder.appendChild(row);
      });
    }
    await load();
  }

  function renderGuide() {
    header('Guide manuel', 'Reglages qui ne peuvent pas etre automatises : panneau NVIDIA, BIOS/UEFI, moniteur, parametres in-game. Selectionne une entree a gauche pour voir le detail complet.');

    const layout = document.createElement('div');
    layout.className = 'guide-layout';
    contentEl.appendChild(layout);

    const listPane = document.createElement('div');
    listPane.className = 'guide-list-pane';
    layout.appendChild(listPane);

    const searchInput = document.createElement('input');
    searchInput.type = 'text';
    searchInput.className = 'guide-search';
    searchInput.placeholder = 'Rechercher un reglage...';
    searchInput.value = state.guideSearchQuery;
    listPane.appendChild(searchInput);

    const listBody = document.createElement('div');
    listPane.appendChild(listBody);

    const detailPane = document.createElement('div');
    detailPane.className = 'guide-detail-pane';
    layout.appendChild(detailPane);

    function refreshDetail() {
      renderGuideDetail(detailPane);
    }

    function refreshList() {
      renderGuideEntryList(listBody, searchInput.value, refreshDetail, refreshList);
    }

    searchInput.addEventListener('input', () => {
      state.guideSearchQuery = searchInput.value;
      refreshList();
    });

    refreshList();
    refreshDetail();
  }

  function renderGuideEntryList(listBody, query, onSelect, refreshSelf) {
    listBody.innerHTML = '';
    const q = query.trim().toLowerCase();
    const categories = Array.from(new Set(state.guideSteps.map((s) => s.category)));

    categories.forEach((cat) => {
      const entries = state.guideSteps.filter((s) => s.category === cat &&
        (!q || s.title.toLowerCase().includes(q) || (s.summary || '').toLowerCase().includes(q)));
      if (!entries.length) return;

      const section = document.createElement('div');
      section.className = 'guide-category-section';
      const collapsed = !q && state.guideCollapsedCategories.has(cat);
      section.classList.toggle('collapsed', collapsed);

      const catHeader = document.createElement('div');
      catHeader.className = 'guide-category-header';
      catHeader.textContent = cat;
      catHeader.addEventListener('click', () => {
        if (state.guideCollapsedCategories.has(cat)) state.guideCollapsedCategories.delete(cat);
        else state.guideCollapsedCategories.add(cat);
        refreshSelf();
      });
      section.appendChild(catHeader);

      const itemsWrap = document.createElement('div');
      itemsWrap.className = 'guide-category-items';
      entries.forEach((entry) => {
        const item = document.createElement('div');
        item.className = 'guide-list-item' + (state.currentGuideEntryId === entry.id ? ' active' : '');
        const title = document.createElement('div');
        title.className = 'guide-list-item-title';
        title.textContent = entry.title;
        item.appendChild(title);
        const summary = document.createElement('div');
        summary.className = 'guide-list-item-summary';
        summary.textContent = entry.summary || '';
        item.appendChild(summary);
        item.addEventListener('click', () => {
          state.currentGuideEntryId = entry.id;
          onSelect();
          refreshSelf();
        });
        itemsWrap.appendChild(item);
      });
      section.appendChild(itemsWrap);
      listBody.appendChild(section);
    });

    if (!listBody.children.length) {
      const empty = document.createElement('div');
      empty.className = 'empty-state';
      empty.textContent = 'Aucun reglage ne correspond a la recherche.';
      listBody.appendChild(empty);
    }
  }

  function renderGuideDetail(detailPane) {
    detailPane.innerHTML = '';
    const entry = state.guideSteps.find((s) => s.id === state.currentGuideEntryId);
    if (!entry) {
      const empty = document.createElement('div');
      empty.className = 'empty-state';
      empty.textContent = 'Selectionne une entree a gauche.';
      detailPane.appendChild(empty);
      return;
    }

    const title = document.createElement('h2');
    title.className = 'guide-detail-title';
    title.textContent = entry.title;
    detailPane.appendChild(title);

    (entry.sections || []).forEach((sec) => {
      const secTitle = document.createElement('div');
      secTitle.className = 'guide-detail-section-title';
      secTitle.textContent = sec.heading;
      detailPane.appendChild(secTitle);
      if (sec.steps) {
        const ol = document.createElement('ol');
        ol.className = 'guide-detail-steps';
        sec.steps.forEach((s) => {
          const li = document.createElement('li');
          li.textContent = s;
          ol.appendChild(li);
        });
        detailPane.appendChild(ol);
      } else if (sec.body) {
        const p = document.createElement('p');
        p.className = 'guide-detail-body';
        p.textContent = sec.body;
        detailPane.appendChild(p);
      }
    });

    if (entry.action && entry.action.type !== 'none') {
      const link = document.createElement('span');
      link.className = 'link-btn';
      link.textContent = entry.action.label || 'Ouvrir';
      link.addEventListener('click', () => window.api.openExternalSettings(entry.action.target));
      detailPane.appendChild(link);
    }

    if (entry.sourceUrl) {
      const src = document.createElement('span');
      src.className = 'link-btn';
      src.textContent = entry.sourceLabel || 'Voir la source';
      src.addEventListener('click', () => window.api.openExternalSettings(entry.sourceUrl));
      detailPane.appendChild(src);
    }

    if (entry.relatedTweakId) {
      const related = state.catalog.find((e) => e.id === entry.relatedTweakId);
      if (related) {
        const relLink = document.createElement('div');
        relLink.className = 'guide-related-link';
        relLink.textContent = 'Voir le tweak automatise associe -> ' + related.label;
        relLink.addEventListener('click', () => {
          state.currentPage = related.category;
          state.pending = {};
          renderSidebar();
          renderPage();
        });
        detailPane.appendChild(relLink);
      }
    }
  }

  async function renderRestorePage() {
    header('Points de restauration', 'Filet de sécurité de Windows. L\'app n\'en impose aucun : crées-en un avant des réglages avancés. La restauration se fait avec l\'outil Windows.');

    const actions = document.createElement('div');
    actions.className = 'page-actions';
    actions.style.marginBottom = '18px';

    const createBtn = document.createElement('button');
    createBtn.className = 'btn btn-primary';
    createBtn.textContent = 'Creer un point de restauration maintenant';
    createBtn.addEventListener('click', async () => {
      createBtn.disabled = true;
      const res = await window.api.callEngine('CreateRestorePoint', { description: 'WinOptiApp - manuel' });
      createBtn.disabled = false;
      if (!res.ok) { toast('Echec: ' + res.error, false); return; }
      state.restorePointDone = true;
      toast(restorePointMessage(res.data), true);
      loadPoints();
    });
    actions.appendChild(createBtn);

    const restoreBtn = document.createElement('button');
    restoreBtn.className = 'btn';
    restoreBtn.textContent = 'Restaurer via Windows...';
    restoreBtn.addEventListener('click', () => window.api.openExternalSettings('rstrui.exe'));
    actions.appendChild(restoreBtn);

    contentEl.appendChild(actions);

    const listHolder = document.createElement('div');
    contentEl.appendChild(listHolder);

    async function loadPoints() {
      listHolder.innerHTML = '<div class="spinner-note">Chargement...</div>';
      const res = await window.api.callEngine('ListRestorePoints');
      listHolder.innerHTML = '';
      if (!res.ok) { listHolder.innerHTML = `<div class="empty-state">${res.error}</div>`; return; }
      if (!res.data || !res.data.length) { listHolder.innerHTML = '<div class="empty-state">Aucun point de restauration trouve.</div>'; return; }
      res.data.forEach((p) => {
        const row = document.createElement('div');
        row.className = 'list-row';
        row.innerHTML = `<div class="list-row-main"><div class="list-row-title">${p.Description}</div>
          <div class="list-row-sub">${p.CreationTime}</div></div>`;
        listHolder.appendChild(row);
      });
    }
    loadPoints();
  }

  init();
})();
