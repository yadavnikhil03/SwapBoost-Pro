'use strict';

(function () {
  var CTL = '/data/adb/modules/swapboost/bin/swapboost.sh';

  // Same values as load_preset in bin/swapboost.sh
  var PRESETS = {
    light:    { zram_pct: 33, comp: 'auto', swappiness: 60,  cache_pressure: 100 },
    balanced: { zram_pct: 50, comp: 'auto', swappiness: 100, cache_pressure: 80 },
    max:      { zram_pct: 75, comp: 'zstd', swappiness: 160, cache_pressure: 60 },
    stock:    {}
  };
  var NAMES = { light: 'Light', balanced: 'Balanced', max: 'Multitask', stock: 'Stock', custom: 'Custom' };
  var KEYS = ['preset', 'zram_pct', 'comp', 'swappiness', 'cache_pressure', 'swapfile_mb', 'takeover'];
  var FILE_SIZES = [0, 1024, 2048, 4096, 8192];

  var st = null;       // last status from the phone
  var draft = null;    // settings on screen
  var wasBusy = false;
  var sending = false;
  var reading = false;
  var failures = 0;
  var epoch = 0;       // counts changes sent to the phone
  var pollTimer = 0;
  var toastTimer = 0;
  var chipSets = {};

  function $(id) { return document.getElementById(id); }

  function exec(args) {
    return new Promise(function (resolve, reject) {
      if (!window.ksu || typeof window.ksu.exec !== 'function') {
        reject(new Error('Open this page from your root manager.'));
        return;
      }
      var cb = 'sb_cb_' + Date.now() + '_' + Math.floor(Math.random() * 1e6);
      var timer = setTimeout(function () { delete window[cb]; reject(new Error('The module did not answer.')); }, 20000);
      window[cb] = function (code, out, err) {
        clearTimeout(timer);
        delete window[cb];
        if (Number(code) === 0) resolve(String(out || '').trim());
        else reject(new Error(String(err || out || 'Error ' + code).trim()));
      };
      window.ksu.exec('sh ' + CTL + ' ' + args, '{}', cb);
    });
  }

  function size(mb) {
    if (mb < 1000) return Math.round(mb) + '\u00a0MB';
    return (mb / 1024).toFixed(1).replace(/\.0$/, '') + '\u00a0GB';
  }

  function toast(text, ms) {
    $('snackbar').textContent = text;
    $('snackbar').classList.add('is-open');
    clearTimeout(toastTimer);
    toastTimer = setTimeout(function () { $('snackbar').classList.remove('is-open'); }, ms || 2600);
  }

  function copyOf(cfg) {
    var out = {};
    KEYS.forEach(function (k) { out[k] = cfg[k]; });
    return out;
  }

  function isDirty() {
    return !!draft && KEYS.some(function (k) { return draft[k] !== st.config[k]; });
  }

  // zRAM size these settings lead to; mirrors plan_zram
  function plannedMb(cfg) {
    var stock = st.stock.zram_mb || 0;
    if (cfg.preset === 'stock') return stock;
    var mb = Math.floor(st.ram.total_mb * cfg.zram_pct / 100);
    return cfg.preset === 'balanced' || cfg.preset === 'max' ? Math.max(mb, stock) : mb;
  }

  function romOwnsZram() { return st.zram.managed && !draft.takeover; }

  /* ---------- painting ---------- */

  function paintHero() {
    var z = st.zram;
    var total = st.ram.total_mb || 1;
    var held = z.active ? z.held_kb / 1024 : 0;
    var free = st.ram.available_mb;
    var used = Math.max(0, total - free - held);
    var stored = z.orig_kb / 1024;
    var line, sub;

    if (!z.supported) {
      line = 'This kernel has no zRAM';
      sub = 'You can still use a swapfile and set swappiness.';
    } else if (!z.active) {
      line = 'zRAM is off';
      sub = 'Choose a profile to turn it on.';
    } else if (stored < 32) {
      line = size(z.size_mb) + ' of zRAM, ready';
      sub = 'Nothing has been compressed yet.';
    } else {
      line = size(stored) + ' of apps kept in ' + size(held) + ' of RAM';
      sub = size(z.size_mb) + ' zRAM, ' + Math.round(stored / z.size_mb * 100) + '% full, compressed with ' + z.algo;
    }
    if (st.swapfile.active) sub = sub.replace(/\.$/, '') + '. Swapfile: ' + size(st.swapfile.used_kb / 1024) + ' of ' + size(st.swapfile.size_mb) + ' used';
    $('hero-line').textContent = line;
    $('hero-sub').textContent = sub;

    $('seg-used').style.width = used / total * 100 + '%';
    $('seg-zram').style.width = held / total * 100 + '%';
    $('leg-used').textContent = size(used);
    $('leg-zram').textContent = size(held);
    $('leg-free').textContent = size(free);
    $('ram-bar').setAttribute('aria-label', size(used) + ' in use, ' + size(held) + ' taken by zRAM, ' + size(free) + ' available, of ' + size(total) + ' RAM');
  }

  function setNotice(title, body, warn, label, action) {
    $('notice').hidden = !title;
    if (!title) return;
    $('notice').classList.toggle('is-warn', !!warn);
    $('notice-title').textContent = title;
    $('notice-body').textContent = body;
    $('notice-action').hidden = !label;
    $('notice-action').textContent = label || '';
    $('notice-action').onclick = action || null;
  }

  function paintNotice() {
    var job = st.job;
    if (job.busy) {
      setNotice(job.step || 'Applying', job.step === 'Writing the swapfile'
        ? 'This can take a few minutes. You can leave this page.' : 'You can leave this page.');
    } else if (job.paused) {
      setNotice('SwapBoost is paused', 'The phone restarted twice right after applying these settings. Pick a lighter profile or try again.', true, 'Try again', function () { send('apply'); });
    } else if (job.message) {
      setNotice(job.result === 'error' ? 'Not everything was applied' : 'Almost done', job.message, true, 'Retry', function () { send('apply'); });
    } else if (romOwnsZram()) {
      setNotice('Your ROM manages zRAM', 'It moves idle pages to storage, so SwapBoost leaves the size alone. Swappiness and the swapfile still work.');
    } else {
      setNotice('');
    }
  }

  function setSlider(id, value, text) {
    var el = $(id);
    el.value = value;
    el.style.setProperty('--fill', (el.value - el.min) / (el.max - el.min) * 100 + '%');
    $(id.replace('in-', 'val-')).textContent = text;
  }

  // Rebuilds chips only when the choices change, so focus survives a refresh
  function paintChips(id, items, selected, pick) {
    var sig = JSON.stringify(items);
    var box = $(id);
    if (chipSets[id] !== sig) {
      chipSets[id] = sig;
      box.textContent = '';
      items.forEach(function (item) {
        var b = document.createElement('button');
        b.type = 'button';
        b.className = 'chip';
        b.setAttribute('role', 'radio');
        b.textContent = item.label;
        b.disabled = !!item.off;
        b.onclick = function () { pick(item.value); };
        box.appendChild(b);
      });
    }
    items.forEach(function (item, i) { check(box.children[i], item.value === selected); });
    rove(box);
  }

  function check(el, on) { el.setAttribute('aria-checked', on ? 'true' : 'false'); }

  // One tab stop per radio group; arrow keys move inside it
  function rove(box) {
    var radios = [].slice.call(box.querySelectorAll('[role="radio"]:not(:disabled)'));
    var on = radios.filter(function (r) { return r.getAttribute('aria-checked') === 'true'; })[0] || radios[0];
    radios.forEach(function (r) { r.tabIndex = r === on ? 0 : -1; });
  }

  var ALGO_HELP = {
    auto: 'Uses the one your ROM picked',
    lz4: 'Fast, with moderate compression',
    lzo: 'Fast, with moderate compression',
    'lzo-rle': 'Fast, with moderate compression',
    zstd: 'Fits more apps, uses more CPU',
    lz4hc: 'Compresses slowly, opens quickly',
    deflate: 'Compresses well but slowly'
  };

  function algoName(cfg) {
    var list = st.zram.algos.split(/\s+/);
    if (cfg.preset === 'stock' || cfg.comp === 'auto' || list.indexOf(cfg.comp) < 0) return 'auto';
    return cfg.comp;
  }

  function paintControls() {
    var stock = draft.preset === 'stock';
    var locked = romOwnsZram() || !st.zram.supported;
    var cards = $('profiles').children;
    for (var i = 0; i < cards.length; i++) check(cards[i], cards[i].getAttribute('data-preset') === draft.preset);
    rove($('profiles'));

    var mb = locked ? st.zram.size_mb : plannedMb(draft);
    setSlider('in-size', Math.round(mb / st.ram.total_mb * 100), mb ? size(mb) : 'Off');
    setSlider('in-swappiness', stock ? st.stock.swappiness : draft.swappiness, String(stock ? st.stock.swappiness : draft.swappiness));
    $('in-cache').parentNode.classList.toggle('is-off', stock);
    setSlider('in-cache', draft.cache_pressure, stock ? 'ROM default' : String(draft.cache_pressure));

    $('size-help').textContent = mb ? Math.round(mb / st.ram.total_mb * 100) + '% of your ' + size(st.ram.total_mb) + ' RAM' : 'Your ROM does not use zRAM';
    $('row-size').classList.toggle('is-off', locked);
    $('row-algo').classList.toggle('is-off', locked);
    $('in-size').disabled = locked;

    var algos = st.zram.algos.split(/\s+/).filter(function (a) { return a && !/^(842|deflate|lz4hc)$/.test(a) && !(a === 'lzo' && /lzo-rle/.test(st.zram.algos)); });
    if (draft.comp !== 'auto' && st.zram.algos.split(/\s+/).indexOf(draft.comp) >= 0 && algos.indexOf(draft.comp) < 0) algos.push(draft.comp);
    var algo = algoName(draft);
    paintChips('algos', [{ value: 'auto', label: 'Auto' }].concat(algos.map(function (a) { return { value: a, label: a, off: locked }; })), algo, function (v) { edit('comp', v); });
    $('algo-help').textContent = algo === 'auto' && draft.comp !== 'auto' && !stock && !locked
      ? 'This kernel has no ' + draft.comp + ', so your ROM’s choice is used'
      : ALGO_HELP[algo] || '';

    $('row-takeover').hidden = !(st.zram.managed || draft.takeover);
    check($('row-takeover'), !!draft.takeover);
    roundEnds($('sec-zram').querySelector('.group'));

    var room = (st.swapfile.storage_free_mb || 0) + st.swapfile.size_mb - 2048;
    var sizes = FILE_SIZES.slice();
    if (sizes.indexOf(draft.swapfile_mb) < 0) sizes.push(draft.swapfile_mb);
    if (sizes.indexOf(st.config.swapfile_mb) < 0) sizes.push(st.config.swapfile_mb);
    sizes.sort(function (a, b) { return a - b; });
    var fileOn = stock ? 0 : draft.swapfile_mb;
    paintChips('files', sizes.map(function (n) {
      return { value: n, label: n ? size(n) : 'Off', off: n > 0 && (stock || n > room) };
    }), fileOn, function (v) { draft.swapfile_mb = v; paintDraft(); });
    $('file-help').textContent = stock ? 'Not used with the Stock profile'
      : fileOn ? 'Used after zRAM fills up. Every write wears the storage a little.'
      : 'A slower backup for when zRAM fills up. Most phones do not need it.';
  }

  function roundEnds(group) { // :first-child would count hidden rows
    var rows = [].slice.call(group.children).filter(function (r) { return !r.hidden; });
    rows.forEach(function (r, i) {
      r.classList.toggle('is-first', i === 0);
      r.classList.toggle('is-last', i === rows.length - 1);
    });
  }

  function paintFacts() {
    var s = st.system;
    var rows = [
      ['Device', s.model || 'Unknown'],
      ['Android', s.android + (s.sdk ? ' (SDK ' + s.sdk + ')' : '')],
      ['Kernel', s.kernel],
      ['Root', s.manager],
      ['ROM’s own zRAM', st.stock.zram_mb ? size(st.stock.zram_mb) + ', ' + st.stock.algo : 'None']
    ];
    if (st.ram.pressure !== null) rows.push(['Time apps waited for memory', st.ram.pressure + '%']);
    var box = $('facts');
    box.textContent = '';
    rows.forEach(function (r) {
      var row = document.createElement('div');
      var k = document.createElement('dt');
      var v = document.createElement('dd');
      row.className = 'row';
      k.textContent = r[0];
      v.textContent = r[1];
      row.appendChild(k);
      row.appendChild(v);
      box.appendChild(row);
    });
    roundEnds(box);
  }

  function describeDraft() {
    var from = st.config, parts = [];
    if (!romOwnsZram() && st.zram.supported) {
      var now = st.zram.size_mb, next = plannedMb(draft);
      if (Math.abs(now - next) > 4) parts.push('zRAM ' + (now ? size(now) : 'off') + ' to ' + (next ? size(next) : 'off'));
    }
    // Stock keeps the chosen swapfile size but does not use it
    var fileNow = from.preset === 'stock' ? 0 : from.swapfile_mb;
    var fileNext = draft.preset === 'stock' ? 0 : draft.swapfile_mb;
    if (fileNow !== fileNext) parts.push(fileNext ? size(fileNext) + ' swapfile' : 'no swapfile');
    if (parts.length) return parts.join(', ').replace(/^./, function (c) { return c === 'z' ? c : c.toUpperCase(); });
    return draft.preset !== from.preset ? NAMES[draft.preset] + ' profile' : 'Unsaved changes';
  }

  function paintDraft() {
    var dirty = isDirty();
    paintControls();
    paintNotice();
    $('apply-bar').hidden = !dirty;
    document.body.classList.toggle('has-draft', dirty);
    $('btn-apply').disabled = sending;
    if (dirty) $('apply-text').textContent = describeDraft();
  }

  /* ---------- changes ---------- */

  function edit(key, value) {
    if (draft.preset !== 'custom') {
      // Start from what the profile shows on screen, not from its raw percentage
      if (key !== 'zram_pct') draft.zram_pct = Math.min(100, Math.max(10, Math.round(plannedMb(draft) / st.ram.total_mb * 100)));
      if (draft.preset === 'stock') {
        draft.comp = 'auto';
        draft.swappiness = st.stock.swappiness === null ? 100 : st.stock.swappiness;
      }
    }
    draft.preset = 'custom';
    draft[key] = value;
    paintDraft();
  }

  function choosePreset(name) {
    draft.preset = name;
    var values = PRESETS[name];
    Object.keys(values).forEach(function (k) { draft[k] = values[k]; });
    paintDraft();
  }

  function send(args) {
    if (sending) return;
    sending = true;
    epoch++;
    $('btn-apply').disabled = true;
    exec(args).then(function () {
      if (args !== 'apply') st.config = copyOf(draft);
      wasBusy = true;
    }).catch(function (err) {
      toast(err.message, 4500);
    }).then(function () {
      sending = false;
      epoch++; // a read still under way may hold the old settings
      refresh();
    });
  }

  function applyDraft() {
    var pairs = [];
    if (draft.preset === 'custom') {
      pairs.push('PRESET=custom', 'ZRAM_PCT=' + draft.zram_pct, 'COMP=' + draft.comp, 'SWAPPINESS=' + draft.swappiness, 'CACHE_PRESSURE=' + draft.cache_pressure);
    } else {
      pairs.push('PRESET=' + draft.preset);
    }
    pairs.push('SWAPFILE_MB=' + draft.swapfile_mb, 'TAKEOVER=' + draft.takeover);
    send('set ' + pairs.join(' '));
  }

  /* ---------- reading ---------- */

  function schedule() {
    clearTimeout(pollTimer);
    if (!document.hidden) pollTimer = setTimeout(refresh, st && st.job.busy ? 1000 : 4000);
  }

  function refresh() {
    if (reading) return;
    reading = true;
    var asked = epoch;
    exec('status').then(function (out) {
      var next = JSON.parse(out);
      if (asked !== epoch) return; // read before the last change was sent
      var keep = st && isDirty();
      st = next;
      failures = 0;
      if (!keep || !draft) draft = copyOf(st.config);
      $('version').textContent = st.version;
      $('settings').hidden = false;
      paintHero();
      paintDraft();
      paintFacts();
      if (wasBusy && !st.job.busy && st.job.result === 'ok') toast(NAMES[st.config.preset] + ' settings are active');
      wasBusy = st.job.busy;
    }).catch(function (err) {
      failures++;
      if (!st || failures > 1) {
        setNotice('No connection to the module', err instanceof SyntaxError ? 'It sent an answer this page cannot read.' : err.message, true, 'Retry', refresh);
        if (!st) $('hero-line').textContent = 'Memory could not be read';
      }
    }).then(function () {
      reading = false;
      if (asked !== epoch) refresh();
      else schedule();
    });
  }

  /* ---------- logs ---------- */

  function loadLogs() {
    exec('logs').then(function (out) {
      $('logs-text').textContent = out || 'No log entries yet.';
      $('logs-text').scrollTop = $('logs-text').scrollHeight;
    }).catch(function (err) { $('logs-text').textContent = err.message; });
  }

  function openLogs() {
    $('logs-sheet').hidden = false;
    document.body.classList.add('modal-open');
    $('logs-close').focus();
    loadLogs();
  }

  function closeLogs() {
    $('logs-sheet').hidden = true;
    document.body.classList.remove('modal-open');
    $('btn-logs').focus();
  }

  function copyLogs() {
    var range = document.createRange();
    range.selectNodeContents($('logs-text'));
    var sel = window.getSelection();
    sel.removeAllRanges();
    sel.addRange(range);
    var ok = false;
    try { ok = document.execCommand('copy'); } catch (e) {}
    sel.removeAllRanges();
    toast(ok ? 'Logs copied' : 'Copying is blocked here. Select the text instead.');
  }

  /* ---------- wiring ---------- */

  roundEnds($('sec-file').querySelector('.group'));

  window.addEventListener('scroll', function () {
    $('top-bar').classList.toggle('is-scrolled', window.pageYOffset > 4);
  }, { passive: true });

  $('btn-theme').onclick = function () {
    var root = document.documentElement;
    var next = root.getAttribute('data-theme') === 'dark' ? 'light' : 'dark';
    root.setAttribute('data-theme', next);
    root.style.colorScheme = next;
    try { localStorage.setItem('sb_theme', next); } catch (e) {}
  };

  [].forEach.call($('profiles').children, function (card) {
    card.onclick = function () { if (draft) choosePreset(card.getAttribute('data-preset')); };
  });

  [['in-size', 'zram_pct'], ['in-swappiness', 'swappiness'], ['in-cache', 'cache_pressure']].forEach(function (pair) {
    $(pair[0]).addEventListener('input', function () { if (draft) edit(pair[1], Number(this.value)); });
  });

  $('row-takeover').onclick = function () {
    draft.takeover = draft.takeover ? 0 : 1;
    paintDraft();
  };

  document.addEventListener('keydown', function (e) {
    if (e.key === 'Escape' && !$('logs-sheet').hidden) { closeLogs(); return; }
    var step = { ArrowRight: 1, ArrowDown: 1, ArrowLeft: -1, ArrowUp: -1 }[e.key];
    var el = document.activeElement;
    if (!step || !el || el.getAttribute('role') !== 'radio') return;
    e.preventDefault();
    var radios = [].slice.call(el.parentNode.querySelectorAll('[role="radio"]:not(:disabled)'));
    var next = radios[(radios.indexOf(el) + step + radios.length) % radios.length];
    next.click();
    next.focus();
  });

  $('btn-apply').onclick = applyDraft;
  $('btn-discard').onclick = function () { draft = copyOf(st.config); paintDraft(); };
  $('btn-logs').onclick = openLogs;
  $('logs-close').onclick = closeLogs;
  $('logs-copy').onclick = copyLogs;
  $('logs-clear').onclick = function () {
    exec('clear_logs').then(loadLogs).catch(function (err) { toast(err.message, 4500); });
  };
  $('logs-sheet').onclick = function (e) { if (e.target === this) closeLogs(); };
  document.addEventListener('visibilitychange', function () { if (document.hidden) clearTimeout(pollTimer); else refresh(); });

  refresh();
})();
