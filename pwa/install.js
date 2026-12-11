(() => {
  const area = document.querySelector('#cc-install-area');
  const help = document.querySelector('#cc-install-help');
  const direct = document.querySelector('#cc-install-button');
  if (!area || !help || !direct) return;
  const mode = matchMedia('(display-mode: standalone)');
  const inApp = () => mode.matches || navigator.standalone === true;
  const sync = () => { area.hidden = inApp(); };
  let pending = null;
  sync();
  mode.addEventListener?.('change', sync);
  window.addEventListener('beforeinstallprompt', (event) => {
    if (inApp()) return;
    event.preventDefault();
    pending = event;
    direct.hidden = false;
  });
  direct.addEventListener('click', async () => {
    const prompt = pending;
    pending = null;
    direct.hidden = true;
    if (!prompt) { help.open = true; return; }
    try {
      await prompt.prompt();
      if ((await prompt.userChoice)?.outcome !== 'accepted') help.open = true;
    } catch {
      help.open = true;
    }
  });
  window.addEventListener('appinstalled', () => {
    pending = null;
    area.hidden = true;
  });
})();
