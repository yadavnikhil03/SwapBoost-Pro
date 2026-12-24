// Serves webroot/ with a simulated phone, to work on the WebUI in a desktop browser.
//   node tools/preview.mjs [port]     then open http://127.0.0.1:8017/?scene=busy
// Scenes: ready, stock, managed, nozram, paused, busy, error, offline
import http from 'node:http';
import fs from 'node:fs';
import path from 'node:path';

const root = path.join(import.meta.dirname, '..', 'webroot');
const port = Number(process.argv[2] || 8017);
const types = { '.html': 'text/html', '.css': 'text/css', '.js': 'text/javascript' };

function phone() {
  const scene = new URLSearchParams(location.search).get('scene') || 'ready';
  if (scene === 'offline') return;
  const presets = { light: [33, 'auto', 60, 100], balanced: [50, 'auto', 100, 80], max: [75, 'zstd', 160, 60], stock: [50, 'auto', 100, 80] };
  const s = {
    version: 'v2.0.0',
    system: { android: '17', sdk: 37, model: 'Sample phone', kernel: '6.12.38-android16-5-gabcdef123456-ab13579246', manager: 'KernelSU', mmd: true },
    ram: { total_mb: 7563, available_mb: 2710, pressure: 0.42 },
    zram: { supported: true, active: true, managed: false, name: 'zram0', size_mb: 3781, target_mb: 3781, algo: 'lz4', algos: 'lzo-rle lzo lz4 lz4hc zstd deflate 842', orig_kb: 1998848, compressed_kb: 640000, held_kb: 672768 },
    swapfile: { active: false, size_mb: 0, used_kb: 0, storage_free_mb: 9100 },
    vm: { swappiness: 100, cache_pressure: 80 },
    stock: { zram_mb: 3072, algo: 'lz4', swappiness: 60 },
    config: { preset: 'balanced', zram_pct: 50, comp: 'auto', swappiness: 100, cache_pressure: 80, swapfile_mb: 0, takeover: 0 },
    job: { busy: false, paused: false, step: '', result: 'ok', message: '' },
  };
  if (scene === 'stock') { s.config.preset = 'stock'; s.zram.size_mb = 3072; s.zram.orig_kb = 0; s.zram.held_kb = 0; }
  if (scene === 'managed') s.zram.managed = true;
  if (scene === 'nozram') Object.assign(s.zram, { supported: false, active: false, size_mb: 0, algos: '', algo: '' }), s.stock.zram_mb = 0;
  if (scene === 'paused') s.job.paused = true;
  if (scene === 'busy') s.job = { busy: true, paused: false, step: 'Writing the swapfile', result: '', message: '' };
  if (scene === 'error') s.job = { busy: false, paused: false, step: '', result: 'note', message: 'Memory is too full to resize zRAM now. Reboot to finish.' };
  window.calls = [];
  window.ksu = {
    exec(cmd, _options, cb) {
      const [, , verb, ...args] = cmd.split(' ');
      if (verb !== 'status') window.calls.push([verb, ...args].join(' '));
      let out = '';
      if (verb === 'logs') out = '2026-12-25 01:42:10  Applying balanced\n2026-12-25 01:42:10  ROM defaults: zRAM 3072 MB lz4, swappiness 60\n2026-12-25 01:42:11  zRAM 3781 MB, lz4';
      if (verb === 'set' || verb === 'apply') {
        const c = s.config;
        for (const a of args) {
          const [k, v] = a.split('=');
          const key = k.toLowerCase();
          c[key] = /^\d+$/.test(v) ? Number(v) : v;
          if (key === 'preset' && presets[v]) [c.zram_pct, c.comp, c.swappiness, c.cache_pressure] = presets[v];
        }
        s.job = { busy: true, paused: false, step: 'Resizing zRAM', result: '', message: '' };
        setTimeout(() => {
          const mb = Math.floor(s.ram.total_mb * c.zram_pct / 100);
          s.zram.size_mb = c.preset === 'stock' ? s.stock.zram_mb : mb;
          Object.assign(s.zram, { orig_kb: 0, held_kb: 0 });
          s.swapfile = { ...s.swapfile, active: c.swapfile_mb > 0, size_mb: c.swapfile_mb };
          s.job = { busy: false, paused: false, step: '', result: 'ok', message: '' };
        }, 1200);
      }
      if (verb === 'status') out = JSON.stringify(s);
      setTimeout(() => window[cb](0, out, ''), 40);
    },
  };
}

http.createServer((req, res) => {
  const name = new URL(req.url, 'http://x').pathname.replace(/\/$/, '/index.html');
  const file = path.join(root, path.normalize(name));
  if (!file.startsWith(root) || !fs.existsSync(file)) { res.writeHead(404).end(); return; }
  let body = fs.readFileSync(file);
  if (name === '/index.html') body = String(body).replace('<script src="app.js">', `<script>(${phone})()</script><script src="app.js">`);
  res.writeHead(200, { 'content-type': types[path.extname(file)] || 'application/octet-stream' }).end(body);
}).listen(port, '127.0.0.1', () => console.log(`http://127.0.0.1:${port}/`));
