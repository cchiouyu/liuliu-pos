// End-to-end test of the new index.html against a local PostgREST + migrated local Postgres.
// Supabase hosts are intercepted and served locally; nothing reaches the real Supabase project.
const { chromium } = require('playwright');
const crypto = require('crypto');
const fs = require('fs');
const { execSync } = require('child_process');

const SECRET = 'e2e-test-secret-e2e-test-secret-0123456789';
const PGRST = 'http://127.0.0.1:3901';
const APP = 'http://127.0.0.1:8765/index.html';
const SB = 'https://woothajzstivaydxmdcd.supabase.co';
const USERS = {
  'staff@test': { id: '00000000-0000-0000-0000-0000000000a2', password: 'correct-pass' },
  'stranger@test': { id: '00000000-0000-0000-0000-0000000000a3', password: 'correct-pass' },
};
const supabaseUmd = fs.readFileSync(__dirname + '/node_modules/@supabase/supabase-js/dist/umd/supabase.js', 'utf8');
// 大部分測試用「極簡樣式」跑（只有顯示／隱藏），最後另外用真正的 css/app.css 檢查畫面樣式。
const cssStub = '.hidden{display:none!important}.flex{display:flex}.grid{display:grid}@media (min-width:1024px){.lg\\:flex{display:flex!important}.lg\\:hidden{display:none!important}}';
const realCss = fs.readFileSync(__dirname + '/../../css/app.css', 'utf8');

const sql = (q) => execSync(`psql -h /tmp -p 5433 -U postgres -d liuliu_pos_e2e -tA -c ${JSON.stringify(q)}`).toString().trim();
const b64 = (o) => Buffer.from(JSON.stringify(o)).toString('base64url');
function jwt(payload) {
  const h = b64({ alg: 'HS256', typ: 'JWT' });
  const p = b64(payload);
  const sig = crypto.createHmac('sha256', SECRET).update(`${h}.${p}`).digest('base64url');
  return `${h}.${p}.${sig}`;
}
function session(email) {
  const u = USERS[email];
  const exp = Math.floor(Date.now() / 1000) + 3600;
  const user = { id: u.id, aud: 'authenticated', role: 'authenticated', email, app_metadata: {}, user_metadata: {}, created_at: new Date().toISOString() };
  return { access_token: jwt({ sub: u.id, role: 'authenticated', aud: 'authenticated', email, exp }), token_type: 'bearer', expires_in: 3600, expires_at: exp, refresh_token: 'r-' + u.id, user };
}

let results = [];
function check(cond, label) {
  results.push({ ok: !!cond, label });
  console.log(`${cond ? 'PASS' : 'FAIL'}  ${label}`);
}

// test knobs
const knobs = { offline: false, failProducts: false, failPromotions: false, createOrderMode: 'normal' };

async function setupRoutes(context, { realStyles = false } = {}) {
  if (!realStyles) {
    // 極簡樣式沒有店徽大小：店徽要給固定高度，不然會用原始尺寸擋住別的按鈕
    await context.addInitScript(() => document.addEventListener('DOMContentLoaded', () => {
      const st = document.createElement('style');
      st.textContent = 'img[data-store-logo] { height: 52px; width: auto; }';
      document.head.appendChild(st);
    }));
    await context.route(/\/css\/app\.css/, r => r.fulfill({ contentType: 'text/css', body: cssStub }));
  }
  await context.route('https://cdn.jsdelivr.net/**', r => r.fulfill({ contentType: 'application/javascript', body: supabaseUmd }));
  await context.route(`${SB}/**`, async (route) => {
    const req = route.request();
    const url = new URL(req.url());
    if (url.pathname.startsWith('/auth/v1/token')) {
      const body = JSON.parse(req.postData() || '{}');
      const u = USERS[body.email];
      if (u && body.password === u.password) return route.fulfill({ status: 200, contentType: 'application/json', body: JSON.stringify(session(body.email)) });
      return route.fulfill({ status: 400, contentType: 'application/json', body: JSON.stringify({ code: 400, error_code: 'invalid_credentials', msg: 'Invalid login credentials' }) });
    }
    if (url.pathname.startsWith('/auth/v1/user')) {
      const auth = req.headers()['authorization'] || '';
      const token = auth.replace(/^Bearer /, '');
      try {
        const payload = JSON.parse(Buffer.from(token.split('.')[1], 'base64url').toString());
        const email = payload.email;
        return route.fulfill({ status: 200, contentType: 'application/json', body: JSON.stringify(session(email).user) });
      } catch { return route.fulfill({ status: 401, contentType: 'application/json', body: '{"msg":"invalid token"}' }); }
    }
    if (url.pathname.startsWith('/auth/v1/logout')) return route.fulfill({ status: 204, body: '' });
    if (url.pathname.startsWith('/auth/v1/health')) {
      if (knobs.offline) return route.abort('internetdisconnected');
      return route.fulfill({ status: 200, contentType: 'application/json', headers: { 'access-control-allow-origin': '*' }, body: '{}' });
    }
    if (url.pathname.startsWith('/realtime/')) return route.abort();
    if (url.pathname.startsWith('/rest/v1/')) {
      const path = url.pathname.replace('/rest/v1', '') + url.search;
      if (knobs.failProducts && path.startsWith('/products')) return route.fulfill({ status: 503, contentType: 'text/plain', body: 'Service Unavailable' });
      if (knobs.failPromotions && path.startsWith('/promotions')) return route.fulfill({ status: 503, contentType: 'text/plain', body: 'Service Unavailable' });
      const isCreate = path.startsWith('/rpc/create_pos_order');
      if (isCreate && knobs.createOrderMode === 'drop_request') { knobs.createOrderMode = 'normal'; return route.abort('connectionreset'); }
      const headers = { ...req.headers() };
      delete headers['host'];
      const auth = headers['authorization'] || '';
      if (!/^Bearer [^.]+\.[^.]+\.[^.]+$/.test(auth)) delete headers['authorization']; // publishable key → anon (as Supabase gateway does)
      const resp = await fetch(PGRST + path, { method: req.method(), headers, body: ['GET', 'HEAD'].includes(req.method()) ? undefined : req.postData() });
      const text = await resp.text();
      if (isCreate && knobs.createOrderMode === 'drop_response') { knobs.createOrderMode = 'normal'; return route.abort('connectionreset'); }
      const outHeaders = {};
      resp.headers.forEach((v, k) => { if (!['content-encoding', 'transfer-encoding', 'content-length'].includes(k)) outHeaders[k] = v; });
      outHeaders['access-control-allow-origin'] = '*';
      return route.fulfill({ status: resp.status, headers: outHeaders, body: text });
    }
    return route.abort();
  });
}

async function newPage(browser) {
  const context = await browser.newContext({ viewport: { width: 1180, height: 820 } });
  await setupRoutes(context);
  const page = await context.newPage();
  page.on('pageerror', e => { console.log('PAGEERROR', e.message); results.push({ ok: false, label: 'page error: ' + e.message }); });
  await page.addInitScript(() => { window.__printCount = 0; window.print = () => { window.__printCount++; }; });
  // 測試環境沒有 Tailwind，橫放的雙欄格線會讓沒排版的元素互相重疊；測試只驗證功能，這裡改回單欄
  await page.addInitScript(() => document.addEventListener('DOMContentLoaded', () => {
    const st = document.createElement('style');
    st.textContent = '.hidden { display: none; } #tab-pos:not(.hidden) { display: block !important; }';
    document.head.appendChild(st);
  }));
  return { context, page };
}

const visible = (page, sel) => page.locator(sel).isVisible();
const toast = (page) => page.locator('#toast').textContent();

async function login(page, email, password) {
  await page.fill('#login-email-input', email);
  await page.fill('#access-password-input', password);
  await page.click('#login-submit-btn');
}

async function exactCash(page) {
  await page.evaluate(() => { if (payMethod !== 'cash') selectPayMethod('cash'); });
  await page.click('#cash-received');
  await page.click('#cash-numpad-modal button:has-text("剛好")');
  await page.keyboard.press('Enter');
}

async function numpad(page, value) {
  await page.waitForSelector('#numpad-modal:not(.hidden)');
  await page.click('#numpad-modal button:has-text("清除")');
  await page.keyboard.type(String(value), { delay: 60 });
  await page.keyboard.press('Enter');
}

// 按「結帳」→ 跳出核對視窗時按「確認結帳」（v1.14）
async function checkout(page) {
  await page.click('#checkout-btn');
  await page.waitForTimeout(150);
  if (await page.locator('#checkout-confirm-modal').isVisible()) await page.click('#cc-ok');
}

async function scan(page, code) {
  await page.fill('#pos-scan-input', code);
  await page.press('#pos-scan-input', 'Enter');
}

