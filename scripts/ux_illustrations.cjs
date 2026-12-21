#!/usr/bin/env node
// The two README pictures: labelled illustrations drawn from the real mark, not screenshots.
//   node scripts/ux_illustrations.cjs        (needs Playwright; writes docs/ui/readme_*.png)
const fs = require('fs');
const path = require('path');
const { chromium } = require('playwright');

const root = path.resolve(__dirname, '..');
const mark = 'data:image/png;base64,' + fs.readFileSync(path.join(root, 'Resources/LogoMark.png')).toString('base64');
const out = path.join(root, 'docs/ui');

const css = `
  * { box-sizing: border-box; margin: 0; padding: 0; }
  body { width: 720px; font-family: Inter, -apple-system, sans-serif; color: #1d1c1a;
         background: linear-gradient(160deg, #f7f4ee, #e9e3d8); -webkit-font-smoothing: antialiased; }
  .note { font-size: 18px; color: #6d6961; text-align: center; padding: 22px 0 20px; }
  .label { font-size: 20px; font-weight: 600; color: #55514a; margin: 26px 0 10px 62px; }
  .pill { width: 596px; height: 68px; margin: 0 auto; border-radius: 34px; background: #fffefb; display: flex;
          align-items: center; gap: 16px; padding: 0 14px 0 20px; border: 1px solid #ded8cc;
          box-shadow: 0 10px 28px rgba(60, 50, 30, .14); }
  .pill img { width: 36px; height: 36px; }
  .text { flex: 1; font-size: 24px; white-space: nowrap; }
  .muted { color: #6d6961; }
  .step { font-size: 20px; color: #6d6961; font-variant-numeric: tabular-nums; }
  .stop { width: 42px; height: 42px; border-radius: 50%; background: #e0453a; display: grid; place-items: center; }
  .stop i { width: 14px; height: 14px; border-radius: 3px; background: #fff; }
`;

const island = `
  <div style="height:54px;background:#2a2926;position:relative">
    <div style="position:absolute;left:265px;top:0;width:190px;height:38px;background:#000;border-radius:0 0 16px 16px"></div>
  </div>
  <div class="label" style="margin-top:20px">Слушает вас</div>
  <div class="pill"><img src="${mark}"><span class="text">открой YouTube в Brave</span></div>
  <div class="label">Работает — «Стоп» всегда под рукой</div>
  <div class="pill"><img src="${mark}"><span class="text muted">Открываю YouTube</span><span class="step">2/3</span><span class="stop"><i></i></span></div>
  <div class="label">Не обещает того, что не проверил</div>
  <div class="pill"><img src="${mark}"><span class="text muted">Не проверено: нажато «Пуск»</span></div>
  <div class="note">Иллюстрация интерфейса, не снимок экрана</div>`;

const pointer = `<svg width="34" height="42" viewBox="0 0 17 21"><path d="M1 1v16l4.2-3.8 2.7 6.3 3-1.3-2.7-6.1h5.6z" fill="#000" stroke="#fff" stroke-width="1.4"/></svg>`;

const flight = `
  <div style="position:relative;height:470px">
    <div style="position:absolute;left:58px;top:64px;width:604px;height:378px;background:#fffefb;border:1px solid #ded8cc;border-radius:18px;box-shadow:0 16px 40px rgba(60,50,30,.14)">
      <div style="display:flex;gap:9px;padding:18px">${['#e8695f', '#eab84a', '#62b957'].map(c => `<i style="width:14px;height:14px;border-radius:50%;background:${c}"></i>`).join('')}</div>
      ${[[58, 430], [96, 330], [134, 390]].map(([y, w]) => `<i style="position:absolute;left:34px;top:${y + 6}px;width:${w}px;height:13px;border-radius:7px;background:#e7e2d8"></i>`).join('')}
      <div style="position:absolute;left:222px;top:224px;width:160px;height:54px;border-radius:12px;background:#2f5cad;color:#fff;font-size:22px;font-weight:600;display:grid;place-items:center;box-shadow:0 0 0 7px rgba(47,92,173,.22)">Сохранить</div>
    </div>
    <svg style="position:absolute;left:0;top:0" width="720" height="470" fill="none">
      <path d="M360 40 C 600 70, 590 240, 448 330" stroke="#8a857a" stroke-width="2.5" stroke-dasharray="3 9" stroke-linecap="round"/>
    </svg>
    <div style="position:absolute;left:268px;top:14px;width:184px;height:44px;border-radius:22px;background:#fffefb;border:1px solid #ded8cc;display:flex;align-items:center;justify-content:center;gap:10px;font-size:19px;color:#6d6961">
      <img src="${mark}" width="24" height="24">Выполняю</div>
    <img src="${mark}" style="position:absolute;left:429px;top:330px;width:60px;height:60px;filter:drop-shadow(0 6px 8px rgba(0,0,0,.25))">
    <div style="position:absolute;left:386px;top:396px;padding:9px 16px;border-radius:20px;background:#2a2926;color:#fff;font-size:20px;white-space:nowrap">Нажимаю «Сохранить»</div>
    <div style="position:absolute;left:104px;top:318px">${pointer}</div>
    <div style="position:absolute;left:92px;top:366px;font-size:20px;color:#55514a;line-height:1.3">Ваш указатель<br>остаётся на месте</div>
  </div>
  <div class="note">Иллюстрация: талисман летит к цели, мышь не двигается</div>`;

(async () => {
  const browser = await chromium.launch();
  const page = await browser.newPage({ viewport: { width: 720, height: 400 }, deviceScaleFactor: 2 });
  for (const [name, body] of [['readme_island', island], ['readme_mascot', flight]]) {
    await page.setContent(`<!doctype html><meta charset="utf-8"><style>${css}</style><body>${body}</body>`, { waitUntil: 'load' });
    const height = await page.evaluate(() => document.body.scrollHeight);
    await page.screenshot({ path: path.join(out, `${name}.png`), clip: { x: 0, y: 0, width: 720, height }, fullPage: true });
    console.log(`docs/ui/${name}.png 1440×${height * 2}`);
  }
  await browser.close();
})();
