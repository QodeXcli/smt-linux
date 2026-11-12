// Offline test of the demonstration banner on webui/placement-studio.html and the label of the link to it in webui/operator-console.html (H3, 2026-11-11).
//
//   node scripts/test_studio_banner.mjs [path/to/webui-dir]
//
// placement-studio.html (served by the host at /legacy) is a DEMONSTRATION page: it is not connected to the machine, it sends nothing to it, and every number on it is invented
// (a sample component list and a drawn board). It was reachable from the operator console with a plain label, so an operator could take its numbers for the machine's. The
// page now carries a Persian banner at the top of the window (in one sticky wrapper with the page's own header, sized by its text), and the console's link says «demonstration,
// no connection to the machine».
//
// What is checked (text-level: this page has no build step and no DOM here; a real browser was not used):
//   1. the banner exists ONCE, is a role="note" Persian block, comes before the page's own header, and says in words that the page is a demonstration (نمایشی), that it has no
//      connection to the machine (هیچ اتصالی به دستگاه ندارد) and that its numbers are invented (ساختگی);
//   2. it is STUCK at the top of the window with the page's own header in ONE wrapper (.top-wrap: sticky, top 0, a z-index that is the largest on the page), it cannot be hidden by
//      the page's own rules, and it SIZES ITSELF: no fixed height, no overflow:hidden, no --demo-h written down, so a long Persian sentence on a narrow window wraps to as many
//      lines as it needs and none of it is cut (a banner that clipped «all numbers are invented» would defeat itself);
//   3. the claim «no connection to the machine» is TRUE of the page as it stands: no fetch, XMLHttpRequest, WebSocket, EventSource, sendBeacon, no /api/ path, no form post.
//      (The two Google Fonts links are a cosmetic stylesheet and carry nothing from or to the machine.) If a later change gives the page a connection, this test fails and the
//      banner's words have to be revisited with it;
//   4. the console's link to the page is labelled as a demonstration with no connection to the machine, still points at placement-studio.html, and has a Persian title;
//   5. the host still serves the page at /legacy, and the file still exists (the page was NOT deleted and its parser was NOT ported: that is a separate decision).
//
// WARNING Nothing here is a safety function and none is added: a banner moves nothing and refuses nothing. It tells a person the page is not the machine; it does not stop them
// acting on it. The standing residuals are unchanged: a single-channel E-stop that needs a person, and it is the only stop known to reach all three controllers; no external
// device monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit (the soft limits live only in the PowerShell host); racking (Y1 against Y2)
// undetected; the vendor boards acknowledge nothing, so a Z height is a belief; the effect of 106r on a Z lift is unproven. Not verified here: a real browser (the banner's look
// and its fit on a phone were not seen), PowerShell 5.1, the machine, a native reading of the Persian.
import { readFileSync, existsSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const here = dirname(fileURLToPath(import.meta.url));
const webDir = resolve(process.argv[2] || join(here, '..', 'webui'));
const studioPath = join(webDir, 'placement-studio.html');
const consolePath = join(webDir, 'operator-console.html');
const serverPath = join(here, '..', 'webui-server.ps1');

let failures = 0;
function report(name, ok, detail) {
  if (ok) console.log(`PASS ${name}`);
  else { console.log(`FAIL ${name}` + (detail ? ` (${detail})` : '')); failures++; }
}

report('the studio page exists (it was not deleted)', existsSync(studioPath), studioPath);
report('the console page exists', existsSync(consolePath), consolePath);
if (!existsSync(studioPath) || !existsSync(consolePath)) { console.log(`failures: ${failures}`); process.exit(1); }

const studio = readFileSync(studioPath, 'utf8');
const consoleHtml = readFileSync(consolePath, 'utf8');
const server = readFileSync(serverPath, 'utf8');

// ---- 1. the banner ---------------------------------------------------------------------------------------------------------------------------------------------------------
const bannerOpen = [...studio.matchAll(/<div\b[^>]*\bid="demoBanner"[^>]*>/g)];
report('the banner exists exactly once', bannerOpen.length === 1, String(bannerOpen.length));
const bannerStart = bannerOpen.length ? bannerOpen[0].index : -1;
const bannerEnd = bannerStart >= 0 ? studio.indexOf('</div>', bannerStart) : -1;
const bannerTag = bannerOpen.length ? bannerOpen[0][0] : '';
const bannerText = bannerStart >= 0 && bannerEnd > bannerStart ? studio.slice(bannerStart + bannerTag.length, bannerEnd) : '';
report('the banner is a role="note" Persian right-to-left block with the demo-banner class', /\brole="note"/.test(bannerTag) && /\blang="fa"/.test(bannerTag) && /\bdir="rtl"/.test(bannerTag) && /\bclass="demo-banner"/.test(bannerTag), bannerTag);
report('it says the page is a demonstration («نمایشی»)', bannerText.includes('نمایشی'), bannerText.slice(0, 80));
report('it says the page has no connection to the machine («هیچ اتصالی به دستگاه ندارد»)', bannerText.includes('هیچ اتصالی به دستگاه ندارد'), bannerText.slice(0, 120));
report('it says the numbers are invented («ساختگی»)', bannerText.includes('ساختگی'), bannerText.slice(0, 160));
report('it points the operator at the page to work in (index.html)', bannerText.includes('index.html'), bannerText.slice(-80));
const headerAt = studio.search(/<header\b/);
report('the banner comes before the page\'s own header, inside the body', bannerStart > studio.indexOf('<body') && headerAt > bannerStart, `${bannerStart} < ${headerAt}`);
report('the banner is not emptied or hidden inline (no display:none, hidden attribute or visibility:hidden on it)', !/\bhidden\b/.test(bannerTag) && !/display\s*:\s*none|visibility\s*:\s*hidden/.test(bannerTag), bannerTag);

// ---- 2. stuck at the top with the header, above everything, sized by its text ------------------------------------------------------------------------------------------------------
const ruleOf = sel => { const m = studio.match(new RegExp(sel.replace(/[.*+?^${}()|[\]\\]/g, '\\$&') + '\\s*\\{([^}]*)\\}')); return m ? m[1] : ''; };
const bannerRule = ruleOf('.demo-banner');
const wrapRule = ruleOf('.top-wrap');
const wrapOpen = [...studio.matchAll(/<div\b[^>]*\bclass="top-wrap"[^>]*>/g)];
const wrapAt = wrapOpen.length ? wrapOpen[0].index : -1;
const headerClose = studio.indexOf('</header>');
const wrapCloseAt = headerClose >= 0 ? studio.indexOf('</div>', headerClose) : -1;
report('the wrapper (.top-wrap) exists once, opens BEFORE the banner and closes right after the page\'s own header (the banner and the header are its two children)',
  wrapOpen.length === 1 && wrapAt >= 0 && wrapAt < bannerStart && wrapCloseAt > headerClose && studio.slice(headerClose + '</header>'.length, wrapCloseAt).trim() === '', `${wrapAt} < ${bannerStart}; header closes ${headerClose}, wrapper ${wrapCloseAt}`);
report('the wrapper is sticky at top 0 and does not shrink away', /position\s*:\s*sticky/.test(wrapRule) && /top\s*:\s*0\b/.test(wrapRule) && /flex\s*:\s*none/.test(wrapRule), wrapRule.slice(0, 120));
const zs = [...studio.matchAll(/z-index\s*:\s*(-?\d+)/g)].map(m => +m[1]);
const wrapZ = +((wrapRule.match(/z-index\s*:\s*(-?\d+)/) || [])[1] ?? NaN);
report('the wrapper\'s z-index is the largest on the page (nothing covers the banner)', Number.isFinite(wrapZ) && zs.length > 1 && wrapZ === Math.max(...zs) && zs.filter(z => z === wrapZ).length === 1, `wrapper ${wrapZ}, all ${zs.join(',')}`);
report('the banner SIZES ITSELF: no fixed height or max-height, no overflow:hidden or clip, no line clamp, no nowrap, and no --demo-h anywhere on the page (nothing is cut on a narrow window)',
  bannerRule.length > 0 && !/(?:^|[;\s])(?:height|max-height)\s*:/.test(bannerRule) && !/overflow\s*:\s*(?:hidden|clip)/.test(bannerRule) && !/line-clamp|white-space\s*:\s*nowrap|text-overflow/.test(bannerRule) && !/--demo-h/.test(studio), bannerRule.slice(0, 200));
report('the banner is not fixed or absolute (it is in the flow, inside the wrapper), so it covers no content and needs no padding on the body', !/position\s*:\s*(?:fixed|absolute)/.test(bannerRule));
report('nothing in the page hides it (no rule on .demo-banner or #demoBanner sets display:none or visibility:hidden elsewhere)', !/(\.demo-banner|#demoBanner)[^{]*\{[^}]*(display\s*:\s*none|visibility\s*:\s*hidden)/.test(studio.replace(bannerRule, '')), '');
const bodyRule = [...studio.matchAll(/(?:^|\n)body\s*\{([^}]*)\}/g)].map(m => m[1]).join(' ');
report('the body carries no padding-top hack for the banner', !/padding-top/.test(bodyRule), bodyRule.slice(0, 160));
const headerRule = ruleOf('header.top');
report('the page\'s own header is NOT sticky on its own any more (it follows the banner inside the wrapper, with no top offset to get wrong)', !/position\s*:\s*sticky/.test(headerRule) && !/top\s*:\s*var\(/.test(headerRule), headerRule.slice(0, 160));

// ---- 3. the claim is true: the page has no way to reach the machine ---------------------------------------------------------------------------------------------------------
const noComments = studio.replace(/\/\*[\s\S]*?\*\//g, '').replace(/<!--[\s\S]*?-->/g, '');
const banned = [
  ['fetch(', /\bfetch\s*\(/], ['XMLHttpRequest', /\bXMLHttpRequest\b/], ['WebSocket', /\bWebSocket\b/], ['EventSource', /\bEventSource\b/], ['sendBeacon', /\bsendBeacon\b/],
  ['/api/ path', /["'`]\/api\//], ['a form post', /<form\b[^>]*\b(action|method)\s*=/i], ['import()', /\bimport\s*\(/], ['<script src>', /<script\b[^>]*\bsrc\s*=/i],
  ['<iframe>', /<iframe\b/i], ['navigator.', /\bnavigator\s*\./],
];
for (const [name, re] of banned) report(`the page has no ${name}`, !re.test(noComments), (noComments.match(re) || [''])[0]);
const links = [...noComments.matchAll(/<link\b[^>]*>/gi)].map(m => m[0]);
report('the only <link> elements are the Google Fonts ones (cosmetic; nothing from or to the machine)', links.length >= 1 && links.every(l => /fonts\.(googleapis|gstatic)\.com/.test(l)), links.join(' | ').slice(0, 200));
const hrefs = [...noComments.matchAll(/\b(?:href|src|action)\s*=\s*"([^"]*)"/gi)].map(m => m[1]).filter(h => !/^#/.test(h) && !/fonts\.(googleapis|gstatic)\.com/.test(h));
report('and no other link, source or action points anywhere (no address of the machine in the page)', hrefs.length === 0, hrefs.join(' | ').slice(0, 200));
report('no address of a controller (192.168.x.x) in the page', !/\b192\.168\.\d+\.\d+\b/.test(noComments), (noComments.match(/\b192\.168\.\d+\.\d+\b/) || [''])[0]);

// ---- 4. the console's link --------------------------------------------------------------------------------------------------------------------------------------------------
const linkTags = [...consoleHtml.matchAll(/<a\b[^>]*\bhref="placement-studio\.html"[^>]*>([\s\S]*?)<\/a>/g)];
report('the console has exactly one link to placement-studio.html', linkTags.length === 1, String(linkTags.length));
const linkTag = linkTags.length ? linkTags[0][0] : '';
const linkLabel = linkTags.length ? linkTags[0][1].replace(/<[^>]*>/g, '').trim() : '';
report('its label says it is a demonstration («نمایشی») with no connection to the machine («بدون اتصال به دستگاه»)', linkLabel.includes('نمایشی') && linkLabel.includes('بدون اتصال به دستگاه'), linkLabel);
report('its label still names the page (Placement Studio), so the operator knows which page it is', linkLabel.includes('Placement Studio'), linkLabel);
const titleAttr = (linkTag.match(/\btitle="([^"]*)"/) || [])[1] || '';
report('its title attribute is Persian and says it is not connected and its numbers are invented', titleAttr.includes('نمایشی') && titleAttr.includes('ساختگی') && /[؀-ۿ]/.test(titleAttr), titleAttr);
report('the link still points at placement-studio.html (the page was not moved or deleted)', /href="placement-studio\.html"/.test(linkTag));

// ---- 5. the host still serves it at /legacy ----------------------------------------------------------------------------------------------------------------------------
report('the host still serves /legacy from placement-studio.html', /\$urlPath\s+-eq\s+"\/legacy"\s*\)\s*\{\s*\$filePath\s*=\s*Join-Path\s+\$webuiDir\s+"placement-studio\.html"/.test(server));

console.log(`failures: ${failures}`);
process.exit(failures ? 1 : 0);