(async () => {
  const browser = await chromium.launch();
  try {
    // ---------- 1. 登入 ----------
    let { context, page } = await newPage(browser);
    await page.goto(APP);
    await page.waitForTimeout(800);
    check(await visible(page, '#pin-screen'), '未登入 → 顯示登入畫面');
    check((await page.getAttribute('#db-status-btn', 'data-state')) !== 'ok' && (await page.evaluate(() => allProducts.length)) === 0, '未登入時沒有載入任何資料');

    await login(page, 'staff@test', 'wrong');
    await page.waitForTimeout(600);
    check((await page.locator('#pin-error').textContent()).includes('帳號或密碼錯誤'), '密碼錯誤 → 顯示錯誤');

    await login(page, 'stranger@test', 'correct-pass');
    await page.waitForTimeout(800);
    check((await page.locator('#pin-error').textContent()).includes('員工名單'), '不在員工名單的帳號 → 拒絕登入');
    check(await visible(page, '#pin-screen'), '被拒絕後仍停在登入畫面');

    await login(page, 'staff@test', 'correct-pass');
    await page.waitForTimeout(1500);
    check(!(await visible(page, '#pin-screen')), '員工登入成功');
    check((await page.getAttribute('#db-status-btn', 'data-state')) === 'ok' && (await page.evaluate(() => allProducts.length)) === 3, '登入後載入 3 件商品（右上燈號變綠）');
    check((await page.locator('#staff-badge').textContent()).includes('小陸'), '右上角顯示登入員工');
    if (await visible(page, '#whats-new-modal')) await page.click('#whats-new-ok');

    // ---------- 2. 一般結帳 ----------
    // v1.25：購物車空的時候不能選付款方式
    check(await page.locator('.pay-btn.is-disabled').count() === 3, '購物車空的 → 三種付款方式都變淡');
    await page.click('.pay-btn[data-pay="cash"]', { force: true });
    check(!(await page.evaluate(() => payMethod)) && !(await visible(page, '#cash-panel')) && (await toast(page)).includes('先加入商品'), '購物車空的點「現金」→ 不會選，收現金額不出現，提示先加入商品');
    await scan(page, '107521');
    check(await page.locator('.pay-btn.is-disabled').count() === 0, '加入商品後付款方式可以點');
    // v1.25：購物車刪除要先確認
    await page.click('#cart-items .cart-row .cart-del');
    check(await visible(page, '#confirm-modal') && (await page.textContent('#confirm-modal-msg')).includes('鉛筆'), '按 × 刪除 → 先跳出確認視窗（寫出商品名稱）');
    await page.click('#confirm-modal button:has-text("取消")');
    check((await page.locator('#cart-items .cart-row').count()) === 1, '按「取消」→ 商品還在購物車');
    await page.click('#cart-items .cart-row button[aria-label="減少一件"]');
    check(await visible(page, '#confirm-modal') && (await page.locator('#cart-items .cart-row').count()) === 1, '數量減到 0 → 也要先確認');
    await page.click('#confirm-modal-ok');
    check((await page.locator('#cart-items .cart-row').count()) === 0, '按「刪除」→ 從購物車移除');
    await scan(page, '107521');
    await page.click('.pay-btn[data-pay="cash"]');
    await page.evaluate(() => { cart.length = 0; renderCart(); });
    check(!(await page.evaluate(() => payMethod)) && !(await visible(page, '#cash-panel')), '選了現金後把購物車清空 → 付款方式自動取消、收現金額收起來');
    await scan(page, '107521');
    await scan(page, '107523');
    await page.waitForTimeout(300);
    check(!(await page.evaluate(() => payMethod)) && !(await visible(page, '#cash-panel')), '付款方式預設沒選，也不顯示收現金額');
    await page.click('#checkout-btn');
    await page.waitForTimeout(200);
    check((await toast(page)).includes('請先選擇付款方式') && !(await visible(page, '#checkout-confirm-modal')), '沒選付款方式就按結帳 → 提醒先選付款方式');
    await page.click('.pay-btn[data-pay="cash"]');
    check(await visible(page, '#cash-panel'), '點「現金」→ 出現快捷金額和收現／找零');
    await checkout(page);
    await page.waitForTimeout(400);
    check(await visible(page, '#cash-numpad-modal'), '現金未輸入收現 → 要求輸入（開啟數字鍵盤）');
    await page.keyboard.type('500', { delay: 60 });
    await page.keyboard.press('Enter');
    check((await page.textContent('#checkout-btn-text')) === '結帳', '按鈕文字是「結帳」');
    await page.click('#checkout-btn');
    await page.waitForTimeout(200);
    check(await visible(page, '#checkout-confirm-modal'), '按「結帳」→ 先跳出「確認結帳？」核對視窗');
    const cc = await page.evaluate(() => ['cc-qty', 'cc-method', 'cc-total', 'cc-received', 'cc-change'].map(id => document.getElementById(id).textContent).join('|'));
    check(cc === '2 樣・共 2 件|現金|NT$ 385|NT$ 500|NT$ 115', '核對視窗顯示件數、付款方式、應收、收現、找零（' + cc + '）');
    check(!(await visible(page, '#cc-paid-note')) && (await page.textContent('#cc-ok-label')) === '確認結帳', '現金結帳 → 不顯示到帳提醒');
    await page.click('#checkout-confirm-modal button:has-text("返回修改")');
    for (const [m, name] of [['line_pay', 'LINE Pay'], ['pxpay', '全支付']]) {
      await page.evaluate(m => selectPayMethod(m), m);
      await page.click('#checkout-btn');
      await page.waitForTimeout(200);
      const note = await visible(page, '#cc-paid-note');
      const txt = await page.textContent('#cc-paid-note');
      const lbl = await page.textContent('#cc-ok-label');
      check(note && txt.includes(name) && txt.includes('NT$ 385') && lbl === '已到帳，確認結帳', name + ' 結帳 → 顯示「請先確認已到帳」提醒與金額');
      await page.click('#checkout-confirm-modal button:has-text("返回修改")');
    }
    await page.evaluate(() => selectPayMethod('cash'));
    await page.click('#checkout-btn');
    await page.waitForTimeout(200);
    await page.click('#checkout-confirm-modal button:has-text("返回修改")');
    check(!(await visible(page, '#checkout-confirm-modal')) && sql("select count(*) from orders") === '0', '按「返回修改」→ 不會結帳');
    await page.evaluate(() => { window.__chimes = 0; const orig = playCheckoutChime; window.playCheckoutChime = (...a) => { window.__chimes++; return orig(...a); }; });
    await page.click('#checkout-btn');
    await page.waitForTimeout(200);
    await page.keyboard.press('Enter');
    await page.waitForTimeout(1500);
    check((await toast(page)).includes('結帳完成'), '在核對視窗按 Enter 確認 → 結帳成功：' + (await toast(page)));
    check((await page.evaluate(() => window.__chimes)) === 1, '結帳成功時發出一次提示音');
    check((await page.evaluate(() => payMethod)) === '' && !(await visible(page, '#cash-panel')) && (await page.locator('.pay-btn.is-active').count()) === 0, '結完一單 → 付款方式回到沒選');
    await page.evaluate(() => { switchTab('print'); setPrintSubtab('general'); });
    check((await page.locator('#checkout-sound-chips [data-snd]').count()) === 12, '設定頁有 12 種提示音選項（含關閉、新增 5 種音檔）');
    // v1.42：暫停營業期間官網每 6 小時同步（UTC 0/6/12/18 點 07 分）；設定頁顯示的下一次時間要對得上
    {
      await page.waitForFunction(() => /下一次約/.test(document.getElementById('set-sync-next').textContent), null, { timeout: 3000 }).catch(() => {});
      const r = await page.evaluate(() => {
        const n = nextAutoSyncTime(new Date());
        return { text: document.getElementById('set-sync-next').textContent, ok: n.getUTCMinutes() === 7 && n.getUTCHours() % 6 === 0 && n - Date.now() > 0 && n - Date.now() <= 6 * 3600000 };
      });
      check(r.ok && /^每 6 小時自動同步一次，下一次約 \d\d:07$/.test(r.text), '設定頁：官網每 6 小時自動同步，下一次時間正確（' + r.text + '）');
      const fb = await page.evaluate(async () => (await fetch('store-logo-480.png')).status);
      check(fb === 200, '備用店徽（方形小圖）讀得到');
    }
    await page.click('#checkout-sound-chips [data-snd="meow"]');
    check((await page.evaluate(() => checkoutSoundId())) === 'meow' && (await page.getAttribute('#checkout-sound-chips [data-snd="meow"]', 'class')).includes('is-active'), '選「喵喵」→ 記住並標示選取');
    await page.click('#checkout-sound-chips [data-snd="off"]');
    check((await page.evaluate(() => checkoutSoundOn())) === false, '選「關閉」→ 不發出提示音');
    await page.click('#open-guide-btn');
    await page.waitForTimeout(300);
    check((await visible(page, '#guide-modal')) && (await page.getAttribute('#guide-frame', 'src')) === 'guide/', '設定頁按「使用說明」→ 在收銀系統裡打開說明（不離開頁面）');
    await page.click('#guide-close-btn');
    check(!(await visible(page, '#guide-modal')) && page.url().includes('index.html'), '按「回到收銀畫面」→ 關掉說明、還在收銀頁');
    {
      const soundRun = () => page.evaluate(() => {
        // 只算「真的會響」的次數（依設定開關）
        window.__addSnd = 0; const orig = playAddToCartSound;
        window.playAddToCartSound = (f, k = 'manual') => { if (f || (k === 'scan' ? scanCartSoundOn() : addCartSoundOn())) window.__addSnd++; return orig(f, k); };
        const prevTap = allowTapToAdd; allowTapToAdd = true;
        const p = allProducts.find(x => x.published && x.enabled && Number(x.price) > 0 && x.barcode);
        handleBarcodeScan(String(p.barcode), false);
        const afterScan = window.__addSnd;
        handlePosCardClick(encodeURIComponent(String(p.id)));
        const afterTap = window.__addSnd;
        addProductFromLibrary(encodeURIComponent(String(p.id)));
        const afterLib = window.__addSnd;
        allowTapToAdd = prevTap;
        const qty = cart.reduce((s, x) => s + x.qty, 0);
        cart.length = 0; renderCart();
        window.playAddToCartSound = orig;
        return [afterScan, afterTap, afterLib, qty].join(',');
      });
      const r = await soundRun();
      check(r === '1,2,3,3', '掃條碼、點商品格、商品庫按鈕加入都會「滴」一聲（' + r + '）');
      await page.evaluate(() => safeSetLocal('ll_scan_cart_sound', '0'));
      const r2 = await soundRun();
      check(r2 === '0,1,2,3', '關掉條碼槍提示音 → 掃條碼不出聲，手動加入照常（' + r2 + '）');
      await page.evaluate(() => safeSetLocal('ll_scan_cart_sound', '1'));
      check(await page.locator('#add-cart-sound-switch.on').count() === 1, '設定頁有「手動加入購物車提示音」開關（預設開）');
      await page.click('#add-cart-sound-btn');
      check((await page.evaluate(() => addCartSoundOn())) === false && await page.locator('#add-cart-sound-switch.on').count() === 0, '關掉「手動加入購物車提示音」→ 記住設定');
      await page.click('#add-cart-sound-btn');
      check(await page.locator('#scan-cart-sound-switch.on').count() === 1, '設定頁有「條碼槍掃描提示音」開關（預設開）');
      await page.click('#scan-cart-sound-btn');
      check((await page.evaluate(() => scanCartSoundOn())) === false && await page.locator('#scan-cart-sound-switch.on').count() === 0, '關掉「條碼槍掃描提示音」→ 記住設定');
      check(await page.evaluate(() => addCartSoundOn()), '手動提示音不受影響（仍是開）');
      await page.click('#scan-cart-sound-btn');
    }
    await page.click('#checkout-sound-chips [data-snd="woof"]');
    await page.waitForTimeout(800);
    check(await page.evaluate(() => !!woofBuffer && Math.abs(woofBuffer.duration - 0.45) < 0.05), '「汪汪」載入柴犬叫聲音檔（v1.25）');
    // v1.33 店長提供的 5 個結帳音檔：點選後下載並試聽
    for (const [id, dur] of [['chime', 0.75], ['marimba', 0.8], ['coin', 0.7], ['bubble', 0.8], ['game', 0.7]]) {
      await page.click(`#checkout-sound-chips [data-snd="${id}"]`);
      await page.waitForFunction((sid) => !!sampleBuffers[sid], id, { timeout: 5000 }).catch(() => {});
      check(await page.evaluate(([sid, d]) => checkoutSoundId() === sid && !!sampleBuffers[sid] && Math.abs(sampleBuffers[sid].duration - d) < 0.05, [id, dur]), `選「${id}」→ 記住並載入音檔（約 ${dur} 秒）`);
    }
    check(await page.evaluate(() => { const ctx = chimeCtx; const g = ctx.createGain(); return playSample(ctx, g, ctx.currentTime, 'coin') === true && playSample(ctx, g, ctx.currentTime, 'nope') === false; }), '音檔載好後用音檔播放；沒有的就回傳 false 改用叮咚');
    await page.click('#checkout-sound-chips [data-snd="ding"]');
    await page.evaluate(() => switchTab('pos'));
    check(sql("select count(*) from orders") === '1', '資料庫有 1 張訂單');
    check(sql("select total||'/'||cash_received||'/'||change_amount from orders") === '385/500/115', '金額 385、收現 500、找零 115 正確寫入');
    check(sql("select inventory from products where barcode='107523'") === '9', '庫存 10 → 9');
    check(sql("select count(*) from print_jobs where status='pending'") === '1', '送出 1 張待印收據');
    check(sql("select count(*) from orders where client_tx_id is not null and created_by='00000000-0000-0000-0000-0000000000a2'") === '1', '訂單帶有交易序號與結帳人員');
    check(sql("select payload->'store'->>'address' from print_jobs order by created_at limit 1") === '台中市西區忠仁街94號一樓', '收據帶有使用中樣式的店家資料（平常）');

    // ---------- 3. 回應在網路上遺失（伺服器其實已成立）→ 不重複 ----------
    await scan(page, '107522');
    await exactCash(page);
    knobs.createOrderMode = 'drop_response';
    await checkout(page);
    await page.waitForTimeout(1500);
    check(await visible(page, '#tx-confirm-modal'), '回應遺失 → 顯示「無法確認是否已結帳」');
    check(sql("select count(*) from orders") === '2', '（伺服器端其實已成立第 2 張）');
    check((await page.locator('#cart-count').textContent()).includes('1 件'), '購物車仍保留，未被清空');
    await page.click('#tx-confirm-btn');
    await page.waitForTimeout(1500);
    check(!(await visible(page, '#tx-confirm-modal')), '重新確認 → 確認已成立並關閉視窗');
    check((await toast(page)).includes('未重複扣款'), '提示：先前那筆已成立、未重複扣款');
    check(sql("select count(*) from orders") === '2', '仍然只有 2 張訂單（沒有重複開單）');
    check(sql("select inventory from products where barcode='107522'") === '9', '紙膠帶只扣 1 次庫存');
    check(sql("select count(*) from print_jobs") === '2', '收據只送出 1 次');
    check((await page.locator('#cart-count').textContent()).includes('0 件'), '確認後清空購物車');

    // ---------- 4. 回應遺失後店員直接再按一次結帳 → 不重複 ----------
    await scan(page, '107522');
    await exactCash(page);
    knobs.createOrderMode = 'drop_response';
    await checkout(page);
    await page.waitForTimeout(1500);
    await page.click('#tx-confirm-modal button:has-text("稍後再確認")');
    await checkout(page);
    await page.waitForTimeout(1500);
    check(sql("select count(*) from orders") === '3', '關掉視窗後再按結帳 → 仍只成立 1 張（共 3 張）');
    check(sql("select inventory from products where barcode='107522'") === '8', '庫存只扣 1 次（9 → 8）');

    // ---------- 5. 請求根本沒送到伺服器 → 確認沒成立 → 可再結帳 ----------
    await scan(page, '107521');
    await exactCash(page);
    knobs.createOrderMode = 'drop_request';
    await checkout(page);
    await page.waitForTimeout(1500);
    check(await visible(page, '#tx-confirm-modal'), '請求未送達 → 顯示確認視窗');
    await page.click('#tx-confirm-btn');
    await page.waitForTimeout(1200);
    check((await toast(page)).includes('沒有'), '重新確認 → 告知「沒有成立」');
    check(sql("select count(*) from orders") === '3', '確實沒有成立');
    await checkout(page);
    await page.waitForTimeout(1500);
    check(sql("select count(*) from orders") === '4', '再按結帳 → 成立 1 張');

    // ---------- 6. 清空購物車的警告 ----------
    // v1.26：平常清空整個購物車也要先確認
    await scan(page, '107521'); await scan(page, '107522');
    await page.click('button[onclick="requestClearCart()"]');
    check(await visible(page, '#confirm-modal') && (await page.textContent('#confirm-modal-msg')).includes('共 2 樣'), '按垃圾桶清空購物車 → 先跳出確認（共 2 樣）');
    await page.click('#confirm-modal button:has-text("取消")');
    check((await page.locator('#cart-items .cart-row').count()) === 2, '按「取消」→ 購物車不動');
    await page.click('button[onclick="requestClearCart()"]');
    await page.click('#confirm-modal-ok');
    check((await page.locator('#cart-items .cart-row').count()) === 0, '按「清空購物車」→ 清空');
    await scan(page, '107521');
    await exactCash(page);
    knobs.createOrderMode = 'drop_request';
    await checkout(page);
    await page.waitForTimeout(1200);
    await page.click('#tx-confirm-modal button:has-text("稍後再確認")');
    await page.click('button[onclick="requestClearCart()"]');
    await page.waitForTimeout(300);
    check((await page.locator('#confirm-modal-title').textContent()).includes('尚未確認'), '結果未確認時清空購物車 → 先警告');
    await page.click('#confirm-modal button:has-text("取消")');
    // 重新整理頁面：未確認狀態要保留並自動確認
    await page.reload();
    await page.waitForTimeout(2500);
    check((await page.locator('#cart-count').textContent()).includes('1 件'), '重新整理後購物車保留');
    check(await visible(page, '#tx-confirm-modal') || (await toast(page)).includes('沒有'), '重新整理後自動確認上一筆');
    if (await visible(page, '#tx-confirm-modal')) await page.click('#tx-confirm-modal button:has-text("稍後再確認")');
    await checkout(page);
    await page.waitForTimeout(1500);
    check(sql("select count(*) from orders") === '5', '重新整理後再結帳 → 只成立 1 張');

    // ---------- 7. 編輯商品不會覆蓋庫存；進貨 ----------
    await page.click('.nav-tab[data-tab="products"]');
    await page.waitForTimeout(200);
    check(await page.evaluate(() => getComputedStyle(document.getElementById('tab-pos')).display) === 'none' && await visible(page, '#tab-products'), 'iPad 橫放：點「商品庫」→ 結帳頁收起來、商品庫出現（v1.24 修正）');
    await page.waitForTimeout(500);
    await page.locator('#prod-table-body [data-product-group]', { hasText: '筆記本' }).locator('button:has-text("編輯")').click();
    await page.waitForTimeout(300);
    check(await page.locator('#pm-inventory').evaluate(e => e.readOnly), '編輯商品時庫存欄位唯讀');
    sql("update products set inventory = 50 where barcode='107523'"); // 模擬另一台 iPad 改動
    await page.fill('#pm-name', '筆記本（改名）');
    await page.click('#product-modal button:has-text("儲存商品")');
    await page.waitForTimeout(800);
    check(sql("select name||'/'||inventory from products where barcode='107523'") === '筆記本（改名）/50', '改名存檔後，庫存維持資料庫的 50（沒有被蓋掉）');
    await page.locator('#prod-table-body [data-product-group]', { hasText: '筆記本' }).locator('button:has-text("編輯")').click();
    await page.waitForTimeout(300);
    await page.click('button:has-text("＋ 進貨")');
    await numpad(page, '5');
    await page.waitForTimeout(800);
    check(sql("select inventory from products where barcode='107523'") === '55', '進貨 +5 → 55');
    check(sql("select count(*) from inventory_movements where reason='restock'") === '1', '進貨留下異動紀錄');
    await page.click('button:has-text("盤點（輸入實際數量）")');
    await numpad(page, '52');
    await page.waitForTimeout(800);
    check(sql("select inventory from products where barcode='107523'") === '52', '盤點實際 52 → 52');
    // v1.41：盤點什麼都沒輸入就按確定 → 不會變成 0
    await page.click('button:has-text("盤點（輸入實際數量）")');
    await page.waitForSelector('#numpad-modal:not(.hidden)');
    await page.click('#numpad-modal button:has-text("清除")');
    await page.keyboard.press('Enter');
    await page.waitForTimeout(500);
    check(await visible(page, '#numpad-modal') && (await toast(page)).includes('請先輸入數字') && sql("select inventory from products where barcode='107523'") === '52', '盤點沒輸入數字就按確定 → 提醒先輸入，庫存維持 52（不會變 0）');
    await page.keyboard.press('Escape');
    await page.waitForTimeout(200);
    await page.click('#product-modal button:has-text("取消")');

    // ---------- 7b. 官網商品：價格以官網為準 ----------
    sql("update products set easystore_variant_id = 9001, last_easystore_inventory = inventory where barcode='107521'");
    await page.evaluate(() => { allProducts.find(p => p.barcode === '107521').easystore_variant_id = 9001; });
    await page.locator('#prod-table-body [data-product-group]', { hasText: '鉛筆' }).first().locator('button:has-text("編輯")').click();
    await page.waitForTimeout(300);
    check(await visible(page, '#pm-linked-note'), '官網商品顯示「請到 EasyStore 修改」說明');
    check(await page.locator('#pm-price').isDisabled() && await page.locator('#pm-name').isDisabled(), '官網商品的價格、品名欄位鎖定');
    check(!(await page.locator('#pm-factory-barcode').isDisabled()), '官網商品仍可改原廠條碼');
    await page.fill('#pm-factory-barcode', '4900000000017');
    await page.click('#product-modal button:has-text("儲存商品")');
    await page.waitForTimeout(800);
    check(sql("select factory_barcode||'/'||price::int from products where barcode='107521'") === '4900000000017/65', '官網商品存檔只更新條碼，價格不變');
    const pencilBefore = Number(sql("select inventory from products where barcode='107521'"));
    await page.locator('#prod-table-body [data-product-group]', { hasText: '鉛筆' }).first().locator('button:has-text("編輯")').click();
    await page.waitForTimeout(300);
    await page.click('button:has-text("＋ 進貨")');
    await numpad(page, '3');
    await page.waitForTimeout(800);
    check(sql("select adjustment||'/'||reason||'/'||status from easystore_outbox order by id desc limit 1") === '3/restock/pending', '官網商品進貨 +3 → 排入待送網店');
    check(Number(sql("select inventory from products where barcode='107521'")) === pencilBefore + 3, '官網商品仍可在 POS 進貨');
    await page.click('#product-modal button:has-text("取消")');
    sql("update products set easystore_variant_id = null where barcode='107521'");
    await page.evaluate(() => { allProducts.find(p => p.barcode === '107521').easystore_variant_id = null; });

    // ---------- 8. 列印橋接 ----------
    const pendingBefore = Number(sql("select count(*) from print_jobs where status='pending'"));
    await page.click('.nav-tab[data-tab="print"]');
    await page.waitForTimeout(500);
    await page.click('[data-print-tab="bridge"]');
    await page.waitForTimeout(300);
    await page.click('#bridge-toggle-btn');
    await page.waitForTimeout(12000); // 跑 3 輪輪詢以上
    const printed = await page.evaluate(() => window.__printCount);
    check(printed === pendingBefore, `橋接列印 ${pendingBefore} 張待印收據，實際列印 ${printed} 次（沒有無限重印）`);
    check(sql("select count(*) from print_jobs where status='printed' and processed_at is not null") === String(pendingBefore), '列印後狀態正確更新為已列印');
    sql("insert into print_jobs (job_type, payload, status, created_at, queued_at) values ('receipt', '{\"order_number\":\"OLD-JOB\"}', 'pending', now() - interval '3 days', now() - interval '3 days')");
    await page.waitForTimeout(5000);
    check((await page.evaluate(() => window.__printCount)) === printed, '三天前的舊工作不會被自動列印');
    await page.click('#print-jobs-list button:has-text("重印") >> nth=0').catch(() => {});
    await page.click('#bridge-toggle-btn');

    // ---------- 9. 部分退貨 ----------
    await page.click('.nav-tab[data-tab="reports"]');
    await page.waitForTimeout(1200);
    await page.locator('#report-orders-list > div', { hasText: '筆記本' }).first().locator('button:has-text("部分退貨")').click();
    await page.waitForTimeout(300);
    await page.locator('#refund-items-list > div', { hasText: '筆記本' }).locator('button:has-text("＋")').click();
    await page.selectOption('#refund-method', 'pxpay');
    await page.click('#refund-submit-btn');
    await page.waitForTimeout(1200);
    check((await toast(page)).includes('應退 NT$ 320'), '退貨後顯示資料庫算出的應退金額：' + (await toast(page)));
    check(sql("select amount||'/'||refund_method from refunds") === '320/pxpay', '退款紀錄寫入（320、全支付）');
    // v1.23：退款算在「退款那天」、依退款方式扣
    await page.waitForTimeout(500);
    check((await page.textContent('#kpi-void')).includes('當天退款 NT$ 320'), '報表顯示當天退款 NT$ 320');
    const pxToday = await page.textContent('#kpi-pxpay');
    check(pxToday.includes('-320') || pxToday.includes('−320'), '用全支付退的錢從全支付扣：' + pxToday);
    // 把那張單移到昨天：今天的報表仍要扣掉今天退的 320，昨天的營業額維持原本收的錢
    const nbOrder = sql("select order_id from refunds limit 1");
    const todayTotalBefore = await page.textContent('#kpi-total');
    sql(`update orders set created_at = created_at - interval '1 day' where id='${nbOrder}'`);
    await page.evaluate(() => { reportCache.clear(); return loadReport(); });
    await page.waitForTimeout(800);
    const nbOrig = Number(sql(`select sum(subtotal) from order_items where order_id='${nbOrder}'`));
    const num = (t) => Number(String(t).replace(/[^0-9-]/g, ''));
    check(num(await page.textContent('#kpi-total')) === num(todayTotalBefore) - nbOrig, '昨天的單今天退貨 → 今天營業額只扣退款，不受原單影響');
    await page.evaluate(() => setReportDate(-1));
    await page.waitForTimeout(1000);
    check(num(await page.textContent('#kpi-total')) === nbOrig, '昨天的營業額維持當時收的 NT$ ' + nbOrig + '（退款不會改到昨天）');
    sql(`update orders set created_at = created_at + interval '1 day' where id='${nbOrder}'`);
    await page.evaluate(() => { reportCache.clear(); setReportDate(0); });
    await page.waitForTimeout(800);

    // ---------- 9b. v1.22 現場填價（分裝膠帶）計算機 ----------
    sql("insert into products (id, name, barcode, price, inventory) values ('00000000-0000-0000-0000-000000000009', '分裝膠帶', '107571', 0, 100000)");
    await page.evaluate(() => loadAllProducts());
    await page.waitForTimeout(800);
    await page.evaluate(() => switchTab('pos'));
    await scan(page, '107571');
    await page.waitForTimeout(300);
    check(await visible(page, '#open-price-modal'), '價格 0 的商品 → 跳出計算機（不是一般數字鍵盤）');
    check(!(await visible(page, '#numpad-modal')), '不會同時跳出一般數字鍵盤');
    // 35 加一捲、28 加一捲、40 × 3 捲（鍵盤）
    await page.keyboard.type('35'); await page.keyboard.press('+');
    await page.click('#open-price-modal .np-key:text-is("2")'); await page.click('#open-price-modal .np-key:text-is("8")'); await page.click('#oc-add');
    await page.keyboard.type('40'); await page.keyboard.press('*'); await page.keyboard.type('3');
    check((await page.textContent('#oc-total')) === '$183', '計算機合計含正在輸入的那筆：35+28+40×3 = $183');
    await page.keyboard.press('Enter');
    check((await page.locator('#oc-list .oc-row').count()) === 3 && (await page.textContent('#oc-kinds')) === '5', '加了 3 筆、捲數自動算 5（40 × 3 算 3 捲）');
    await page.locator('#oc-list .oc-row').nth(1).locator('button').click();
    check((await page.textContent('#oc-total')) === '$155' && (await page.textContent('#oc-kinds')) === '4', '刪掉 $28 那筆 → 合計 $155、4 捲');
    await page.click('.oc-kinds button[title="多一捲"]');
    check((await page.textContent('#oc-kinds')) === '5', '捲數可以手動 ＋1');
    await page.keyboard.press('Enter');
    await page.waitForTimeout(300);
    check(!(await visible(page, '#open-price-modal')), 'Enter（沒有正在輸入）→ 加入購物車並關閉計算機');
    check((await page.locator('#cart-items .cart-row', { hasText: '分裝膠帶' }).textContent()).includes('5 捲'), '購物車品項顯示「5 捲」');
    // 再加一次：不跟前一筆合併
    await scan(page, '107571');
    await page.waitForTimeout(300);
    await page.keyboard.type('155'); await page.keyboard.press('Enter'); await page.keyboard.press('Enter');
    check((await page.locator('#cart-items .cart-row', { hasText: '分裝膠帶' }).count()) === 2, '同價再加一次 → 分成兩筆，不會合在一起');
    // Esc 取消不會加入
    await scan(page, '107571');
    await page.waitForTimeout(300);
    await page.keyboard.type('99'); await page.keyboard.press('+'); await page.keyboard.type('15'); await page.keyboard.press('+');
    check((await page.locator('#oc-list .oc-row').count()) === 2 && await visible(page, '#oc-clear-all'), '有加捲時出現「清除全部」');
    await page.click('#oc-clear-all');
    check((await page.locator('#oc-list .oc-row').count()) === 2 && (await page.textContent('#oc-clear-all')).includes('確定'), '清除全部：按第一下只會問「確定清除全部？」');
    await page.click('#oc-clear-all');
    check((await page.locator('#oc-list .oc-row').count()) === 0 && (await page.textContent('#oc-total')) === '$0' && (await page.textContent('#oc-kinds')) === '0' && !(await visible(page, '#oc-clear-all')), '再按一下 → 全部清掉、合計 $0');
    await page.keyboard.type('99'); await page.keyboard.press('Escape');
    check(!(await visible(page, '#open-price-modal')) && (await page.locator('#cart-items .cart-row', { hasText: '分裝膠帶' }).count()) === 2, 'Esc 取消 → 不會加入購物車');
    // v1.28 點購物車裡的分裝膠帶 → 帶出原本的計算機明細，可以直接改
    const tapeRow = page.locator('#cart-items .cart-row', { hasText: '分裝膠帶' }).first();
    await tapeRow.locator('.cart-unit').click();
    await page.waitForTimeout(300);
    check(await visible(page, '#open-price-modal') && !(await visible(page, '#numpad-modal')), '點購物車分裝膠帶的價錢 → 打開分裝計算機（不是改單價）');
    check((await page.locator('#oc-list .oc-row').count()) === 2 && (await page.textContent('#oc-total')) === '$155' && (await page.textContent('#oc-kinds')) === '5', '帶出原本的明細：$35、$40×3，合計 $155、5 捲');
    check((await page.textContent('#oc-ok')).includes('更新購物車'), '按鈕寫「更新購物車」');
    await page.keyboard.press('Escape');
    check((await tapeRow.locator('.cr-total').textContent()) === '$155', 'Esc 不改 → 購物車那筆維持 $155');
    await tapeRow.locator('.cart-no').click();
    await page.waitForTimeout(300);
    check(await visible(page, '#open-price-modal') && (await page.locator('#oc-list .oc-row').count()) === 2, '點品名也會打開計算機');
    await page.locator('#oc-list .oc-row').nth(0).locator('button').click();
    await page.keyboard.type('45'); await page.keyboard.press('Enter');
    await page.click('.oc-kinds button[title="少一捲"]');
    await page.click('#oc-ok');
    await page.waitForTimeout(300);
    check(!(await visible(page, '#open-price-modal')) && (await page.locator('#cart-items .cart-row', { hasText: '分裝膠帶' }).count()) === 2, '更新後關閉計算機，購物車還是 2 筆（沒有多一筆）');
    check((await tapeRow.locator('.cr-total').textContent()) === '$165' && (await tapeRow.textContent()).includes('4 捲'), '刪 $35、加 $45、捲數減 1 → 那一筆變成 $165、4 捲');
    check(await page.evaluate(() => { const c = JSON.parse(localStorage.getItem('ll_active_cart') || 'null'); const it = c && (c.items || c.cart || []).find(x => x.calc); return !!it && it.calc.entries.length === 2; }), '計算機明細有存起來（重新整理後還能點開改）');
    // v1.29 分裝膠帶不顯示數量 ＋／－；更新前加入（沒有明細）的也會打開計算機
    check((await page.locator('#cart-items .cart-row', { hasText: '分裝膠帶' }).locator('.ll-step').count()) === 0, '購物車裡的分裝膠帶不顯示數量 ＋／－');
    check((await page.locator('#cart-items .cart-row', { hasNotText: '分裝膠帶' }).locator('.ll-step').count()) === (await page.locator('#cart-items .cart-row', { hasNotText: '分裝膠帶' }).count()), '其他商品照樣有數量 ＋／－');
    await page.evaluate(() => { cart.push({ product: { ...cart.find(x => x.calc).product }, qty: 1, unitPrice: 288, note: '9 捲' }); renderCart(); });
    await page.locator('#cart-items .cart-row', { hasText: '9 捲' }).locator('.cart-unit').click();
    await page.waitForTimeout(300);
    check(await visible(page, '#open-price-modal') && !(await visible(page, '#numpad-modal')) && (await page.textContent('#oc-total')) === '$288' && (await page.textContent('#oc-kinds')) === '9', '更新前加入、沒有明細的分裝膠帶 → 也打開計算機（$288 一筆、9 捲），不是單品改價');
    await page.keyboard.press('Escape');
    await page.evaluate(() => { cart.splice(cart.findIndex(x => x.note === '9 捲'), 1); renderCart(); });
    await exactCash(page);
    await checkout(page);
    await page.waitForTimeout(1500);
    check(sql("select string_agg(price||'/'||quantity||'/'||variant_name, ',' order by variant_name desc) from order_items where product_id='00000000-0000-0000-0000-000000000009'") === '165/1/4 捲,155/1/1 捲', '明細寫入：單價 165、數量 1、規格「4 捲」（不是 $1 × 155 個）');
    check(sql("select payload::text like '%4 捲%' from print_jobs order by created_at desc limit 1") === 't', '收據帶有「4 捲」');
    // 計算機開著時掃條碼：不能把條碼當成價錢
    await scan(page, '107571');
    await page.waitForTimeout(300);
    await page.keyboard.type('20', { delay: 80 }); await page.keyboard.press('+');
    await page.keyboard.type('107521'); await page.keyboard.press('Enter');
    check((await page.textContent('#oc-total')) === '$20' && (await page.locator('#oc-list .oc-row').count()) === 1, '計算機開著時條碼槍掃進來 → 不會變成 $107521');
    check((await toast(page)).includes('條碼'), '提示剛剛像是掃了條碼');
    await page.keyboard.press('Escape');
    // 移除測試用的分裝膠帶，後面的商品數量檢查維持原樣
    sql("delete from order_items where product_id='00000000-0000-0000-0000-000000000009'; delete from inventory_movements where product_id='00000000-0000-0000-0000-000000000009'; delete from easystore_outbox where product_id='00000000-0000-0000-0000-000000000009'; delete from products where id='00000000-0000-0000-0000-000000000009'");
    await page.evaluate(() => loadAllProducts());
    await page.waitForTimeout(800);

    // ---------- 9c. v1.23 部分退貨後不滿促銷門檻 → 收回促銷折扣 ----------
    await page.evaluate(() => switchTab('pos'));
    for (const c of ['107523', '107522', '107522', '107521']) { await scan(page, c); await page.waitForTimeout(150); }
    await exactCash(page);
    await checkout(page);
    await page.waitForTimeout(1500);
    const pbOrder = sql("select id from orders order by created_at desc limit 1");
    check(sql(`select total from orders where id='${pbOrder}'`) === '505', '買 555、滿 500 折 50 → 實收 505');
    await page.click('.nav-tab[data-tab="reports"]');
    await page.waitForTimeout(1200);
    await page.evaluate((id) => openRefundModal(id), pbOrder);
    await page.waitForTimeout(300);
    await page.locator('#refund-items-list > div', { hasText: '紙膠帶' }).locator('button:has-text("＋")').click();
    check(await visible(page, '#refund-promo-back') && (await page.textContent('#refund-promo-back')).includes('50'), '退 1 個紙膠帶後剩 470 → 提示促銷折扣收回 50');
    check((await page.textContent('#refund-total-amount')).includes('35'), '應退 85 − 50 = NT$ 35');
    await page.selectOption('#refund-method', 'cash');
    await page.click('#refund-submit-btn');
    await page.waitForTimeout(1200);
    check(sql(`select total from orders where id='${pbOrder}'`) === '470', '訂單變成 470（不再折 50）');
    check(sql(`select amount from refunds where order_id='${pbOrder}'`) === '35', '退款紀錄 35');
    check(sql(`select count(*) from order_items where order_id='${pbOrder}' and barcode='PROMO_BACK' and subtotal=50`) === '1', '明細加了一列「促銷折扣收回」+50');
    check((await toast(page)).includes('收回折扣'), '提示已收回促銷折扣');
    // 只退鉛筆（剩 490，還是不滿 500）之前先看：退筆記本以外都不影響；再開一次確認不會重複收回
    await page.evaluate((id) => openRefundModal(id), pbOrder);
    await page.waitForTimeout(300);
    await page.locator('#refund-items-list > div', { hasText: '鉛筆' }).locator('button:has-text("＋")').click();
    check(!(await visible(page, '#refund-promo-back')) && (await page.textContent('#refund-total-amount')).includes('65'), '已經收回過的折扣不會再收一次（退鉛筆應退 65）');
    await page.evaluate(() => closeModal('refund-modal'));
    // 這張單的營業額 = 505 − 35 = 470（原本收的 505，不因收回列變多）
    check(await page.evaluate((id) => orderOriginalTotal(currentReportOrders.find(o => String(o.id) === id)), pbOrder) === 505, '報表算這張單原本收的錢仍是 505');

    // ---------- 10. 登出 ----------
    await page.click('#staff-badge');
    await page.click('#pin-lock-btn');
    await page.click('#confirm-modal-ok');
    await page.waitForTimeout(800);
    check(await visible(page, '#pin-screen'), '登出 → 回到登入畫面');
    await context.close();

    // ---------- 11. 開啟時連不上資料庫 → 暫停結帳（不再切展示模式） ----------
    ({ context, page } = await newPage(browser));
    await page.goto(APP);
    await page.waitForTimeout(500);
    knobs.failProducts = true;
    await login(page, 'staff@test', 'correct-pass');
    await page.waitForSelector('#conn-error-screen', { state: 'visible', timeout: 25000 }).catch(() => {});
    check(await visible(page, '#conn-error-screen'), '商品讀取失敗 → 顯示「無法連線，已暫停結帳」');
    check((await page.getAttribute('#db-status-btn', 'data-state')) !== 'demo', '不會自動切換成展示模式');
    const ordersBefore = sql("select count(*) from orders");
    await page.evaluate(() => submitOrder());
    await page.waitForTimeout(500);
    check(sql("select count(*) from orders") === ordersBefore, '暫停期間無法結帳');
    knobs.failProducts = false;
    await page.click('#conn-error-screen button:has-text("重新連線")');
    await page.waitForTimeout(1500);
    check(!(await visible(page, '#conn-error-screen')) && (await page.getAttribute('#db-status-btn', 'data-state')) === 'ok', '網路恢復後按「重新連線」即可繼續');
    await context.close();

    // ---------- 12. 促銷讀取失敗 → 不套用任何促銷（不會出現示範假促銷） ----------
    ({ context, page } = await newPage(browser));
    knobs.failPromotions = true;
    await page.goto(APP);
    await page.waitForTimeout(500);
    await login(page, 'staff@test', 'correct-pass');
    await page.waitForTimeout(1500);
    await scan(page, '107523'); await scan(page, '107523');
    await page.waitForTimeout(300);
    check(!(await visible(page, '#cart-promo-box')), '促銷讀取失敗時，滿 640 元也不套用任何促銷');
    check((await page.locator('#cart-total').textContent()).includes('640'), '總額維持 640');
    knobs.failPromotions = false;
    await page.click('#db-status-btn');
    await page.click('#conn-modal button:has-text("重新載入")');
    await page.waitForTimeout(1500);
    check(await visible(page, '#cart-promo-box'), '重新載入後正確套用真正的促銷（滿 500 折 50）');
    check((await page.locator('#cart-total').textContent()).includes('590'), '總額 640 − 50 = 590');
    // v1.36：掛單前把自動促銷關掉，取回時要維持關掉（金額跟掛單時一樣）
    {
      const r = await page.evaluate(() => {
        toggleAutoPromoForCart();
        const off = getCartTotals().total;
        const rec = holdCurrentOrder(true);
        const held = rec.total;
        restoreHeldOrder(rec.id);
        return { off, held, back: getCartTotals().total, promo: autoPromoEnabled };
      });
      check(r.off === 640 && r.held === 640 && r.back === 640 && r.promo === false, `掛單時關掉自動促銷 → 取回後仍是關掉、金額一樣（${r.off}/${r.held}/${r.back}）`);
      // v1.41：刪除掛單要先確認，確認視窗蓋在掛單視窗上面
      {
        const hid = await page.evaluate(() => {
          heldOrders.unshift({ id: 'e2e-del', label: '測試掛單', createdAt: Date.now(), items: [], totalQty: 2, total: 99, note: '' });
          persistHeldOrders();
          openHeldOrdersModal();
          return 'e2e-del';
        });
        await page.waitForTimeout(200);
        await page.locator(`#held-orders-modal button[onclick="deleteHeldOrder('${hid}')"]`).click();
        await page.waitForTimeout(200);
        const onTop = await page.evaluate(() => {
          const r = document.querySelector('#confirm-modal-ok').getBoundingClientRect();
          const el = document.elementFromPoint(r.left + r.width / 2, r.top + r.height / 2);
          return !!el?.closest('#confirm-modal');
        });
        check(await visible(page, '#confirm-modal') && onTop && (await page.textContent('#confirm-modal-msg')).includes('測試掛單') && (await page.evaluate(() => heldOrders.some(h => h.id === 'e2e-del'))), '刪除掛單 → 先跳出確認（蓋在掛單視窗上、寫出掛單名稱），還沒刪');
        await page.click('#confirm-modal button:has-text("取消")');
        check(await page.evaluate(() => heldOrders.some(h => h.id === 'e2e-del')), '按「取消」→ 掛單還在');
        await page.locator(`#held-orders-modal button[onclick="deleteHeldOrder('${hid}')"]`).click();
        await page.click('#confirm-modal-ok');
        await page.waitForTimeout(200);
        check(!(await page.evaluate(() => heldOrders.some(h => h.id === 'e2e-del'))) && (await page.locator(`#held-orders-modal button[onclick="deleteHeldOrder('${hid}')"]`).count()) === 0, '按「刪除掛單」→ 才真的刪掉');
        await page.evaluate(() => closeModal('held-orders-modal'));
      }
      await page.evaluate(() => { toggleAutoPromoForCart(); });
      check((await page.locator('#cart-total').textContent()).includes('590'), '再打開自動促銷 → 回到 590');
      // 「更新內容」視窗開著時掃條碼：視窗關掉、商品照常加入
      const qBefore = await page.evaluate(() => cart.reduce((s, x) => s + x.qty, 0));
      await page.evaluate(() => showWhatsNew(true));
      check(await visible(page, '#whats-new-modal'), '打開「更新內容」視窗');
      await page.evaluate(() => document.activeElement && document.activeElement.blur());
      await page.keyboard.type('107523', { delay: 5 }); await page.keyboard.press('Enter');
      await page.waitForTimeout(300);
      const qAfter = await page.evaluate(() => cart.reduce((s, x) => s + x.qty, 0));
      check(!(await visible(page, '#whats-new-modal')) && qAfter === qBefore + 1, `視窗開著時掃條碼 → 視窗關掉、購物車 ${qBefore} → ${qAfter} 件`);
    }
    await context.close();

    // ---------- 13. 展示模式只在 ?demo=1 ----------
    ({ context, page } = await newPage(browser));
    await page.goto(APP + '?demo=1');
    await page.waitForTimeout(1200);
    check(!(await visible(page, '#pin-screen')) && await visible(page, '#demo-banner'), '?demo=1 → 不需登入、顯示展示模式提示條');
    await page.waitForFunction(() => { const i = document.querySelector('header img[data-store-logo]'); return i && i.complete && i.naturalWidth > 0; }, null, { timeout: 5000 }).catch(() => {});
    check(await page.evaluate(() => { const i = document.querySelector('header img[data-store-logo]'); return i.src.includes('store-logo-wide.png') && i.naturalWidth === 405; }), '店徽用裁掉空白的版本載入成功');
    await scan(page, '100001');
    await exactCash(page);
    await checkout(page);
    await page.waitForTimeout(800);
    check((await toast(page)).includes('展示模式'), '展示模式結帳明確標示「未寫入資料庫」');
    await context.close();

    // ---------- 14. 有新版本時顯示更新提示 ----------
    ({ context, page } = await newPage(browser));
    await page.goto(APP + '?demo=1');
    await page.waitForTimeout(800);
    await page.evaluate(() => checkForAppUpdate(true));
    await page.waitForTimeout(500);
    check(!(await visible(page, '#update-banner')), '版本相同 → 不顯示更新提示');
    await page.route(/index\.html\?_v=/, async (route) => {
      const res = await route.fetch();
      const html = (await res.text()).replace(/(id="app-version-label"[^>]*>\s*POS v)\d+\.\d+/, '$19.99');
      await route.fulfill({ response: res, body: html });
    });
    await page.evaluate(() => checkForAppUpdate(true));
    await page.waitForTimeout(800);
    check(await visible(page, '#update-banner') && (await page.locator('#update-banner').textContent()).includes('v9.99'), '有新版 → 顯示「有新版本 v9.99，點此更新」');
    await page.unroute(/index\.html\?_v=/);
    await page.click('#update-banner');
    await page.waitForTimeout(1200);
    const u = new URL(page.url());
    check(u.searchParams.get('v') === '9.99' && u.searchParams.get('demo') === '1', '點提示 → 帶新版本參數重新載入（保留原本參數）');
    await context.close();

    // ---------- 15. 網路斷線提示 ----------
    ({ context, page } = await newPage(browser));
    await page.goto(APP + '?demo=1');
    await page.waitForTimeout(800);
    await page.evaluate(() => checkConnection());
    await page.waitForTimeout(300);
    check(!(await visible(page, '#offline-banner')), '連得上 → 不顯示斷線提示');
    knobs.offline = true;
    await page.evaluate(() => checkConnection());
    await page.waitForTimeout(300);
    check(!(await visible(page, '#offline-banner')), '只失敗一次 → 先不顯示（避免短暫不穩就跳出）');
    await page.evaluate(() => checkConnection());
    await page.waitForTimeout(300);
    check(await visible(page, '#offline-banner') && (await page.locator('#offline-banner').textContent()).includes('斷網記帳單'), '連續連不上 → 顯示斷線提示');
    knobs.offline = false;
    await page.evaluate(() => checkConnection());
    await page.waitForTimeout(300);
    check(!(await visible(page, '#offline-banner')) && (await toast(page)).includes('網路已恢復'), '恢復 → 提示消失並顯示「網路已恢復」');
    await context.setOffline(true);
    await page.waitForTimeout(300);
    check(await visible(page, '#offline-banner'), '裝置回報斷網 → 立即顯示斷線提示');
    await context.setOffline(false);
    await page.waitForTimeout(500);
    check(!(await visible(page, '#offline-banner')), '裝置恢復連線 → 提示消失');
    await context.close();

    // ---------- 16. 收據樣式：自訂、存多份、切換使用中 ----------
    ({ context, page } = await newPage(browser));
    await page.goto(APP);
    await page.waitForTimeout(800);
    await login(page, 'staff@test', 'correct-pass');
    await page.waitForTimeout(1500);
    await page.evaluate(() => { switchTab('print'); setPrintSubtab('receipt'); });
    await page.waitForTimeout(800);
    check((await page.locator('#rt-chips .tpl-chip.is-live').textContent()).includes('平常'), '列印中心顯示樣式「平常」是使用中（綠框）');
    check((await page.inputValue('#rt-f-address')) === '台中市西區忠仁街94號一樓', '表單帶入使用中樣式的內容');
    await page.fill('#rt-name', '市集擺攤');
    await page.fill('#rt-f-address', '審計新村 B12 攤位');
    await page.fill('#rt-f-ig', '');
    await page.fill('#rt-f-note', '週末限定\n退換貨請保留收據');
    await page.waitForTimeout(200);
    const prev = await page.locator('#receipt-preview').innerHTML();
    check(prev.includes('審計新村 B12 攤位') && prev.includes('退換貨請保留收據') && !prev.includes('IG:'), '預覽即時顯示修改內容，留白欄位不印');
    await page.click('button:has-text("另存成新樣式")');
    await page.waitForTimeout(1000);
    check(sql("select count(*)||'/'||count(*) filter (where is_active) from receipt_templates") === '2/1', '另存成第二份樣式，使用中仍只有一份');
    check(sql("select is_active from receipt_templates where name='市集擺攤'") === 'f', '新樣式不會自動變成使用中');
    await page.click('#rt-activate-btn');
    await page.waitForTimeout(1000);
    check(sql("select name from receipt_templates where is_active") === '市集擺攤', '設為使用中 → 資料庫切換成「市集擺攤」');
    check((await page.locator('#rt-chips .tpl-chip.is-live').textContent()).includes('市集擺攤'), '樣式卡片標示新的使用中樣式');
    await page.evaluate(() => switchTab('pos'));
    await scan(page, '107522');
    await exactCash(page);
    await checkout(page);
    await page.waitForTimeout(1500);
    check(sql("select payload->'store'->>'address' from print_jobs order by created_at desc limit 1") === '審計新村 B12 攤位', '之後結帳的收據使用「市集擺攤」樣式');
    await page.evaluate(() => { switchTab('print'); setPrintSubtab('receipt'); });
    await page.waitForTimeout(800);
    check(!(await visible(page, '#rt-delete-btn')), '使用中的樣式沒有刪除按鈕');
    const oldId = sql("select id from receipt_templates where name='平常'");
    await page.click(`#rt-chips [data-rt-id="${oldId}"]`);
    await page.waitForTimeout(300);
    check((await page.inputValue('#rt-f-address')) === '台中市西區忠仁街94號一樓', '點「平常」卡片 → 載入「平常」的內容來編輯');
    await page.fill('#rt-f-thanks', '下次見');
    await page.click('#rt-save-btn');
    await page.waitForTimeout(800);
    check(sql("select store->>'thanks' from receipt_templates where name='平常'") === '下次見', '儲存修改到「平常」');
    check(sql("select name from receipt_templates where is_active") === '市集擺攤', '只儲存不會改變使用中的樣式');
    await page.click('#rt-delete-btn');
    await page.waitForTimeout(300);
    await page.click('#confirm-modal-ok');
    await page.waitForTimeout(800);
    check(sql("select count(*) from receipt_templates") === '1', '刪除「平常」');
    await context.close();

    // ---------- 17. 更新後顯示更新內容 ----------
    ({ context, page } = await newPage(browser));
    await page.goto(APP + '?demo=1');
    await page.waitForTimeout(2000);
    const curVer = await page.evaluate(() => APP_VERSION);
    check(await visible(page, '#whats-new-modal') && (await page.locator('#whats-new-title').textContent()).includes('v' + curVer), '第一次開啟 → 顯示這一版的更新內容');
    await page.click('#whats-new-ok');
    await page.reload();
    await page.waitForTimeout(2000);
    check(!(await visible(page, '#whats-new-modal')), '看過之後重新整理 → 不再顯示');
    await page.evaluate(() => localStorage.setItem('ll_seen_version', '1.07'));
    await page.reload();
    await page.waitForTimeout(2000);
    const body = await page.locator('#whats-new-body').textContent();
    check(await visible(page, '#whats-new-modal') && body.includes('v1.08') && body.includes('v' + curVer) && !body.includes('v1.07'), '從舊版跳過好幾版 → 列出中間每一版的更新內容');
    await page.click('#whats-new-ok');
    await page.evaluate(() => showWhatsNew(true));
    await page.waitForTimeout(300);
    check((await page.locator('#whats-new-body').textContent()).includes('v1.05'), '點版本號 → 顯示所有版本的更新內容');
    await context.close();

    // ---------- 18. 商品庫：篩選面板、分類、搜尋、款式收合 ----------
    sql("update products set collections = array['◆ 書寫工具', '𝘗𝘪𝘰𝘯'], collection = '◆ 書寫工具', easystore_variant_id = 9201 where barcode = '107521'");
    sql("update products set collections = array['ɴᴇᴡ!! 這週的快樂是新品給的 :candy:', '◆ 紙膠帶', '𝘗𝘪𝘰𝘯'], collection = 'ɴᴇᴡ!! 這週的快樂是新品給的 :candy:', easystore_variant_id = 9202 where barcode = '107522'");
    sql("update products set collections = '{}', collection = '' where barcode = '107523'");
    ({ context, page } = await newPage(browser));
    await page.goto(APP);
    await page.waitForTimeout(800);
    await login(page, 'staff@test', 'correct-pass');
    await page.waitForTimeout(1500);
    if (await visible(page, '#whats-new-modal')) await page.click('#whats-new-ok');
    await page.click('.nav-tab[data-tab="products"]');
    await page.waitForTimeout(500);
    const summary = () => page.locator('#prod-active-filters').textContent();
    const groups = () => page.locator('#prod-table-body [data-product-group]').count();
    check((await summary()).includes('共 3 個商品'), '商品庫顯示 3 個商品');
    check((await page.locator('#prod-cat-list').textContent()).includes('◆ 紙膠帶'), '分類「類型」列出 ◆ 紙膠帶');
    await page.click('#prod-cat-tabs button:has-text("品牌")');
    check((await page.locator('#prod-cat-list').textContent()).includes('Pion'), '品牌分類的花體字顯示成一般字（Pion）');
    await page.click('#prod-cat-tabs button:has-text("活動")');
    const ev = await page.locator('#prod-cat-list').textContent();
    check(ev.includes('這週的快樂是新品給的') && !ev.includes(':candy:'), 'NEW 分類歸在「活動・預購」，不顯示 :candy: 代碼');
    await page.fill('#prod-search', 'pion');
    await page.waitForTimeout(300);
    check((await groups()) === 2, '搜尋 pion → 找到分類是 Pion 的 2 個商品');
    await page.fill('#prod-search', 'pion 膠帶');
    await page.waitForTimeout(300);
    check((await groups()) === 1 && (await page.locator('#prod-table-body mark').count()) > 0, '搜尋「pion 膠帶」→ 同時符合的 1 個，找到的字標出來');
    await page.click('#prod-search-clear');
    await page.click('#prod-cat-tabs button:has-text("類型")');
    await page.locator('#prod-cat-list label', { hasText: '◆ 紙膠帶' }).locator('input').check();
    await page.waitForTimeout(300);
    check((await groups()) === 1 && (await summary()).includes('◆ 紙膠帶'), '勾選分類 ◆ 紙膠帶 → 1 個商品，上方顯示條件');
    await page.click('#prod-cat-tabs button:has-text("品牌")');
    await page.locator('#prod-cat-list label', { hasText: 'Pion' }).locator('input').check();
    await page.waitForTimeout(300);
    check((await groups()) === 1, '不同組的分類要同時符合（紙膠帶 且 Pion）');
    await page.reload();
    await page.waitForTimeout(2000);
    await page.click('.nav-tab[data-tab="products"]');
    await page.waitForTimeout(500);
    check((await groups()) === 1 && (await summary()).includes('Pion'), '重新整理後篩選條件還在');
    await page.click('#prod-active-filters button:has-text("清除全部")');
    await page.waitForTimeout(300);
    check((await groups()) === 3, '清除全部 → 回到 3 個商品');
    await page.click('#prod-quick-filters button[data-quick="out_stock"]');
    await page.waitForTimeout(300);
    check((await page.locator('#prod-table-body').textContent()).includes('沒有符合條件的商品'), '快速篩選「缺貨」→ 沒有商品時顯示提示');
    await page.click('#prod-quick-filters button[data-quick="in_stock"]');
    await page.waitForTimeout(300);
    check((await groups()) === 3 && !(await summary()).includes('缺貨'), '「有庫存」和「缺貨」只能選一個');
    await page.click('#prod-active-filters button:has-text("清除全部")');
    sql("update products set handle = 'stationery-set', easystore_product_id = null where barcode in ('107521', '107523')");
    await page.evaluate(() => loadAllProducts(false));
    await page.waitForTimeout(800);
    check((await groups()) === 2 && (await summary()).includes('3 個款式'), '同一商品的款式收在一起（2 個商品、3 個款式）');
    const grp = page.locator('#prod-table-body [data-product-group="h:stationery-set"]');
    check((await grp.locator('[data-variant-row]').count()) === 0 && (await grp.textContent()).includes('2 款'), '多款式商品預設收合，顯示「2 款」');
    await grp.locator('text=2 款').click();
    check(!(await summary()).includes('清除全部'), '（點商品不會誤加篩選條件）');
    await page.waitForTimeout(300);
    check((await grp.locator('[data-variant-row]').count()) === 2, '點商品 → 展開 2 個款式');
    await page.fill('#prod-search', '107523');
    await page.waitForTimeout(300);
    check((await grp.locator('[data-variant-row]').count()) === 1 && (await grp.textContent()).includes('符合 1 / 2 款'), '搜尋條碼 → 只列出符合的款式並標示「符合 1 / 2 款」');
    await context.close();

    // ---------- 19. v1.12：結帳購物車、數字鍵盤、圖示、分頁、報表、列印中心 ----------
    ({ context, page } = await newPage(browser));
    await page.goto(APP);
    await page.waitForTimeout(800);
    await login(page, 'staff@test', 'correct-pass');
    await page.waitForTimeout(1500);
    if (await visible(page, '#whats-new-modal')) await page.click('#whats-new-ok');
    const noEmoji = await page.evaluate(() => !/[\u{1F300}-\u{1FAFF}\u{2600}-\u{27BF}]/u.test(document.body.innerText.replace(/[✿◆]/g, '')));
    check(noEmoji, '畫面上沒有 emoji（已換成線條圖示）');
    check((await page.locator('.nav-tab.is-active').getAttribute('data-tab')) === 'pos' && (await page.locator('.nav-tab svg').count()) === 5, '上方 5 個分頁都有圖示，結帳分頁是選中的');
    const tabH = await page.locator('.nav-tab[data-tab="reports"]').evaluate(el => el.getBoundingClientRect().height);
    check(tabH >= 44, `分頁按鈕夠高好按（${Math.round(tabH)}px）`);
    await scan(page, '107521');
    await scan(page, '107521');
    await scan(page, '107522');
    await page.waitForTimeout(300);
    check((await page.locator('#cart-items .cart-row').count()) === 2 && (await page.locator('#cart-items .cart-row').first().locator('.ll-step span').textContent()) === '2', '同一商品掃兩次 → 一行數量 2');
    check((await page.locator('#cart-items .cart-no').allTextContents()).join(',') === '1,2', '購物車每一行有編號 1、2');
    const totalOf = async () => Number((await page.locator('#cart-total').textContent()).replace(/[^\d]/g, ''));
    const base = await totalOf();
    check((await page.locator('#checkout-btn-amount').textContent()).includes(String(base)), '結帳按鈕上直接寫應收金額');
    await page.click('#disc-btn');
    await numpad(page, '20');
    await page.waitForTimeout(200);
    check((await totalOf()) === base - 20 && (await page.locator('#disc-btn').textContent()).includes('20'), '加折扣 → 數字鍵盤輸入 20 → 應收少 20');
    await page.click('#disc-btn');
    await page.click('#np-modes button:has-text("打幾折")');
    await page.click('#np-presets button:has-text("9折")');
    await page.keyboard.press('Enter');
    await page.waitForTimeout(200);
    check((await totalOf()) === Math.round(base * 0.9) && (await page.locator('#disc-btn').textContent()).includes('9折'), '切到「打幾折」選 9 折 → 應收打 9 折');
    await page.click('#disc-clear-btn');
    await page.waitForTimeout(200);
    check((await totalOf()) === base, '取消手動折扣 → 回到原價');
    await page.locator('#cart-items .cart-row').first().locator('.cart-unit').click();
    await numpad(page, '50');
    await page.waitForTimeout(200);
    check((await page.locator('#cart-items .cart-row').first().locator('.cart-unit').getAttribute('class')).includes('changed'), '改價後那一行變黃色並顯示原價');
    // v1.41：改價鍵盤開著時購物車變了 → 改的還是當初點的那一筆；沒輸入就按確定 → 不會變 0 元
    {
      const r = await page.evaluate(() => {
        const target = cart[0];
        const before = cart.map(x => x.unitPrice);
        editCartItemPrice(0);
        npState.buffer = '';
        npConfirm();
        const emptyKept = !!npState && target.unitPrice === before[0];
        cart.unshift({ ...cart[cart.length - 1], unitPrice: 7, qty: 1 });
        npState.buffer = '33';
        npConfirm();
        const res = { emptyKept, target: target.unitPrice, inserted: cart[0].unitPrice };
        cart.shift();
        target.unitPrice = before[0];
        renderCart();
        return res;
      });
      check(r.emptyKept && r.target === 33 && r.inserted === 7, `改價：沒輸入按確定不會變 0；鍵盤開著時購物車多一筆 → 仍改到原本那一筆（${JSON.stringify(r)}）`);
    }
    const t2 = await totalOf();
    await page.click('.pay-btn[data-pay="cash"]');
    const quick = page.locator('#quick-cash-row button').nth(1);
    const quickVal = Number((await quick.textContent()).replace(/[^\d]/g, ''));
    await quick.click();
    await page.waitForTimeout(200);
    check(quickVal > t2 && (await page.inputValue('#cash-received')) === String(quickVal) && (await page.locator('#cash-change').textContent()).includes(String(quickVal - t2)), `快捷金額 $${quickVal} → 找零 ${quickVal - t2}`);
    await page.fill('#pos-scan-input', '鉛筆');
    await page.waitForTimeout(300);
    check(await page.evaluate(() => { const r = document.querySelector('#cart-items .cart-row'); return !!(r && r.querySelector('.ll-step') && r.querySelector('.cr-total') && r.querySelector('.cart-del') && r.querySelector('.cart-unit')); }), '購物車每樣一行：單價、數量、小計、刪除都在同一列');
    check((await page.locator('#pos-results .pos-card-qty').first().textContent()) === '2', '商品格顯示購物車已有 2 件');
    const order = await page.evaluate(() => sortPosSearchResults([
      { id: 'a', published: false, enabled: true, inventory: 5 },
      { id: 'b', published: true, enabled: true, inventory: 0 },
      { id: 'c', published: false, enabled: true, inventory: 0 },
      { id: 'd', published: true, enabled: true, inventory: 3 },
      { id: 'e', published: true, enabled: false, inventory: 9 },
      { id: 'f', published: true, enabled: true, inventory: 8 },
    ]).map(p => p.id).join(''));
    check(order === 'dfbaec', '搜尋排序：有上架有庫存 → 上架沒庫存 → 未上架有庫存 → 未上架沒庫存（' + order + '）');
    const ranks = await page.evaluate(() => [...document.querySelectorAll('#pos-results [data-pos-card]')].map(el => posSearchRank(productIdMap.get(el.dataset.posCard))));
    check(ranks.length > 0 && ranks.every((r, i) => i === 0 || ranks[i - 1] <= r), '搜尋結果畫面照上架／庫存順序排列（' + ranks.join(',') + '）');
    await page.fill('#pos-scan-input', '');
    await page.click('#auto-print-label');
    check(!(await page.isChecked('#auto-print-receipt')), '「印收據」開關可以關掉');
    await page.click('#auto-print-label');
    await checkout(page);
    await page.waitForTimeout(1500);
    check((await toast(page)).includes('結帳完成'), 'v1.12 結帳頁可以正常結帳');
    check(sql("select total from orders order by created_at desc limit 1") === String(t2), '訂單金額 = 改價後的應收 ' + t2);
    const payLabels = await page.locator('.pay-btn').allTextContents();
    check(payLabels.length === 3 && payLabels.join('|').replace(/\s/g, '') === '現金|LINEPay|全支付', '付款方式只有 現金、LINE Pay、全支付');
    await scan(page, '107522');
    await page.click('.pay-btn[data-pay="pxpay"]');
    check((await page.locator('#non-cash-hint').textContent()).includes('全支付'), '選全支付 → 顯示確認付款提示、不用輸入收現');
    await checkout(page);
    await page.waitForTimeout(1500);
    check(sql("select payment_method||'/'||total from orders order by created_at desc limit 1") === 'pxpay/85', '全支付結帳寫入資料庫');
    await page.click('[data-pos-chip="recent"]');
    await page.waitForTimeout(300);
    check((await page.locator('#pos-results [data-pos-card]').count()) === 2, '快速分類「最近賣出」列出剛賣掉的 2 樣');
    await page.click('[data-pos-chip="pinned"]');
    // 報表
    await page.click('.nav-tab[data-tab="reports"]');
    await page.waitForTimeout(1500);
    check((await page.locator('#report-date-label').textContent()).includes('今天'), '報表日期顯示「今天」');
    check((await page.locator('#report-top').textContent()).includes('鉛筆'), '「賣最好的 5 樣」列出鉛筆');
    check((await page.locator('#report-hours i.top').count()) === 1, '每小時營業額標出最忙的時段');
    // v1.34 毛利（估算）：計算規則
    {
      const r = await page.evaluate(() => {
        const prods = new Map([['a', { id: 'a', cost_price: '60' }], ['b', { id: 'b', cost_price: null }]]);
        const mk = (refA, status = 'completed') => ({ status, total: 270, order_items: [
          { product_id: 'a', barcode: '1', name: '甲', variant_name: '', subtotal: 200, quantity: 2, refunded_qty: refA },
          { product_id: 'b', barcode: '2', name: '乙', variant_name: '紅', subtotal: 100, quantity: 1, refunded_qty: 0 },
          { product_id: null, barcode: 'PROMO', subtotal: -30, quantity: 1 },
        ] });
        const x = computeProfit([mk(0)], prods);
        const y = computeProfit([mk(1)], prods);
        const z = computeProfit([mk(0, 'voided')], prods);
        return [Math.round(x.knownRev), Math.round(x.cost), Math.round(x.profit), Math.round(x.margin * 100), Math.round(x.coverage * 100), Math.round(x.unknownRev), [...x.missing.keys()].join(), Math.round(y.profit), z.knownRev + z.unknownRev].join('/');
      });
      check(r === '180/120/60/33/67/90/乙｜紅/30/0', '毛利：折扣照比例分攤、沒進價的不算、退貨扣掉、作廢不算（' + r + '）');
    }
    check((await page.textContent('#profit-coverage')).includes('都還沒填進價') && (await page.locator('#profit-missing').textContent()).includes('鉛筆'), '還沒有進價 → 毛利卡提示去官網填「成本價」，並列出沒填的商品');
    sql("update products set cost_price = 30 where barcode = '107521'");
    await page.evaluate(() => loadAllProducts());
    await page.waitForTimeout(800);
    await page.evaluate(() => loadReport());
    await page.waitForTimeout(1200);
    {
      const expect = await page.evaluate(() => { const r = computeProfit(currentReportOrders, new Map(allProducts.map(p => [String(p.id), p]))); return { p: Math.round(r.profit), c: Math.round(r.coverage * 100), k: r.knownRev }; });
      check(expect.k > 0 && (await page.textContent('#profit-amount')).replace(/[^0-9-]/g, '') === String(expect.p) && (await page.textContent('#profit-coverage')).includes(expect.c + '%'), '鉛筆填了進價 30 → 毛利卡顯示 NT$ ' + expect.p + '、已算到 ' + expect.c + '% 的營業額');
    }
    // 這個月
    await page.click('#profit-scope-month');
    await page.waitForFunction(() => !document.getElementById('profit-coverage').textContent.includes('計算中'), null, { timeout: 8000 }).catch(() => {});
    {
      const m = await page.evaluate(async () => {
        const month = document.getElementById('report-date').value.slice(0, 7);
        const orders = (await fetchMonthOrdersForProfit(month)).filter(o => o.status !== 'voided');
        const byId = new Map(allProducts.map(p => [String(p.id), p]));
        const mo = computeProfit(orders, byId);
        const day = computeProfit(currentReportOrders.filter(o => o.status !== 'voided'), byId);
        return { p: Math.round(mo.profit), c: Math.round(mo.coverage * 100), n: orders.length, monthRev: mo.knownRev + mo.unknownRev, dayRev: day.knownRev + day.unknownRev, label: Number(month.slice(5)) + ' 月' };
      });
      const cov = await page.textContent('#profit-coverage');
      check(await page.getAttribute('#profit-scope-month', 'class').then(c => c.includes('is-active')) && cov.includes(m.label) && cov.includes(m.c + '%') && (await page.textContent('#profit-amount')).replace(/[^0-9-]/g, '') === String(m.p), `切到「這個月」→ 顯示 ${m.label}整月毛利 NT$ ${m.p}（${m.n} 張單）`);
      check(m.monthRev >= m.dayRev - 0.01, '整個月的營業額不會少於當天');
    }
    await page.click('#profit-scope-day');
    await page.waitForTimeout(200);
    check((await page.textContent('#profit-coverage')).startsWith('這天'), '切回「這天」');
    // v1.36：資料庫一次最多給 1000 筆，報表要一頁一頁讀完。把每頁縮成 2 筆，結果要跟一次讀完一樣
    {
      const r = await page.evaluate(async () => {
        const ds = document.getElementById('report-date').value || getLocalDateStr();
        const month = ds.slice(0, 7);
        const sum = (t) => Object.values(t || {}).reduce((a, b) => a + b, 0);
        CONFIG.FETCH_PAGE_SIZE = 1000;
        const full = await fetchReportData(ds);
        calMonthTotals.delete(month); await loadCalMonthTotals(month);
        const calFull = calMonthTotals.get(month);
        const monthFull = await fetchMonthOrdersForProfit(month);
        CONFIG.FETCH_PAGE_SIZE = 2;
        const paged = await fetchReportData(ds);
        calMonthTotals.delete(month); await loadCalMonthTotals(month);
        const calPaged = calMonthTotals.get(month);
        const monthPaged = await fetchMonthOrdersForProfit(month);
        CONFIG.FETCH_PAGE_SIZE = 1000;
        const ids = (a) => a.map(o => o.id).sort().join(',');
        return {
          n: full.orders.length, nm: monthFull.length,
          sameDay: ids(full.orders) === ids(paged.orders) && full.refunds.length === paged.refunds.length,
          sameCal: JSON.stringify(calFull) === JSON.stringify(calPaged), calSum: sum(calFull),
          sameMonth: ids(monthFull) === ids(monthPaged),
        };
      });
      check(r.n > 2 && r.sameDay, `報表分頁讀取：每頁 2 筆也讀到全部 ${r.n} 張單（和退款）`);
      check(r.nm > 2 && r.sameCal && r.calSum !== 0, `日曆每天的營業額：分頁讀取結果一樣（整月 ${r.nm} 張單）`);
      check(r.sameMonth, '整月毛利：分頁讀取結果一樣');
    }
    await page.evaluate(() => { const p = allProducts.find(x => x.barcode === '107521'); openProductModal(p.id); });
    check((await page.textContent('#pm-cost-info')).includes('NT$ 30') && (await page.textContent('#pm-cost-info')).includes('毛利率'), '商品視窗顯示進價 NT$ 30 和毛利率');
    await page.evaluate(() => { const p = allProducts.find(x => x.barcode === '107522'); openProductModal(p.id); });
    check((await page.textContent('#pm-cost-info')).includes('還沒填'), '沒有進價的商品顯示「還沒填」');
    await page.evaluate(() => closeModal('product-modal'));
    sql("update products set cost_price = null where barcode = '107521'");
    await page.click('#report-pay-chips button:has-text("全支付")');
    await page.waitForTimeout(200);
    const transferRows = await page.locator('#report-orders-list [onclick^="reprintOrder"]').count();
    check(transferRows === Number(sql("select count(*) from orders where payment_method='pxpay' and status <> 'voided' and created_at::date = now()::date")) && transferRows === 1, '訂單可以只看「全支付」');
    await page.click('button[onclick="shiftReportDate(-1)"]');
    await page.waitForTimeout(800);
    check((await page.locator('#report-date-label').textContent()).includes('昨天'), '按「‹」換到前一天');
    check(await page.evaluate(() => document.getElementById('report-next-btn').disabled === false), '看昨天時可以按「›」');
    await page.click('#report-date-label');
    check(await visible(page, '#report-cal-modal'), '點日期 → 跳出月曆');
    await page.waitForFunction(() => (document.querySelector('#cal-grid .cal-day.is-today small')?.textContent || '').trim() !== '', null, { timeout: 5000 }).catch(() => {});
    const calAmt = await page.locator('#cal-grid .cal-day.is-today small').textContent();
    check(calAmt.trim().length > 0, '月曆上今天有顯示營業額（' + calAmt + '）');
    await page.click('#cal-grid .cal-day.is-today');
    await page.waitForTimeout(300);
    check(!(await visible(page, '#report-cal-modal')) && (await page.locator('#report-date-label').textContent()).includes('今天'), '在月曆點今天 → 換到今天');
    check(await page.evaluate(() => document.getElementById('report-next-btn').disabled === true), '今天不能再往後');
    // 促銷
    await page.click('.nav-tab[data-tab="promos"]');
    await page.waitForTimeout(500);
    await page.click('.promo-tile:has-text("買幾送幾")');
    await page.waitForTimeout(300);
    check((await page.inputValue('#promo-type')) === 'buy_n_get_m' && await visible(page, '#promo-fields-buy_n_get_m'), '點「買幾送幾」→ 開啟對應的新增表單');
    await page.click('#promo-modal button[title="關閉"]');
    // 列印中心
    await page.click('.nav-tab[data-tab="print"]');
    await page.waitForTimeout(500);
    check(await visible(page, '#print-panel-general') && !(await visible(page, '#print-panel-receipt')), '設定頁預設顯示「一般設定」');
    await page.waitForTimeout(500);
    check((await page.textContent('#set-staff-name')).includes('店員') && await visible(page, '#set-pwd-btn') && await visible(page, '#set-logout-btn'), '一般設定顯示目前登入者、變更密碼、登出');
    check((await page.textContent('#set-prod-count')).includes('3 件商品'), '一般設定顯示商品數量');
    check((await page.textContent('#set-sync-last')).includes('上次同步'), '一般設定顯示上次官網同步');
    check(await page.evaluate(() => friendlySyncNote('新增 4、更新 0、庫存調整 9')) === '新增 4 種商品、更新 0 種商品、庫存調整 9 筆', '同步結果寫成「新增幾種商品、更新幾種商品」');
    check(await visible(page, '#tap-add-toggle-btn'), '「點選加入購物車」撥鈕在設定頁');
    await page.click('#tap-add-toggle-btn');
    check((await page.evaluate(() => allowTapToAdd)) === false && (await page.getAttribute('#tap-add-toggle-btn', 'aria-checked')) === 'false', '在設定頁關閉「點選加入購物車」');
    await page.click('.nav-tab[data-tab="pos"]');
    check(await visible(page, '#tap-off-pill'), '關閉後結帳頁顯示「防誤觸中」提醒');
    await page.click('#tap-off-pill');
    check(await visible(page, '#print-panel-general'), '點提醒 → 回到設定頁');
    await page.click('#tap-add-toggle-btn');
    check((await page.evaluate(() => allowTapToAdd)) === true, '再打開「點選加入購物車」');
    await page.click('#auto-print-default-btn');
    check((await page.evaluate(() => document.getElementById('auto-print-receipt').checked)) === false && (await page.evaluate(() => localStorage.getItem('ll_auto_print_default'))) === '0', '設定「結帳後自動印收據」預設關閉');
    await page.click('#auto-print-default-btn');
    check(await page.evaluate(() => !document.querySelector('header #tap-add-toggle-btn') && !document.querySelector('header #sync-status-badge')), '右上角只留登入者與連線燈號');
    await page.click('#db-status-btn');
    check(await visible(page, '#conn-modal') && (await page.textContent('#conn-modal')).includes('目前在線的裝置'), '點連線燈號 → 顯示在線裝置');
    {
      // v1.39：另一台裝置回報過 → 顯示在「已離線的裝置」和上次上線時間；這台自己不會出現在離線清單
      await page.evaluate(() => sb.rpc('pos_device_heartbeat', { p_device_id: 'e2e-other', p_kind: '電腦', p_bridge: true }));
      await page.evaluate(() => sendDeviceHeartbeat());
      await page.waitForTimeout(300);
      await page.evaluate(() => loadKnownDevices());
      await page.waitForTimeout(400);
      const off = await page.$$eval('[data-offline-device]', els => els.map(e => e.textContent.replace(/\s+/g, ' ').trim()));
      const mine = await page.evaluate(() => knownDevices.some(d => d.device_id === DEVICE_ID) && !document.querySelector('#conn-device-list').textContent.includes(DEVICE_ID));
      check(off.length >= 1 && off.some(t => t.includes('電腦') && t.includes('列印橋接') && t.includes('上次上線：剛剛')) && off.length === (await page.evaluate(() => knownDevices.length)) - 1 && mine, '連線狀態列出已離線裝置和上次上線時間（這台自己不算離線）：' + off.length + ' 台');
      const ago = await page.evaluate(() => { const t = new Date(Date.now() - 86400000); t.setHours(18, 5, 0, 0); return fmtLastSeen(t.toISOString()); });
      check(ago === '昨天 18:05', '上次上線時間顯示「昨天 18:05」：' + ago);
    }
    await page.click('#conn-modal button:has-text("關閉")');
    await page.click('[data-print-tab="receipt"]');
    check(await visible(page, '#print-panel-receipt') && !(await visible(page, '#print-panel-labels')), '設定頁可切到「收據樣式」');
    await page.click('[data-print-tab="labels"]');
    await page.fill('#label-search', '鉛筆');
    await page.click('#label-search-results button:has-text("加入")');
    await page.waitForTimeout(200);
    check((await page.locator('#ps-label-sub').textContent()).includes('待印 1 張'), '條碼標籤卡片顯示待印張數');
    // v1.40：標籤機切換（Brother 匯出 CSV／Xprinter XP-365B 直接列印）
    check((await page.textContent('#label-action-btn')).includes('匯出 P-touch CSV') && !(await visible(page, '#xp-label-settings')) && (await page.locator('#ps-label-sub').textContent()).includes('Brother'), '條碼標籤預設用 Brother（匯出 P-touch CSV）');
    await page.click('[data-label-printer="xprinter"]');
    await page.waitForTimeout(200);
    check(await visible(page, '#xp-label-settings') && (await page.textContent('#label-action-btn')).includes('列印標籤') && (await page.evaluate(() => localStorage.getItem('ll_label_printer'))) === 'xprinter' && (await page.locator('#ps-label-sub').textContent()).includes('XP-365B'), '切到 Xprinter XP-365B → 顯示標籤設定、按鈕變「列印標籤」、這台記住');
    check((await page.locator('#xp-label-preview .xpl svg rect').count()) > 10 && (await page.textContent('#xp-label-preview')).includes('鉛筆') && (await page.textContent('#xp-label-preview')).includes('NT$'), 'XP-365B 預覽顯示待印清單第一張（品名、價格、條碼）');
    const c128 = await page.evaluate(() => {
      const m = code128Modules('123456');
      const patsOk = CODE128_PATTERNS.length === 107 && CODE128_PATTERNS.every((p, i) => p.split('').reduce((a, c) => a + Number(c), 0) === (i === 106 ? 13 : 11));
      return { width: m.reduce((a, b) => a + b, 0), patsOk, vals: code128Values('123456').join(','), odd: code128Values('12345').join(','), bad: code128Values('鉛筆') };
    });
    check(c128.patsOk && c128.width === 68 && c128.vals === '105,12,34,56' && c128.odd === '105,12,34,100,21' && c128.bad === null, 'Code 128 條碼：6 位數用數字壓縮（68 格寬）、單數位最後一位改英數模式、中文不產生條碼');
    await page.click('[data-xp-size="50x30"]');
    await page.click('[data-xp-field="price"]');
    await page.waitForTimeout(150);
    check(!(await page.textContent('#xp-label-preview')).includes('NT$') && (await page.getAttribute('[data-xp-field="price"]', 'aria-pressed')) === 'false', '關掉「價格」→ 預覽就不印價格');
    await page.click('[data-xp-field="price"]');
    await page.fill('#label-search', '鉛筆');
    await page.click('#label-search-results button:has-text("加入")');
    await page.waitForTimeout(150);
    const xpDoc = await page.evaluate(() => buildXpLabelDocument(labelQueue, xpLabelOpts));
    check(xpDoc.includes('@page{size:50mm 30mm;margin:0;}') && (xpDoc.match(/class="xpl"/g) || []).length === 2 && xpDoc.includes('NT$'), '選 50×30 → 列印文件每張標籤一頁、紙張 50×30mm、2 張');
    await page.click('#label-action-btn');
    await page.waitForTimeout(1200);
    const frameLabels = await page.evaluate(() => document.getElementById('xp-label-print-frame')?.contentDocument?.querySelectorAll('.xpl').length || 0);
    check(frameLabels === 2 && (await toast(page)).includes('XP-365B'), '按「列印標籤」→ 打開列印視窗，裡面 2 張標籤');
    await page.evaluate(() => { bridgeEnabled = true; renderLabelPrinterUI(); });
    check(await visible(page, '#xp-bridge-warn'), '這台開著收據橋接 → 提醒改用 Edge 印標籤');
    await page.click('#label-action-btn');
    await page.waitForTimeout(200);
    check(await visible(page, '#confirm-modal') && (await page.textContent('#confirm-modal-msg')).includes('Edge'), '開著橋接按「列印標籤」→ 先跳出確認（避免印到收據機）');
    await page.click('#confirm-modal button:has-text("取消")');
    await page.evaluate(() => { bridgeEnabled = false; });
    await page.reload();
    await page.waitForTimeout(2500);
    if (await visible(page, '#whats-new-modal')) await page.click('#whats-new-ok');
    await page.evaluate(() => { switchTab('print'); setPrintSubtab('labels'); });
    await page.waitForTimeout(200);
    check((await page.textContent('#label-queue-count')) === '2' && (await page.textContent('#label-action-btn')).includes('列印標籤') && (await page.getAttribute('[data-xp-size="50x30"]', 'class')).includes('is-active'), '重新整理後：待印清單、標籤機、標籤尺寸都還在');
    await page.click('[data-label-printer="brother"]');
    await page.waitForTimeout(150);
    check((await page.textContent('#label-action-btn')).includes('匯出 P-touch CSV') && !(await visible(page, '#xp-label-settings')), '切回 Brother → 回到匯出 P-touch CSV');
    // 使用者選單
    await page.click('#staff-badge');
    check(await visible(page, '#pin-config-btn') && await visible(page, '#pin-lock-btn'), '點右上角名字 → 打開「變更密碼／登出」');
    await context.close();

    // 觸控裝置（iPad）：數字欄位不跳打字鍵盤，改跳 POS 數字鍵盤
    {
      const tctx = await browser.newContext({ viewport: { width: 820, height: 1180 }, hasTouch: true });
      await setupRoutes(tctx);
      const tp = await tctx.newPage();
      tp.on('pageerror', e => results.push({ ok: false, label: 'page error (touch): ' + e.message }));
      await tp.goto(APP);
      await tp.waitForTimeout(800);
      await login(tp, 'staff@test', 'correct-pass');
      await tp.waitForTimeout(1500);
      if (await visible(tp, '#whats-new-modal')) await tp.click('#whats-new-ok');
      await tp.evaluate(() => { switchTab('promos'); openPromoModal(null, 'spend_off'); });
      await tp.waitForTimeout(300);
      check((await tp.getAttribute('#promo-threshold', 'inputmode')) === 'none', '觸控裝置：數字欄位設定成不跳出打字鍵盤');
      await tp.tap('#promo-threshold');
      await tp.waitForTimeout(300);
      check(await visible(tp, '#numpad-modal'), '觸控裝置：點數字欄位 → 跳出 POS 數字鍵盤');
      await tp.click('#numpad-modal button:has-text("清除")');
      for (const k of ['8', '0', '0']) await tp.click(`#numpad-modal .np-key:text-is("${k}")`);
      await tp.click('#np-ok');
      check((await tp.inputValue('#promo-threshold')) === '800', '數字鍵盤輸入 800 → 填回欄位');
      const navBottom = await tp.evaluate(() => getComputedStyle(document.getElementById('main-nav')).position);
      check(navBottom === 'static' || navBottom === 'relative', '平板直拿（820 寬）：分頁仍在上方');
      // v1.13：提示訊息淡出後不能擋住分頁
      await tp.evaluate(() => { closeNumpad(); closeModal('promo-modal'); switchTab('pos'); showToast('已加入購物車：一段比較長的商品名稱測試'); });
      await tp.waitForTimeout(3200);
      const toastPE = await tp.evaluate(() => getComputedStyle(document.getElementById('toast')).pointerEvents);
      check(toastPE === 'none', '提示訊息不會擋住底下的按鈕（分頁按一下就有反應）');
      await tp.tap('.nav-tab[data-tab="promos"]');
      check(await visible(tp, '#tab-promos'), '平板直拿：點一下「促銷」就切換');
      // v1.13：列印中心分頁的待印數字
      check(!(await visible(tp, '#print-tab-badge')), '標籤待印清單是空的 → 列印中心沒有數字');
      await tp.evaluate(() => { const id = allProducts[0].id; addProductToLabelQueue(id); addProductToLabelQueue(id); addProductToLabelQueue(allProducts[1].id); });
      check(await visible(tp, '#print-tab-badge') && (await tp.textContent('#print-tab-badge')) === '3', '加入 3 張標籤 → 列印中心右上角顯示 3');
      await tp.evaluate(() => { labelQueue = []; renderLabelQueue(); });
      check(!(await visible(tp, '#print-tab-badge')), '清空待印清單 → 數字消失');
      await tctx.close();
      const mctx = await browser.newContext({ viewport: { width: 390, height: 844 }, hasTouch: true, isMobile: true });
      await setupRoutes(mctx);
      const mp = await mctx.newPage();
      await mp.goto(APP + '?demo=1');
      await mp.waitForTimeout(1500);
      const pos = await mp.evaluate(() => { const r = document.getElementById('main-nav').getBoundingClientRect(); return { fixed: getComputedStyle(document.getElementById('main-nav')).position, bottom: Math.round(r.bottom), h: innerHeight }; });
      check(pos.fixed === 'fixed' && Math.abs(pos.bottom - pos.h) <= 2, '手機直拿：分頁在畫面最下方');
      await mctx.close();

      // ---- v1.35：畫面樣式改成事先做好的 css/app.css ----
      check(!fs.readFileSync(__dirname + '/../../index.html', 'utf8').includes('cdn.tailwindcss.com'), '收銀頁不再載入線上即時樣式工具');
      {
        // 改了畫面卻忘了跑 css/build.sh → 樣式檔過期，新加的樣式在店裡會沒效果
        const tmpCss = require('os').tmpdir() + '/liuliu-app-check.css';
        execSync(`cd ${__dirname}/../../css && npx -y tailwindcss@3.4.19 -c tailwind.config.js -i input.css -o ${tmpCss} --minify`, { stdio: 'ignore' });
        check(fs.readFileSync(tmpCss, 'utf8') === realCss, 'css/app.css 是最新的（跟 index.html 用到的樣式一致；不一致就跑 css/build.sh）');
      }
      const sctx = await browser.newContext({ viewport: { width: 1180, height: 820 } });
      await setupRoutes(sctx, { realStyles: true });
      const outside = [];
      sctx.on('request', r => { if (/tailwind/i.test(r.url())) outside.push(r.url()); });
      const sp = await sctx.newPage();
      const cssResp = sp.waitForResponse(r => /\/css\/app\.css\?v=/.test(r.url()));
      await sp.goto(APP + '?demo=1');
      const cr = await cssResp;
      await sp.waitForTimeout(1500);
      const ver = await sp.evaluate(() => APP_VERSION);
      check(cr.status() === 200 && cr.url().endsWith('?v=' + ver), `樣式檔 css/app.css 載入成功，網址帶版本號（?v=${ver}），改版時才拿得到新的`);
      check((await cr.text()) === realCss, '載入的就是 repo 裡的 css/app.css');
      check(outside.length === 0, '沒有向外部要樣式工具');
      const st = await sp.evaluate(() => {
        const cs = (el) => el && getComputedStyle(el);
        const orange = document.querySelector('.bg-terracotta');
        return {
          orange: cs(orange)?.backgroundColor,
          ver: cs(document.getElementById('app-version-label'))?.display,
          logoH: Math.max(...[...document.querySelectorAll('img[data-store-logo]')].map(i => Math.round(i.getBoundingClientRect().height))),
          bodyFont: cs(document.body).fontFamily,
          hiddenOk: [...document.querySelectorAll('.hidden')].every(e => getComputedStyle(e).display === 'none' || /(^|\s)(sm|md|lg|xl):/.test(e.className)),
        };
      });
      check(st.orange === 'rgb(217, 119, 87)', `店的橘色（terracotta）正常：${st.orange}`);
      check(st.ver !== 'none', '寬螢幕：左上角版本號有顯示（lg:inline-block）');
      check(st.logoH === 48, `店徽大小照設定（lg 尺寸 48px）：${st.logoH}px`);
      check(/PingFang TC/.test(st.bodyFont), '自訂字型沒有被樣式檔蓋掉');
      check(st.hiddenOk, '「隱藏」的東西都有藏起來');
      // 程式會用到的每個樣式名稱，樣式檔裡都要有（自訂的放在 index.html 的 <style> 裡也算）
      const missingCls = await sp.evaluate(() => {
        const defined = new Set();
        const walk = rules => { for (const r of rules) { if (r.selectorText) for (const m of r.selectorText.matchAll(/\.((?:\\.|[\w-])+)/g)) defined.add(m[1].replace(/\\(.)/g, '$1')); if (r.cssRules) walk(r.cssRules); } };
        for (const ss of document.styleSheets) walk(ss.cssRules);
        const used = new Set();
        const src = document.documentElement.outerHTML + [...document.scripts].map(s => s.textContent).join('\n');
        const add = (str) => str.split(/\s+/).forEach(t => t && /^[a-z][\w\-\/:\[\]\.%#]*$/i.test(t) && used.add(t));
        for (const m of src.matchAll(/class="([^"]*)"/g)) {
          // class="固定 ${條件 ? ' 名稱' : ''}"：固定的部分 + ${} 裡用引號包起來的名稱
          add(m[1].replace(/\$\{[^}]*\}/g, ' '));
          for (const e of m[1].matchAll(/\$\{([^}]*)\}/g)) for (const q of e[1].matchAll(/'([^']*)'/g)) add(q[1]);
        }
        for (const m of src.matchAll(/classList\.(?:add|remove|toggle)\(([^)]*)\)/g)) for (const q of m[1].matchAll(/'([^']+)'/g)) used.add(q[1]);
        const hooks = new Set(['tab-view', 'barcodes', 'collection', 'day', 'month', 'mul', 'on', 'off']); // 只給程式找元素用、沒有樣式的名稱
        return [...used].filter(t => !defined.has(t) && !hooks.has(t));
      });
      check(missingCls.length === 0, `畫面用到的樣式在樣式檔裡都找得到${missingCls.length ? '：缺 ' + missingCls.slice(0, 15).join(' ') : ''}`);
      await sp.evaluate(() => { closeModal('whats-new-modal'); switchTab('reports'); });
      await sp.waitForTimeout(400);
      const repBg = await sp.evaluate(() => getComputedStyle(document.getElementById('profit-card')).backgroundColor);
      check(repBg === 'rgb(255, 255, 255)', '切到報表：卡片樣式正常');
      await sctx.close();
    }
  } finally {
    await browser.close();
  }
  const failed = results.filter(r => !r.ok);
  console.log(`\n${results.length - failed.length}/${results.length} passed`);
  process.exit(failed.length ? 1 : 0);
})();
