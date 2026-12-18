// drpy 宿主本地验证：抽取 JSEngine.swift 的真 prelude（pdfh/pdfa/pd/req 桥），
// stub 原生 __mm_* 函数 + mock 网络，跑多种 drpy 规则形态。
// 运行：node TestsNode/drpy-host.test.js
'use strict';
const fs = require('fs');
const path = require('path');
const assert = require('assert');
const crypto = require('crypto');

const root = path.join(__dirname, '..');
const swift = fs.readFileSync(path.join(root, 'MarcoMovie/Engines/JSEngine.swift'), 'utf8');
const m = swift.match(/private static let prelude = """\n([\s\S]*?)\n    """/);
assert(m, 'prelude 抽取失败');
const prelude = m[1].replace(/\\\\/g, '\\'); // Swift 多行字符串转义还原
const host = fs.readFileSync(path.join(root, 'MarcoMovie/Engines/Drpy/drpy-host.js'), 'utf8');

// ---- mock 网络 ----
const pages = {
  'https://demo.test/': `<html><body>
    <ul class="nav"><li><a href="/vodtype/1.html">电影</a></li><li><a href="/vodtype/2.html">电视剧</a></li></ul>
    <div class="list">
      <div class="item"><a href="/detail/101.html"><img data-src="/img/101.jpg"><span class="t">示例电影</span><span class="r">HD</span></a></div>
      <div class="item"><a href="/detail/102.html"><img data-src="/img/102.jpg"><span class="t">示例剧集</span><span class="r">更新至8集</span></a></div>
    </div></body></html>`,
  'https://demo.test/vodshow/1--------2---.html': `<html><body><div class="list">
      <div class="item"><a href="/detail/201.html"><img data-src="/img/201.jpg"><span class="t">分类片二</span><span class="r">BD</span></a></div>
    </div></body></html>`,
  'https://demo.test/vodshow/1.html': `<html><body><div class="list">
      <div class="item"><a href="/detail/200.html"><img data-src="/img/200.jpg"><span class="t">分类片一</span><span class="r">HD</span></a></div>
    </div></body></html>`,
  'https://demo.test/search.html?wd=%E7%A4%BA%E4%BE%8B': `<html><body><div class="list">
      <div class="item"><a href="/detail/101.html"><img data-src="/img/101.jpg"><span class="t">示例电影</span><span class="r">HD</span></a></div>
    </div></body></html>`,
  'https://demo.test/detail/101.html': `<html><body>
    <h1>示例电影</h1><div class="tag">动作片</div>
    <div class="pic"><img src="/img/101.jpg"></div>
    <div class="info"><span>HD</span><span>2026</span><span>大陆</span><span>张三</span><span>李四</span></div>
    <p class="intro">这是一段剧情简介。</p>
    <div class="tabs"><span class="tab">线路A</span><span class="tab">线路B</span></div>
    <div class="eps"><a href="/play/101-1.html">第1集</a><a href="/play/101-2.html">第2集</a></div>
    <div class="eps"><a href="https://cdn.test/101.m3u8">正片</a></div>
    </body></html>`,
  'https://demo.test/play/101-1.html': `<html><body><script>var player={url:"https://cdn.test/v101-1.m3u8"}</script></body></html>`,
  'https://api.test/list?page=1': JSON.stringify({ data: { list: [
    { vod_name: 'JSON片', vod_pic: 'https://img.test/a.jpg', vod_remarks: '完结', vod_id: 'https://api.test/detail/9' }
  ] } })
};
const requestLog = [];

function makeRuntime(ruleCode) {
  const g = { console };
  g.globalThis = g;
  // 原生桥 stub（对应 JSEngine installBridge）
  g.__mm_log = () => {};
  g.__mm_done = () => {}; g.__mm_fail = () => {};
  g.__mm_reqSync = (json) => {
    const r = JSON.parse(json);
    requestLog.push(r);
    const content = pages[r.url];
    return JSON.stringify({ code: content === undefined ? 404 : 200, content: content || '', headers: {} });
  };
  g.__mm_reqAsync = () => {};
  const store = {};
  g.__mm_localGet = (k) => JSON.stringify(store[k] ?? null);
  g.__mm_localSet = (k, v) => { store[k] = v; };
  g.__mm_localDelete = (k) => { delete store[k]; };
  g.__mm_hash = (algo, text) => crypto.createHash(algo).update(text).digest('hex');
  g.__mm_b64encode = (t) => Buffer.from(t, 'utf8').toString('base64');
  g.__mm_b64decode = (t) => Buffer.from(t, 'base64').toString('utf8');
  g.__mm_sleep = () => {};
  g.__mm_setTimer = () => {}; g.__mm_clearTimer = () => {};

  const vm = require('vm');
  const ctx = vm.createContext(g);
  // 模拟 JSEngine wrapScript：prelude + async IIFE(宿主+规则+尾巴) + resolveSpider
  const script = prelude + `
    ;(async function () {
      ${host}
      ;
      ${ruleCode}
      ;globalThis.rule = (typeof rule !== 'undefined' && rule) ? rule : globalThis.rule;
      __mm_resolveSpider();
      globalThis.__mm_ready = true;
    })().catch(function (e) { globalThis.__mm_loadError = String(e && e.stack || e); });
  `;
  vm.runInContext(script, ctx);
  return g;
}

async function spiderOf(ruleCode) {
  const g = makeRuntime(ruleCode);
  await new Promise(r => setTimeout(r, 50));
  assert(!g.__mm_loadError, '脚本加载失败: ' + g.__mm_loadError);
  assert(g.__mm_spider, 'spider 未解析');
  return g.__mm_spider;
}

