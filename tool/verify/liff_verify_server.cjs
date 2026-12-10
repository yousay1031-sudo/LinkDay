#!/usr/bin/env node
// 【検証環境のみ】保護者の週の入力ページ（段3-A）を、LINE を使わずにブラウザで開くための入口。
//
//   - liff/public のページをそのまま配る。ただし LINE の LIFF の SDK だけを、ここで作る偽物に差し替える
//     （本番の index.html と Hosting の設定には、切り替えを置かない）。
//   - /api/weeklyForm は、Functions の本体（functions/lib/weeklyRequest.js の handleWeeklyForm）を
//     エミュレータの Firestore につないで呼ぶ。本人の確かめだけを偽物にする:
//     ID トークン "verify:<1〜9>" を、形式だけの架空の LINE の ID（'U' + 数字 32 桁）とみなす。
//   - プロジェクトは demo- で始まるものだけ。Firestore はループバックだけ。待ち受けも 127.0.0.1 だけ。
//   - 外への接続は block_external.cjs で止める（NODE_OPTIONS で読み込む）。
//
// 実行（WSL。先に npm --prefix functions run build と、weekly_request_emulator.cjs --app）:
//   LINKDAY_LINE_PROJECT=demo-linkday NODE_OPTIONS="--require $(pwd)/tool/verify/block_external.cjs" \
//     node tool/verify/liff_verify_server.cjs
//   → 出力の URL（http://127.0.0.1:8766/?f=<事業所>&as=1）をブラウザで開く。as は保護者の番号（1〜9）。
'use strict';
const http = require('node:http');
const fs = require('node:fs');
const path = require('node:path');

const ROOT = path.join(__dirname, '..', '..');
const PROJECT = process.env.LINKDAY_LINE_PROJECT || 'demo-linkday';
const HOST = process.env.FIRESTORE_EMULATOR_HOST || '127.0.0.1:8080';
const PORT = Number(process.env.LINKDAY_LIFF_PORT || 8766);
if (!PROJECT.startsWith('demo-')) throw new Error('demo- プロジェクト以外では実行しません');
if (!/^(127\.0\.0\.1|localhost|\[::1\]):\d+$/.test(HOST)) {
  throw new Error(`ループバック以外の Firestore には接続しません: ${HOST}`);
}
process.env.FIRESTORE_EMULATOR_HOST = HOST;
process.env.GCLOUD_PROJECT = PROJECT;
delete process.env.GOOGLE_APPLICATION_CREDENTIALS;
process.env.METADATA_SERVER_DETECTION = 'none';

const req = require('node:module').createRequire(path.join(ROOT, 'functions', 'package.json'));
const {initializeApp} = req('firebase-admin/app');
const {getFirestore} = req('firebase-admin/firestore');
const {handleWeeklyForm} = require(path.join(ROOT, 'functions', 'lib', 'weeklyRequest.js'));

initializeApp({projectId: PROJECT});
const db = getFirestore();

const SECRET = 'verify-only-salt'; // 検証用の値（line_base_emulator.cjs などと同じ。本物ではない）
const LIFF_ID = '1234567890-Verify00'; // 形式だけの架空の値
// 偽の本人の確かめ: "verify:<1〜9>" → 'U' + その数字 32 桁（実在しない）
const verify = async (t) => {
  const m = /^verify:([1-9])$/.exec(t);
  return m ? 'U' + m[1].repeat(32) : null;
};

const PUBLIC = path.join(ROOT, 'liff', 'public');
const SDK_TAG = '<script src="https://static.line-scdn.net/liff/edge/2/sdk.js" charset="utf-8"></script>';
const FAKE_LIFF = `// 検証用の偽の LIFF（LINE には接続しない）
(function () {
  var as = new URLSearchParams(location.search).get('as') || '1';
  window.liff = {
    init: function () { return Promise.resolve(); },
    isLoggedIn: function () { return true; },
    login: function () {},
    getIDToken: function () { return /^[1-9]$/.test(as) ? 'verify:' + as : 'forged-token'; },
    isInClient: function () { return false; },
    closeWindow: function () {},
  };
})();
`;
const TYPES = {'.html': 'text/html; charset=utf-8', '.js': 'text/javascript; charset=utf-8', '.css': 'text/css; charset=utf-8'};

function send(res, status, type, body) {
  res.writeHead(status, {'Content-Type': type, 'Cache-Control': 'no-store', 'X-Content-Type-Options': 'nosniff'});
  res.end(body);
}

const server = http.createServer(async (rq, res) => {
  const url = new URL(rq.url, `http://127.0.0.1:${PORT}`);
  try {
    if (url.pathname === '/api/weeklyForm') {
      if (rq.method !== 'POST') return send(res, 405, 'application/json', '{"ok":false}');
      let raw = '';
      for await (const chunk of rq) {
        raw += chunk;
        if (raw.length > 65536) return send(res, 413, 'application/json', '{"ok":false}');
      }
      let body = null;
      try {
        body = JSON.parse(raw);
      } catch (e) {
        body = null;
      }
      const r = await handleWeeklyForm(db, body, {verify, channelSecret: SECRET, liffId: LIFF_ID, loginConfigured: true});
      return send(res, r.status, 'application/json; charset=utf-8', JSON.stringify(r.body));
    }
    if (url.pathname === '/__verify/fake_liff.js') return send(res, 200, TYPES['.js'], FAKE_LIFF);
    // 狭い幅で見るための枠（ヘッドレスのブラウザは窓を 500px より狭くできないため）。
    // /__verify/frame?w=390&f=<事業所>&as=1
    if (url.pathname === '/__verify/frame') {
      const w = Math.min(Math.max(Number(url.searchParams.get('w')) || 390, 280), 1600);
      const q = new URLSearchParams({f: url.searchParams.get('f') || '', as: url.searchParams.get('as') || '1'});
      return send(res, 200, TYPES['.html'],
        `<!DOCTYPE html><html><body style="margin:0;background:#888"><iframe src="/?${q}" style="width:${w}px;height:1600px;border:0"></iframe></body></html>`);
    }
    const name = url.pathname === '/' ? 'index.html' : path.basename(url.pathname);
    const file = path.join(PUBLIC, name);
    if (!file.startsWith(PUBLIC) || !fs.existsSync(file)) return send(res, 404, 'text/plain', 'not found');
    let body = fs.readFileSync(file, 'utf8');
    if (name === 'index.html') {
      if (!body.includes(SDK_TAG)) throw new Error('index.html の LIFF の SDK の読み込みが見つかりません');
      body = body
        .replace(SDK_TAG, '<script src="/__verify/fake_liff.js"></script>')
        .replace('<h1>', '<p style="margin:0;font-size:13px">【検証用の入口。LINE には接続しません】</p><h1>');
    }
    return send(res, 200, TYPES[path.extname(name)] || 'application/octet-stream', body);
  } catch (e) {
    console.error('失敗:', e);
    return send(res, 500, 'text/plain', 'error');
  }
});

(async () => {
  const mem = await db.collection('memberships').get();
  const fid = mem.docs.map((d) => d.data().facilityId).find((f) => typeof f === 'string') || 'fac-weekly';
  server.listen(PORT, '127.0.0.1', () => {
    console.log(`検証用の入力ページ: http://127.0.0.1:${PORT}/?f=${encodeURIComponent(fid)}&as=1`);
    console.log('  as=1〜9 は保護者の番号（weekly_request_emulator.cjs --app の出力を参照）。as=x は偽の ID トークン');
  });
})().catch((e) => { console.error('失敗:', e); process.exit(1); });
