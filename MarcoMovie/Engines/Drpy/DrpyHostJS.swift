import Foundation

// drpy 宿主 JS（由 drpy-host.js 生成，勿手改本文件；改宿主请改 .js 后运行同目录 gen-drpy-host.py 重新生成）。
enum DrpyHostJS {
    static let source = """
// drpy-host.js — drpy 规则形态 JS 源宿主层（MarcoMovie iOS 自研实现）
//
// 背景：drpy 生态的源不是 spider 对象，而是一个 `var rule = {...}` 规则对象，
// 靠宿主（安卓 drpy2 / Node drpy）解释执行。本文件实现该宿主：
// 把 rule 包装成 CatVod spider {init,home,category,search,detail,play}，
// 供现有 JSEngine（JavaScriptCore）直接执行——不需要 Node 运行时。
//
// 依赖宿主桥（JSEngine prelude 已提供）：
//   request(url, options) 同步返回正文、req(url, options) 返回 {code,content,headers}
//   pdfh(html, rule) / pdfa(html, rule) / pd(html, rule, base)
//   log / md5 / sha1 / sha256 / base64Encode / base64Decode / sleep / local
//
// 规则字段覆盖（drpy2 通行口径）：
//   title/host/homeUrl/url/searchUrl/headers/timeout/encoding(仅 utf-8)
//   class_name/class_url/class_parse/cate_exclude
//   一级/二级/搜索/推荐：选择器串、'json:' 模式、'js:' 自定义代码、'*' 复用
//   lazy/play_parse、filter/filter_url/filter_def、limit/double
//   tab_remove/tab_rename/tab_order、预处理、模板（mxpro/mxone5 基础版）
// 未覆盖：CryptoJS、GBK 编码站、sniffer 嗅探（parse=1 交上层）、
//   完整 muban 模板库、二级 lists 的 js 动态生成细节差异。

(function () {
  'use strict';

  // ---------- 基础工具（同时暴露给规则 js 代码） ----------
  var MOBILE_UA = 'Mozilla/5.0 (Linux; Android 11; Pixel 5) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/90.0.4430.91 Mobile Safari/537.36';
  var PC_UA = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36';
  var UC_UA = 'Mozilla/5.0 (Linux; U; Android 9; zh-CN; MI 9 Build/PKQ1.181121.001) AppleWebKit/537.36 (KHTML, like Gecko) Version/4.0 Chrome/57.0.2987.108 UCBrowser/12.5.5.1035 Mobile Safari/537.36';
  var IOS_UA = 'Mozilla/5.0 (iPhone; CPU iPhone OS 16_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.0 Mobile/15E148 Safari/604.1';
  globalThis.MOBILE_UA = MOBILE_UA;
  globalThis.PC_UA = PC_UA;
  globalThis.UC_UA = UC_UA;
  globalThis.IOS_UA = IOS_UA;

  function isEmpty(v) { return v === undefined || v === null || v === ''; }
  function trim(s) { return String(s == null ? '' : s).trim(); }

  // 相对地址补全（pd 已有同类逻辑，这里供规则代码与内部共用）
  function urljoin(base, url) {
    url = trim(url);
    if (!url) return '';
    if (/^https?:\\/\\//i.test(url)) return url;
    if (url.indexOf('//') === 0) return (String(base).match(/^https?:/) || ['http:'])[0] + url;
    var m = String(base || '').match(/^(https?:\\/\\/[^\\/]+)(\\/[^?#]*)?/i);
    if (!m) return url;
    if (url.charAt(0) === '/') return m[1] + url;
    var path = m[2] || '/';
    var dir = path.slice(0, path.lastIndexOf('/') + 1);
    var parts = (dir + url).split('/');
    var out = [];
    for (var i = 0; i < parts.length; i++) {
      if (parts[i] === '..') out.pop();
      else if (parts[i] !== '.') out.push(parts[i]);
    }
    return m[1] + out.join('/');
  }
  globalThis.urljoin = urljoin;
  globalThis.buildUrl = function (url, obj) {
    var qs = Object.keys(obj || {}).map(function (k) {
      return encodeURIComponent(k) + '=' + encodeURIComponent(obj[k]);
    }).join('&');
    return url + (url.indexOf('?') >= 0 ? '&' : '?') + qs;
  };
  globalThis.encodeUrl = function (s) { return encodeURIComponent(String(s)); };
  globalThis.decodeUrl = function (s) { try { return decodeURIComponent(String(s)); } catch (e) { return String(s); } };
  globalThis.parseQuery = function (url) {
    var out = {};
    var q = String(url).split('?')[1] || '';
    q.split('&').forEach(function (pair) {
      if (!pair) return;
      var i = pair.indexOf('=');
      out[decodeURIComponent(i < 0 ? pair : pair.slice(0, i))] =
        i < 0 ? '' : decodeURIComponent(pair.slice(i + 1));
    });
    return out;
  };
  globalThis.getQuery = function (url, key) { return globalThis.parseQuery(url)[key] || ''; };
  globalThis.cut = function (str, start, end) {
    str = String(str);
    var i = start ? str.indexOf(start) : 0;
    if (i < 0) return '';
    i += start ? start.length : 0;
    var j = end ? str.indexOf(end, i) : str.length;
    if (j < 0) j = str.length;
    return str.slice(i, j);
  };
  globalThis.stringify = function (v) { return JSON.stringify(v); };
  // drpy 规则 js 常用存储 API -> 宿主桥 local（按源隔离）
  globalThis.setItem = function (k, v) { try { local.set('drpy', String(k), String(v)); } catch (e) {} };
  globalThis.getItem = function (k, def) {
    try { var v = local.get('drpy', String(k)); return v == null ? (def || '') : v; }
    catch (e) { return def || ''; }
  };
  globalThis.clearItem = function (k) { try { local.delete('drpy', String(k)); } catch (e) {} };
  // jsp：drpy 里 pdfh 的别名封装
  globalThis.$js = {
    toString: function (fn) {
      var src = String(fn);
      var i = src.indexOf('{'), j = src.lastIndexOf('}');
      return (i >= 0 && j > i) ? src.slice(i + 1, j) : src;
    }
  };
  globalThis.jsp = {
    pdfh: function (html, rule) { return pdfh(html, rule); },
    pdfa: function (html, rule) { return pdfa(html, rule); },
    pd: function (html, rule, base) { return pd(html, rule, base); }
  };

  // ---------- 模板（muban 基础版：仅 mxpro / mxone5 常用字段） ----------
  var muban = {
    mxpro: {
      class_parse: '.navbar-items li:gt(1):lt(8);a&&Text;a&&href;/(\\\\d+).html',
      一级: '.module-items .module-item;.module-item-caption&&Text;img&&data-src;.module-item-text&&Text;a&&href',
      二级: {
        title: 'h1&&Text;.module-info-tag&&Text',
        img: '.module-item-pic img&&data-src',
        desc: '.module-info-item:eq(0)&&Text;.module-info-item:eq(1)&&Text;.module-info-item:eq(2)&&Text;.module-info-item:eq(3)&&Text;.module-info-item:eq(4)&&Text',
        content: '.module-info-introduction-content&&Text',
        tabs: '.module-tab-item',
        tab_text: 'Text',
        lists: '.module-play-list:eq(#id) .module-play-list-link',
        list_text: 'Text',
        list_url: 'href'
      },
      搜索: '.module-search-item;.module-card-item-title&&Text;img&&data-src;.module-item-text&&Text;a&&href'
    },
    mxone5: {
      class_parse: '.nav-menu-items li;a&&Text;a&&href;/(\\\\d+).html',
      一级: '.module-items .module-item;.module-item-caption&&Text;img&&data-src;.module-item-text&&Text;a&&href',
      二级: {
        title: 'h1&&Text;.module-info-tag&&Text',
        img: '.module-item-pic img&&data-src',
        desc: '.module-info-item:eq(0)&&Text;.module-info-item:eq(1)&&Text;.module-info-item:eq(2)&&Text;.module-info-item:eq(3)&&Text;.module-info-item:eq(4)&&Text',
        content: '.module-info-introduction-content&&Text',
        tabs: '.module-tab-item',
        tab_text: 'Text',
        lists: '.module-play-list:eq(#id) .module-play-list-link',
        list_text: 'Text',
        list_url: 'href'
      },
      搜索: '.module-search-item;.module-card-item-title&&Text;img&&data-src;.module-item-text&&Text;a&&href'
    }
  };
  muban.vfed = {
    class_parse: '.fed-pops-navbar li:gt(0);a&&Text;a&&href;/(\\\\d+).html',
    一级: '.fed-list-item;.fed-list-title&&Text;.fed-list-pics&&data-original;.fed-list-remarks&&Text;a&&href',
    二级: {
      title: 'h1&&Text;.fed-deta-content li:eq(0)&&Text',
      img: '.fed-deta-images img&&data-original',
      desc: '.fed-deta-content li:eq(1)&&Text;.fed-deta-content li:eq(2)&&Text;.fed-deta-content li:eq(3)&&Text;.fed-deta-content li:eq(4)&&Text;.fed-deta-content li:eq(5)&&Text',
      content: '.fed-part-esan&&Text',
      tabs: '.fed-tabs-boxs .fed-tabs-item',
      tab_text: 'Text',
      lists: '.fed-play-item:eq(#id) li',
      list_text: 'Text',
      list_url: 'a&&href'
    },
    搜索: '.fed-list-item;.fed-list-title&&Text;.fed-list-pics&&data-original;.fed-list-remarks&&Text;a&&href'
  };
  muban['首图'] = muban.mxpro;
  muban['首图2'] = muban.mxone5;
  muban['默认'] = muban.mxpro;
  globalThis.muban = muban;
  globalThis.getMubans = function () { return muban; };

  // ---------- 规则状态 ----------
  var R = null;          // 规范化后的 rule
  var extValue = '';     // init(ext) 入参
  var fetchParams = { headers: {} };  // 规则 js 可读写的默认请求参数

  function normalizeRule(raw) {
    var rule = {};
    // 模板打底，规则自身字段覆盖
    var tpl = raw['模板'] || raw.template;
    if (tpl && muban[tpl]) {
      Object.keys(muban[tpl]).forEach(function (k) { rule[k] = muban[tpl][k]; });
    }
    Object.keys(raw).forEach(function (k) { rule[k] = raw[k]; });
    rule.host = trim(rule.host).replace(/\\/+$/, '');
    rule.homeUrl = rule.homeUrl || '/';
    rule.url = rule.url || '';
    rule.searchUrl = rule.searchUrl || '';
    rule.headers = rule.headers || {};
    rule.timeout = rule.timeout || 10000;
    rule.limit = rule.limit || 20;
    return rule;
  }

  function ruleHeaders(extra) {
    var h = {};
    Object.keys(R.headers || {}).forEach(function (k) {
      var v = String(R.headers[k]);
      if (v === 'MOBILE_UA') v = MOBILE_UA;
      else if (v === 'PC_UA') v = PC_UA;
      else if (v === 'UC_UA') v = UC_UA;
      else if (v === 'IOS_UA') v = IOS_UA;
      h[k] = v;
    });
    if (!h['User-Agent'] && !h['user-agent']) h['User-Agent'] = MOBILE_UA;
    if (extra) Object.keys(extra).forEach(function (k) { h[k] = extra[k]; });
    return h;
  }

  // 同步抓取（drpy 语义 request）：url 含 '#data' 时 POST 表单
  function fetchText(url, options) {
    options = options || {};
    var target = url;
    var body = options.body || options.data;
    var hashIdx = target.indexOf('#');
    if (hashIdx > 0 && body === undefined) {
      body = target.slice(hashIdx + 1);
      target = target.slice(0, hashIdx);
    }
    var res = req(target, {
      method: options.method || (body !== undefined && body !== null && body !== '' ? 'POST' : 'GET'),
      headers: ruleHeaders(options.headers || options.header),
      data: body,
      timeout: options.timeout || R.timeout || 10000
    });
    return res && res.content ? res.content : '';
  }

  // ---------- URL 模板替换 ----------
  // fyclass / fypage / fyfilter / ** / [首页替代] / (fypage-1) 算术
  function buildRuleUrl(template, vars) {
    var url = String(template || '');
    // [alt] 形式：第一页用方括号内地址（可含 fyclass），其余页用主地址
    var alt = url.match(/\\[([^\\]]+)\\]/);
    if (alt) {
      url = (vars.fypage === 1 || vars.fypage === '1') ? alt[1] : url.replace(alt[0], '');
    }
    url = url.replace(/\\(fypage\\s*([+-])\\s*(\\d+)\\)/g, function (_, op, n) {
      var p = parseInt(vars.fypage, 10) || 1;
      return String(op === '+' ? p + parseInt(n, 10) : p - parseInt(n, 10));
    });
    if (vars.fyclass !== undefined) url = url.split('fyclass').join(String(vars.fyclass));
    if (vars.fypage !== undefined) url = url.split('fypage').join(String(vars.fypage));
    if (vars.keyword !== undefined) url = url.split('**').join(encodeURIComponent(vars.keyword));
    if (vars.fyfilter !== undefined) url = url.split('fyfilter').join(vars.fyfilter);
    return urljoin(R.host + '/', url);
  }

  // filter_url 模板：{{fl.key}} 按筛选值/默认值填充
  function buildFilter(tid, extend) {
    if (!R.filter_url) return '';
    var fl = {};
    var def = (R.filter_def && R.filter_def[tid]) || {};
    Object.keys(def).forEach(function (k) { fl[k] = def[k]; });
    if (extend) Object.keys(extend).forEach(function (k) { fl[k] = extend[k]; });
    return String(R.filter_url).replace(/\\{\\{fl\\.(\\w+)\\}\\}/g, function (_, k) {
      return fl[k] === undefined ? '' : String(fl[k]);
    });
  }

  // ---------- 列表解析（一级/推荐/搜索共用） ----------
  // 选择器串：列表选择器;标题;图片;备注;链接（后四段为 pdfh 规则，'*' 表示复用）
  function parseListSelector(html, spec, pageUrl) {
    var parts = String(spec).split(';');
    var listSel = parts[0];
    var items = pdfa(html, listSel);
    var vods = [];
    items.forEach(function (itemHtml) {
      var title = parts[1] ? pdfh(itemHtml, parts[1]) : '';
      var pic = parts[2] ? pd(itemHtml, parts[2], pageUrl) : '';
      var remarks = parts[3] ? pdfh(itemHtml, parts[3]) : '';
      var link = parts[4] ? pd(itemHtml, parts[4], pageUrl) : '';
      if (!title && !link) return;
      vods.push({
        vod_id: link,
        vod_name: trim(title),
        vod_pic: pic,
        vod_remarks: trim(remarks)
      });
    });
    return vods;
  }

  // json: 模式：json:$.路径;标题字段;图片字段;备注字段;链接字段
  function jsonPath(obj, path) {
    var p = path.replace(/^\\$\\.?/, '');
    if (!p) return obj;
    var segs = p.split('.');
    var cur = obj;
    for (var i = 0; i < segs.length; i++) {
      if (cur == null) return undefined;
      var seg = segs[i];
      var m = seg.match(/^(\\w+)\\[(\\d+)\\]$/);
      if (m) cur = cur[m[1]] && cur[m[1]][parseInt(m[2], 10)];
      else cur = cur[seg];
    }
    return cur;
  }

  function parseListJSON(html, spec, pageUrl) {
    var body = String(spec).slice(5); // 去掉 json:
    var parts = body.split(';');
    var data;
    try { data = JSON.parse(html); } catch (e) { return []; }
    var list = jsonPath(data, parts[0].trim());
    if (!Array.isArray(list)) return [];
    return list.map(function (it) {
      function field(idx) {
        if (!parts[idx]) return '';
        var v = jsonPath(it, parts[idx].trim());
        return v == null ? '' : String(v);
      }
      var link = field(4);
      return {
        vod_id: link ? urljoin(pageUrl, link) : '',
        vod_name: field(1),
        vod_pic: field(2) ? urljoin(pageUrl, field(2)) : '',
        vod_remarks: field(3)
      };
    }).filter(function (v) { return v.vod_name || v.vod_id; });
  }

  // js: 自定义代码：缓存编译后的 Function，避免每次重复编译字符串
  var ruleFnCache = {};
  var ruleFnCacheCount = 0;
  function runRuleJS(code, scope) {
    var names = Object.keys(scope);
    var namesKey = names.join(',');
    var cacheKey = namesKey + '\\0' + code;
    var fn = ruleFnCache[cacheKey];
    if (!fn) {
      fn = new Function(namesKey, code + '\\n;return {input: typeof input!=="undefined"?input:undefined, VODS: typeof VODS!=="undefined"?VODS:undefined, VOD: typeof VOD!=="undefined"?VOD:undefined, TABS: typeof TABS!=="undefined"?TABS:undefined, LISTS: typeof LISTS!=="undefined"?LISTS:undefined};');
      if (ruleFnCacheCount >= 64) { ruleFnCache = {}; ruleFnCacheCount = 0; }
      ruleFnCache[cacheKey] = fn;
      ruleFnCacheCount++;
    }
    var values = names.map(function (n) { return scope[n]; });
    return fn.apply(null, values);
  }

  function baseScope(url) {
    if (!fetchParams || typeof fetchParams !== 'object') fetchParams = { headers: {} };
    if (!fetchParams.headers || typeof fetchParams.headers !== 'object') fetchParams.headers = ruleHeaders();
    return {
      input: url,
      MY_URL: url,
      HOST: R.host,
      rule: R,
      VODS: [],
      VOD: {},
      TABS: [],
      LISTS: [],
      request: function (u, opt) { return fetchText(u, opt); },
      req: req,
      pdfh: pdfh, pdfa: pdfa, pd: pd,
      jsp: globalThis.jsp, $js: globalThis.$js,
      log: log, print: print,
      md5: md5, base64Encode: base64Encode, base64Decode: base64Decode,
      setItem: globalThis.setItem, getItem: globalThis.getItem, clearItem: globalThis.clearItem,
      urljoin: urljoin, buildUrl: globalThis.buildUrl,
      encodeUrl: globalThis.encodeUrl, decodeUrl: globalThis.decodeUrl,
      parseQuery: globalThis.parseQuery, getQuery: globalThis.getQuery,
      cut: globalThis.cut, sleep: sleep,
      fetch_params: fetchParams,
      MY_CATE: '', MY_FL: {}
    };
  }

  // spec 可为选择器串 / json: / js: / '*'（复用 fallbackSpec）
  function parseList(html, spec, pageUrl, fallbackSpec) {
    if (!spec || spec === '*') spec = fallbackSpec;
    if (!spec) return [];
    spec = String(spec);
    if (spec.indexOf('js:') === 0) {
      var scope = baseScope(pageUrl);
      var out = runRuleJS(spec.slice(3), scope);
      var vods = (out && out.VODS) || scope.VODS || [];
      return vods.map(normalizeVod);
    }
    if (spec.indexOf('json:') === 0) return parseListJSON(html, spec, pageUrl);
    return parseListSelector(html, spec, pageUrl);
  }

  function normalizeVod(v) {
    return {
      vod_id: String(v.vod_id || v.id || ''),
      vod_name: String(v.vod_name || v.name || ''),
      vod_pic: String(v.vod_pic || v.pic || ''),
      vod_remarks: String(v.vod_remarks || v.remarks || '')
    };
  }

  // ---------- 分类 ----------
  function parseClasses(html) {
    var classes = [];
    if (R.class_name && R.class_url) {
      var names = String(R.class_name).split('&');
      var urls = String(R.class_url).split('&');
      names.forEach(function (name, i) {
        if (trim(name)) classes.push({ type_id: trim(urls[i] || name), type_name: trim(name) });
      });
      return classes;
    }
    if (R.class_parse) {
      var parts = String(R.class_parse).split(';');
      var items = pdfa(html, parts[0]);
      var exclude = R.cate_exclude ? String(R.cate_exclude).split('|') : [];
      var idRegex = parts[3] ? new RegExp(parts[3]) : null;
      items.forEach(function (itemHtml) {
        var name = parts[1] ? trim(pdfh(itemHtml, parts[1])) : '';
        var href = parts[2] ? pdfh(itemHtml, parts[2]) : '';
        var id = href;
        if (idRegex) {
          var m = href.match(idRegex);
          id = m ? (m[1] || m[0]) : href;
        }
        if (!name || exclude.indexOf(name) >= 0) return;
        classes.push({ type_id: String(id), type_name: name });
      });
    }
    return classes;
  }

  // ---------- 详情（二级） ----------
  function parseDetail(html, spec, pageUrl) {
    var vod = {
      vod_id: pageUrl, vod_name: '', vod_pic: '', vod_remarks: '',
      vod_year: '', vod_area: '', vod_actor: '', vod_director: '',
      vod_content: '', vod_play_from: '', vod_play_url: ''
    };
    if (!spec) return vod;
    if (typeof spec === 'string' && spec.indexOf('js:') === 0) {
      var scope = baseScope(pageUrl);
      scope.VOD = vod;
      var out = runRuleJS(spec.slice(3), scope);
      var v = (out && out.VOD) || scope.VOD;
      Object.keys(vod).forEach(function (k) { if (v[k] !== undefined) vod[k] = v[k]; });
      if (Array.isArray(v.vod_play_from)) vod.vod_play_from = v.vod_play_from.join('$$$');
      if (Array.isArray(v.vod_play_url)) vod.vod_play_url = v.vod_play_url.join('$$$');
      return vod;
    }
    if (typeof spec !== 'object') return vod;

    if (spec.title) {
      var tp = String(spec.title).split(';');
      vod.vod_name = trim(pdfh(html, tp[0]));
      if (tp[1]) vod.type_name = trim(pdfh(html, tp[1]));
    }
    if (spec.img) vod.vod_pic = pd(html, spec.img, pageUrl);
    if (spec.desc) {
      var dp = String(spec.desc).split(';');
      var fields = ['vod_remarks', 'vod_year', 'vod_area', 'vod_actor', 'vod_director'];
      dp.forEach(function (sel, i) {
        if (sel && fields[i]) vod[fields[i]] = trim(pdfh(html, sel));
      });
    }
    if (spec.content) vod.vod_content = trim(pdfh(html, spec.content));

    // 线路 tabs + 每线剧集 lists（#id 占位线路序号）
    var tabNames = [];
    if (spec.tabs) {
      pdfa(html, spec.tabs).forEach(function (tabHtml) {
        var name = spec.tab_text ? trim(pdfh(tabHtml, spec.tab_text)) : trim(pdfh(tabHtml, 'Text'));
        tabNames.push(name || '线路' + (tabNames.length + 1));
      });
    }
    if (R.tab_remove) {
      var remove = String(R.tab_remove).split('|');
      tabNames = tabNames.filter(function (n) { return remove.indexOf(n) < 0; });
    }
    if (tabNames.length === 0) tabNames = ['默认线路'];
    if (R.tab_rename) {
      var rename = {};
      String(R.tab_rename).split('|').forEach(function (pair) {
        var i = pair.indexOf('>');
        if (i > 0) rename[pair.slice(0, i)] = pair.slice(i + 1);
      });
      tabNames = tabNames.map(function (n) { return rename[n] || n; });
    }

    var playUrls = tabNames.map(function (_, idx) {
      if (!spec.lists) return '';
      var sel = String(spec.lists).split('#id').join(String(idx));
      var eps = [];
      pdfa(html, sel).forEach(function (epHtml) {
        var name = spec.list_text ? trim(pdfh(epHtml, spec.list_text)) : trim(pdfh(epHtml, 'Text'));
        var href = '';
        if (spec.list_url) {
          href = pd(epHtml, spec.list_url, pageUrl);
          // list_url 为裸属性名（'href'）时指元素自身属性，桥需带选择器段
          if (!href && /^[a-zA-Z][\\w-]*$/.test(spec.list_url)) {
            href = pd(epHtml, '*&&' + spec.list_url, pageUrl) ||
                   pd(epHtml, 'a&&' + spec.list_url, pageUrl);
          }
        } else {
          href = pd(epHtml, 'a&&href', pageUrl);
        }
        if (!href) return;
        eps.push((name || '播放') + '$' + href);
      });
      return eps.join('#');
    });

    // tab_order：按给定顺序重排线路（未列出的保持原序排后）
    if (R.tab_order) {
      var order = String(R.tab_order).split('|');
      var idxs = tabNames.map(function (_, i) { return i; }).sort(function (a, b) {
        var ia = order.indexOf(tabNames[a]); var ib = order.indexOf(tabNames[b]);
        return (ia < 0 ? 999 : ia) - (ib < 0 ? 999 : ib);
      });
      tabNames = idxs.map(function (i) { return tabNames[i]; });
      playUrls = idxs.map(function (i) { return playUrls[i]; });
    }

    vod.vod_play_from = tabNames.join('$$$');
    vod.vod_play_url = playUrls.join('$$$');
    return vod;
  }

  // ---------- spider 包装 ----------
  function ensureRule() {
    if (R) return R;
    var raw = (typeof rule !== 'undefined' && rule && typeof rule === 'object')
      ? rule : globalThis.rule;
    if (!raw || typeof raw !== 'object') {
      throw new Error('drpy 宿主：未找到 rule 对象（脚本不是 drpy 规则形态）');
    }
    R = normalizeRule(raw);
    fetchParams = { headers: ruleHeaders(), timeout: R.timeout };
    globalThis.rule = R;
    if (R['预处理']) {
      var code = String(R['预处理']);
      if (code.indexOf('js:') === 0) code = code.slice(3);
      runRuleJS(code, baseScope(R.host));
      R = normalizeRule(R); // 预处理可能改 host/headers
      fetchParams = { headers: ruleHeaders(), timeout: R.timeout };
      globalThis.rule = R;
    }
    return R;
  }

  var spider = {
    init: function (ext) {
      extValue = ext || '';
      ensureRule();
      return '';
    },
    home: function () {
      ensureRule();
      var homeUrl = buildRuleUrl(R.homeUrl, {});
      var html = fetchText(homeUrl);
      var classes = parseClasses(html);
      var spec = R['推荐'] || R['一级'];
      var list = [];
      try { list = parseList(html, spec, homeUrl, R['一级']); } catch (e) { log('drpy 推荐解析失败: ' + e.message); }
      var out = { 'class': classes, list: list };
      if (R.filter) out.filters = R.filter;
      return JSON.stringify(out);
    },
    category: function (tid, pg, filter, extend) {
      ensureRule();
      pg = parseInt(pg, 10) || 1;
      var url = buildRuleUrl(R.url, {
        fyclass: tid, fypage: pg, fyfilter: buildFilter(tid, extend)
      });
      var html = fetchText(url);
      var list = parseList(html, R['一级'], url, R['推荐']);
      if (R.double) {
        // double: 列表项再套一层（部分站点一级选择器命中容器）
        list = list.filter(function (v) { return v.vod_name; });
      }
      return JSON.stringify({
        list: list, page: pg, pagecount: list.length ? pg + 1 : pg,
        limit: R.limit, total: list.length
      });
    },
    search: function (wd, quick, pg) {
      ensureRule();
      pg = parseInt(pg, 10) || 1;
      if (!R.searchUrl) return JSON.stringify({ list: [] });
      var url = buildRuleUrl(R.searchUrl, { keyword: wd, fypage: pg });
      var html = fetchText(url);
      var spec = R['搜索'] || '*';
      var list = parseList(html, spec, url, R['一级']);
      return JSON.stringify({ list: list, page: pg, pagecount: list.length ? pg + 1 : pg });
    },
    detail: function (ids) {
      ensureRule();
      var id = Array.isArray(ids) ? ids[0] : ids;
      var url = urljoin(R.host + '/', String(id));
      var html = fetchText(url);
      var vod = parseDetail(html, R['二级'], url);
      return JSON.stringify({ list: [vod] });
    },
    play: function (flag, id) {
      ensureRule();
      var input = String(id);
      if (R.lazy) {
        var code = String(R.lazy);
        if (code.indexOf('js:') === 0) code = code.slice(3);
        var scope = baseScope(input);
        scope.flag = flag;
        var out = runRuleJS(code, scope);
        var result = (out && out.input !== undefined) ? out.input : input;
        if (result && typeof result === 'object') {
          return JSON.stringify({
            parse: result.parse === undefined ? 0 : result.parse,
            url: result.url || '',
            header: result.header || result.headers || ruleHeaders()
          });
        }
        input = String(result);
      }
      var direct = /\\.(m3u8|mp4|flv|mkv|mpd)(\\?|$)/i.test(input);
      return JSON.stringify({
        parse: direct ? 0 : 1,
        url: input,
        header: ruleHeaders()
      });
    }
  };

  globalThis.__drpy_spider = spider;
  // 供 JSEngine 的 __mm_resolveSpider 识别（module.exports 优先于 rule 报错分支）
  if (typeof module !== 'undefined' && module.exports) {
    module.exports = spider;
  }
})();

"""
}
