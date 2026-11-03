// Offline test of the page's REFUSAL_FA entry for the head PLC's software stop (webui/index.html; docs/HEAD-BACKEND.md section 8.3,
// step S6). The entry is the one whose text begins "SOFTWARE STOP (head PLC): ", placed before the vendor's "SOFTWARE STOP: " entry.
// The test reads the page and the server, takes the entry's source text out of the page, evaluates that one entry alone (it needs no
// other part of the page), and runs it on the English text the server writes for each head outcome.
//
//   node scripts/test_head_plc_ui_strings.mjs [path/to/index.html] [path/to/webui-server.ps1]
//
// What it checks: the entry exists and comes before the vendor entry; its pattern does not match the vendor's text; each literal fragment
// of the server's English text that the entry depends on is present in webui-server.ps1 (so the mirror below is the server's text, not a
// guess); for each of the three head outcomes, with and without an unsent gantry frame and with and without the ZMC's two commands, the
// Persian text carries the E-stop sentence and the 106r warning word for word, carries the gantry board's no-acknowledgement sentence, names
// an unsent gantry frame, and never uses the vendor's "no board confirms receipt" wording; the three head outcomes read differently.
//
// It runs no PowerShell and it sends nothing. A green run says that the page shows the words its code intends for the text it is given.
// It says nothing about the machine. An ACKNOWLEDGED head leg is the PLC's latch of STOP_REQ, not a stopped axis (residual 11 of
// docs/HEAD-BACKEND.md). The standing residuals are unchanged: the E-stop is single-channel and needs a person, and it is the only stop known
// to reach all three controllers; there is no external device monitoring (EDM) and no guard interlock; no controller or drive enforces a
// travel limit; Y1/Y2 racking is undetected; the vendor boards acknowledge nothing; under plc-t13 and plc-machine no head stop is fired.
import { readFileSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const here = dirname(fileURLToPath(import.meta.url));
const pagePath = process.argv[2] ? resolve(process.argv[2]) : join(here, '..', 'webui', 'index.html');
const serverPath = process.argv[3] ? resolve(process.argv[3]) : join(here, '..', 'webui-server.ps1');

let failures = 0;
function check(ok, name, detail = '') {
  if (ok) console.log(`PASS ${name}`);
  else { console.log(`FAIL ${name}` + (detail ? ` (${detail})` : '')); failures++; }
}

const html = readFileSync(pagePath, 'utf8');
const server = readFileSync(serverPath, 'utf8');

// The entry's source: from its pattern to the close of its arrow function, "  }]" on a line of its own.
const startToken = '[/^SOFTWARE STOP \\(head PLC\\): /, (msg) => {';
const vendorToken = '[/^SOFTWARE STOP: /, (msg) => ';
const start = html.indexOf(startToken);
const vendorAt = html.indexOf(vendorToken);
check(start >= 0, 'the page has the head PLC entry for "SOFTWARE STOP (head PLC): "');
check(start >= 0 && vendorAt > start, 'the head PLC entry comes before the vendor "SOFTWARE STOP: " entry');
if (start < 0) { console.log(`${failures} check(s) failed`); process.exit(1); }
const endToken = '\n  }]';
const endAt = html.indexOf(endToken, start);
check(endAt > start, 'the entry closes with "  }]" on its own line');
const entrySource = html.slice(start, endAt + endToken.length);
let entry = null;
try { entry = (new Function('return ' + entrySource))(); } catch (e) { entry = null; }
check(Array.isArray(entry) && entry.length === 2 && entry[0] instanceof RegExp && typeof entry[1] === 'function',
  'the entry evaluates to a [pattern, function] pair', entry ? '' : 'it did not evaluate');
if (!Array.isArray(entry) || typeof entry[1] !== 'function') { console.log(`${failures} check(s) failed`); process.exit(1); }
const [pattern, render] = entry;

// The server's English text, as webui-server.ps1 writes it. Each fragment the entry depends on must be in the server source.
const fragments = [
  "'SOFTWARE STOP (head PLC): the head PLC leg is '",
  "'NOT SENT (this PC could not send them): '",
  "'no gantry board frame was left unsent, and the gantry board acknowledges nothing. '",
  "'The ZMC is not connected, so nothing was sent to it. '",
  "'RAPIDSTOP(2) and WDOG=0 went to the ZMC. '",
  '"WARNING: 106r is inferred, not proven - use the E-stop if anything keeps moving."',
];
for (const f of fragments) check(server.includes(f), 'the server writes this fragment: ' + f.slice(0, 60));

function serverText(head, unsent, zmcSent) {
  let t = 'SOFTWARE STOP (head PLC): the head PLC leg is ' + head + '. ';
  t += unsent.length ? 'NOT SENT (this PC could not send them): ' + unsent.join(', ') + '. '
    : 'no gantry board frame was left unsent, and the gantry board acknowledges nothing. ';
  t += zmcSent ? 'RAPIDSTOP(2) and WDOG=0 went to the ZMC. ' : 'The ZMC is not connected, so nothing was sent to it. ';
  t += 'WARNING: 106r is inferred, not proven - use the E-stop if anything keeps moving.';
  return t;
}

const vendorText = 'SOFTWARE STOP: stop frames to the vendor boards (106r head; 101n, 102n, 106r gantry), then RAPIDSTOP(2) and WDOG=0 to the ZMC. WARNING: 106r is inferred, not proven - use the E-stop if anything keeps moving.';
check(!pattern.test(vendorText), 'the entry does not match the vendor text');

const eStop = 'اگر چیزی هنوز حرکت می‌کند، E-Stop را بزنید.';
const warn106 = 'اثر 106r روی Z نازل‌ها ثابت نشده';
const gantryNoAck = 'برد گانتری هیچ تأییدی برنمی‌گرداند';
const vendorWording = 'هیچ بردی رسیدن فرمان را تأیید نمی‌کند';
const heads = ['ACKNOWLEDGED', 'SENT NOT CONFIRMED', 'NOT SENT'];
const unsentSets = [[], ['013k gantry', '101n gantry']];
const headWords = new Set();
for (const head of heads) {
  for (const unsent of unsentSets) {
    for (const zmcSent of [true, false]) {
      const msg = serverText(head, unsent, zmcSent);
      const out = String(render(msg, null));
      const label = `${head}, ${unsent.length ? 'unsent gantry frames' : 'none unsent'}, ${zmcSent ? 'ZMC sent' : 'ZMC not connected'}`;
      check(pattern.test(msg), `the pattern matches the server's text (${label})`);
      check(out.includes(eStop), `the E-stop sentence is kept word for word (${label})`);
      check(out.includes(warn106), `the 106r warning is kept (${label})`);
      check(out.includes(gantryNoAck), `the gantry board's no-acknowledgement sentence is shown (${label})`);
      check(!out.includes(vendorWording), `the vendor's "no board confirms receipt" wording is not used (${label})`);
      if (unsent.length) check(out.includes('013k gantry') && out.includes('101n gantry'), `the unsent gantry frames are named (${label})`);
      if (!unsent.length) check(!out.includes('جز این‌ها'), `no unsent-frame clause without unsent frames (${label})`);
      if (head === 'ACKNOWLEDGED') check(out.includes('نمی‌دهد که محورها ایستادند'), `an acknowledgement is not described as a stopped axis (${label})`);
      headWords.add(out.slice(0, out.indexOf('.') + 1));
    }
  }
}
check(headWords.size >= 3, 'the three head outcomes read differently', `distinct leading sentences: ${headWords.size}`);

console.log(failures === 0 ? 'all checks passed' : `${failures} check(s) failed`);
process.exit(failures === 0 ? 0 : 1);
