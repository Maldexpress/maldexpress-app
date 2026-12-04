// Builds one small page per approved item (i/<id>/index.html) and per store
// (s/<id>/index.html) so a shared link shows that item's photo, name and
// price in WhatsApp, Viber, Facebook, X... Those apps read the page's og:
// tags without running JavaScript, and the app itself is one static page,
// so every link used to show the same generic preview. Each page sends
// people straight on to the app (?item= / ?store=). Pages for items that
// are gone are removed. Run by .github/workflows/share-pages.yml (every
// 30 minutes) or by hand: node tools/build-share-pages.mjs
// Uses the public (anon) key, which only sees approved, unpaused items.
import { readFileSync, writeFileSync, mkdirSync, rmSync, readdirSync, existsSync } from 'node:fs';
import { join, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';

const ROOT = join(dirname(fileURLToPath(import.meta.url)), '..');
const SITE = 'https://maldexpress.github.io/maldexpress-app/';
const html = readFileSync(join(ROOT, 'index.html'), 'utf8');
const SB_URL = (html.match(/const SUPABASE_URL = "([^"]+)"/) || [])[1];
const SB_KEY = (html.match(/const SUPABASE_ANON_KEY = "([^"]+)"/) || [])[1];
if (!SB_URL || !SB_KEY) throw new Error('Supabase URL / key not found in index.html');
const FALLBACK_IMG = SITE + 'icons/icon-512.png';

async function selectAll(table, cols, filter = '') {
  const out = [];
  for (let from = 0; ; from += 1000) {
    const r = await fetch(`${SB_URL}/rest/v1/${table}?select=${cols}${filter}&order=id`, {
      headers: { apikey: SB_KEY, Authorization: `Bearer ${SB_KEY}`, Range: `${from}-${from + 999}` } });
    if (!r.ok) throw new Error(`${table}: HTTP ${r.status} ${await r.text()}`);
    const rows = await r.json(); out.push(...rows);
    if (rows.length < 1000) return out;
  }
}
const esc = s => String(s == null ? '' : s).replace(/&/g, '&amp;').replace(/"/g, '&quot;').replace(/</g, '&lt;').replace(/>/g, '&gt;');
const money = n => 'MVR ' + Number(n || 0).toFixed(2);
const clip = (s, n) => { s = String(s || '').replace(/\s+/g, ' ').trim(); return s.length > n ? s.slice(0, n - 1) + '…' : s; };
const safeId = id => /^[A-Za-z0-9_-]{1,80}$/.test(id);

function page({ title, desc, img, url, target, type }) {
  return `<!doctype html>
<html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>${esc(title)} | Maarukeytu</title>
<meta name="description" content="${esc(desc)}">
<meta property="og:type" content="${type}">
<meta property="og:site_name" content="Maarukeytu.app by Worldives">
<meta property="og:title" content="${esc(title)}">
<meta property="og:description" content="${esc(desc)}">
<meta property="og:image" content="${esc(img)}">
<meta property="og:url" content="${esc(url)}">
<meta name="twitter:card" content="summary_large_image">
<meta name="twitter:title" content="${esc(title)}">
<meta name="twitter:description" content="${esc(desc)}">
<meta name="twitter:image" content="${esc(img)}">
<link rel="canonical" href="${esc(url)}">
<meta http-equiv="refresh" content="0; url=${esc(target)}">
<script>location.replace(${JSON.stringify(target)});</script>
</head><body style="font-family:system-ui,sans-serif;padding:24px">
<p><a href="${esc(target)}">Open ${esc(title)} on Maarukeytu</a></p>
</body></html>
`;
}

function syncDir(dir, pages) {
  const base = join(ROOT, dir);
  mkdirSync(base, { recursive: true });
  let written = 0, removed = 0;
  for (const [id, body] of pages) {
    const f = join(base, id, 'index.html');
    if (existsSync(f) && readFileSync(f, 'utf8') === body) continue;
    mkdirSync(join(base, id), { recursive: true }); writeFileSync(f, body); written++;
  }
  for (const name of readdirSync(base)) if (!pages.has(name)) { rmSync(join(base, name), { recursive: true, force: true }); removed++; }
  return { written, removed, total: pages.size };
}

const stores = await selectAll('businesses', 'id,name,logo_url,storefront');
const storeById = new Map(stores.map(b => [b.id, b]));
const items = await selectAll('items', 'id,business_id,name,price,discount_percent,image_url,images,listing_type,description,approval_status,paused',
  '&approval_status=eq.approved');

const itemPages = new Map();
for (const it of items) {
  if (it.paused || !safeId(it.id)) continue;
  const biz = storeById.get(it.business_id);
  const price = Number(it.price || 0) * (1 - Number(it.discount_percent || 0) / 100);
  const type = it.listing_type || 'buy_now';
  const priceText = type === 'auction' ? 'Auction' : type === 'rental' ? `${money(price)} to rent` : money(price);
  const img = it.image_url || (Array.isArray(it.images) && it.images[0]) || FALLBACK_IMG;
  const desc = [priceText, biz ? `at ${biz.name}` : '', clip(it.description, 140)].filter(Boolean).join(' · ');
  itemPages.set(it.id, page({ title: clip(it.name, 90), desc, img, url: `${SITE}i/${it.id}/`, target: `../../?item=${encodeURIComponent(it.id)}`, type: 'product' }));
}
const storePages = new Map();
for (const b of stores) {
  if (!safeId(b.id)) continue;
  const slide = b.storefront && Array.isArray(b.storefront.slides) && b.storefront.slides.find(s => s && s.image);
  const img = b.logo_url || (slide && slide.image) || FALLBACK_IMG;
  const n = items.filter(i => i.business_id === b.id && !i.paused).length;
  storePages.set(b.id, page({ title: b.name, desc: `${n} item${n === 1 ? '' : 's'} on Maarukeytu. Shop and get it delivered across the Maldives.`, img, url: `${SITE}s/${b.id}/`, target: `../../?store=${encodeURIComponent(b.id)}`, type: 'website' }));
}
console.log('items', JSON.stringify(syncDir('i', itemPages)), 'stores', JSON.stringify(syncDir('s', storePages)));