(async () => {
  let passed = 0;
  const ok = (name) => { passed++; console.log('PASS', name); };

  // 1) 选择器形态规则全流程
  const rule1 = `var rule = {
    title: '示例站', host: 'https://demo.test', homeUrl: '/',
    url: '/vodshow/fyclass--------fypage---.html[/vodshow/fyclass.html]',
    searchUrl: '/search.html?wd=**',
    class_parse: '.nav li;a&&Text;a&&href;/(\\\\d+).html',
    headers: { 'User-Agent': 'MOBILE_UA' },
    一级: '.list .item;.t&&Text;img&&data-src;.r&&Text;a&&href',
    推荐: '*',
    搜索: '*',
    二级: {
      title: 'h1&&Text;.tag&&Text', img: '.pic img&&src',
      desc: '.info span:eq(0)&&Text;.info span:eq(1)&&Text;.info span:eq(2)&&Text;.info span:eq(3)&&Text;.info span:eq(4)&&Text',
      content: '.intro&&Text', tabs: '.tabs .tab', tab_text: 'Text',
      lists: '.eps:eq(#id) a', list_text: 'Text', list_url: 'href'
    },
    lazy: "js:var html=request(input); input = cut(html, 'url:\\"', '\\"');"
  };`;
  const s1 = await spiderOf(rule1);
  s1.init('');
  const home = JSON.parse(s1.home(true));
  assert.deepStrictEqual(home.class, [
    { type_id: '1', type_name: '电影' }, { type_id: '2', type_name: '电视剧' }]);
  assert.strictEqual(home.list.length, 2);
  assert.strictEqual(home.list[0].vod_name, '示例电影');
  assert.strictEqual(home.list[0].vod_id, 'https://demo.test/detail/101.html');
  assert.strictEqual(home.list[0].vod_pic, 'https://demo.test/img/101.jpg');
  ok('home 分类+推荐');

  const cat1 = JSON.parse(s1.category('1', 1, false, {}));
  assert.strictEqual(cat1.list[0].vod_name, '分类片一'); // [首页替代] 生效
  const cat2 = JSON.parse(s1.category('1', 2, false, {}));
  assert.strictEqual(cat2.list[0].vod_name, '分类片二');
  ok('category 分页+首页替代');

  const search = JSON.parse(s1.search('示例', false, 1));
  assert.strictEqual(search.list.length, 1);
  ok('search');

  const detail = JSON.parse(s1.detail(['https://demo.test/detail/101.html']));
  const vod = detail.list[0];
  assert.strictEqual(vod.vod_name, '示例电影');
  assert.strictEqual(vod.vod_year, '2026');
  assert.strictEqual(vod.vod_actor, '张三');
  assert.strictEqual(vod.vod_play_from, '线路A$$$线路B');
  assert(vod.vod_play_url.includes('第1集$https://demo.test/play/101-1.html'));
  assert(vod.vod_play_url.includes('$$$正片$https://cdn.test/101.m3u8'));
  ok('detail 二级 tabs/lists');

  const play = JSON.parse(s1.play('线路A', 'https://demo.test/play/101-1.html'));
  assert.strictEqual(play.url, 'https://cdn.test/v101-1.m3u8');
  assert.strictEqual(play.parse, 0);
  ok('play lazy js');

  // 2) class_name/class_url + json: 一级 + 无 lazy 直链
  const rule2 = `var rule = {
    title: 'JSON站', host: 'https://api.test', homeUrl: '/list?page=1',
    url: '/list?page=fypage', class_name: '全部', class_url: '0',
    一级: 'json:$.data.list;vod_name;vod_pic;vod_remarks;vod_id',
    推荐: '*'
  };`;
  const s2 = await spiderOf(rule2);
  s2.init('');
  const home2 = JSON.parse(s2.home(true));
  assert.strictEqual(home2.list[0].vod_name, 'JSON片');
  const play2 = JSON.parse(s2.play('', 'https://cdn.test/x.m3u8'));
  assert.strictEqual(play2.parse, 0);
  const play3 = JSON.parse(s2.play('', 'https://api.test/watch/9'));
  assert.strictEqual(play3.parse, 1); // 页面地址交嗅探
  ok('json: 一级 + play parse 判定');

  // 3) js: 一级自定义代码 + setItem/getItem + filter_url
  const rule3 = `var rule = {
    title: 'JS站', host: 'https://demo.test', homeUrl: '/',
    url: '/vodshow/fyclass--------fypage---.html[/vodshow/fyclass.html]',
    class_name: '电影', class_url: '1',
    filter_url: '{{fl.area}}', filter_def: { '1': { area: 'cn' } },
    一级: "js:setItem('k','v'); var html=request(input); pdfa(html,'.list .item').forEach(function(it){ VODS.push({vod_id: pd(it,'a&&href',input), vod_name: pdfh(it,'.t&&Text'), vod_pic:'', vod_remarks: getItem('k')}); });",
    推荐: '*'
  };`;
  const s3 = await spiderOf(rule3);
  s3.init('');
  const cat3 = JSON.parse(s3.category('1', 1, false, {}));
  assert.strictEqual(cat3.list[0].vod_name, '分类片一');
  assert.strictEqual(cat3.list[0].vod_remarks, 'v');
  ok('js: 一级 + 存储桥');

  // 4) 模板规则
  const rule4 = `var rule = { title:'模板站', host:'https://demo.test', 模板:'mxpro', class_name:'电影', class_url:'1' };`;
  const s4 = await spiderOf(rule4);
  s4.init('');
  const home4 = JSON.parse(s4.home(true));
  assert.strictEqual(home4.class[0].type_name, '电影');
  ok('模板 mxpro 打底');

  console.log(`\n全部 ${passed} 组通过`);
})().catch(e => { console.error('FAIL', e); process.exit(1); });
