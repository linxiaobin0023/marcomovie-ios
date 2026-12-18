import Foundation

// MARK: - WebView 注入脚本
//
// bridgeScript：documentStart 注入全部 frame，安装 __mmBridge 回传通道与
// 嗅探钩子（video/source 元素、fetch、XHR、performance 资源、DOM 链接）。
// extractionBody：页面加载后经 callAsyncJavaScript 在主框架执行，
// 入参 cfgJSON（mode + 选择器规则），返回提取结果 JSON 字符串。
// 两段脚本都只回传候选/提取数据，不执行任何特权动作。

enum WebViewScripts {

    static let bridgeName = "__mmBridge"

    /// 嗅探 + 桥。候选经 postMessage({type:'candidate',url,source,page}) 回传，
    /// Swift 侧评分取舍；脚本内先按媒体扩展名粗筛并去重，避免消息洪水。
    static let bridgeScript = #"""
    (function () {
      if (window.__mmSniffInstalled) return;
      window.__mmSniffInstalled = true;
      function send(type, data) {
        try {
          var msg = { type: type };
          for (var k in data) msg[k] = data[k];
          window.webkit.messageHandlers.__mmBridge.postMessage(msg);
        } catch (e) {}
      }
      window.__mmSend = send;
      var seen = {};
      var MEDIA = /\.(m3u8|mp4|flv|mkv|mov|webm|avi|wmv|mpd|m4v|ts|m4s)(\?|#|\/|$)/i;
      function report(rawUrl, source) {
        if (!rawUrl || typeof rawUrl !== 'string') return;
        var url;
        try { url = new URL(rawUrl, location.href).href; } catch (e) { return; }
        if (!/^https?:/i.test(url)) return;
        var lower = url.toLowerCase();
        if (!MEDIA.test(url) && lower.indexOf('.m3u8') < 0 && source !== 'video' && source !== 'source') return;
        var key = source + '|' + url;
        if (seen[key]) return;
        seen[key] = true;
        send('candidate', { url: url, source: source, page: location.href });
      }
      window.__mmReport = report;

      function scanVideo() {
        try {
          document.querySelectorAll('video').forEach(function (v) {
            report(v.currentSrc || v.src, 'video');
            v.querySelectorAll('source').forEach(function (s) { report(s.src, 'source'); });
          });
          document.querySelectorAll('source[src]').forEach(function (s) { report(s.src, 'source'); });
        } catch (e) {}
      }
      window.__mmScan = function () {
        scanVideo();
        try {
          document.querySelectorAll('a[href], embed[src], iframe[src]').forEach(function (el) {
            report(el.href || el.src, 'dom');
          });
        } catch (e) {}
        try {
          performance.getEntriesByType('resource').forEach(function (e) { report(e.name, 'performance'); });
        } catch (e) {}
      };

      // fetch / XHR 钩子：只观察 URL，不改请求与响应。
      try {
        var origFetch = window.fetch;
        if (origFetch) {
          window.fetch = function () {
            try {
              var arg = arguments[0];
              report(typeof arg === 'string' ? arg : (arg && arg.url), 'fetch');
            } catch (e) {}
            return origFetch.apply(this, arguments);
          };
        }
      } catch (e) {}
      try {
        var origOpen = XMLHttpRequest.prototype.open;
        XMLHttpRequest.prototype.open = function (method, url) {
          try { report(url, 'xhr'); } catch (e) {}
          return origOpen.apply(this, arguments);
        };
      } catch (e) {}
      try {
        if (window.PerformanceObserver) {
          var observer = new PerformanceObserver(function (list) {
            list.getEntries().forEach(function (e) { report(e.name, 'performance'); });
          });
          observer.observe({ entryTypes: ['resource'] });
        }
      } catch (e) {}

      // DOM 变化（SPA 注入播放器）时重扫 video。
      try {
        var mo = new MutationObserver(function () { scanVideo(); });
        var startObserve = function () {
          if (document.documentElement) {
            mo.observe(document.documentElement, { childList: true, subtree: true });
          }
        };
        if (document.documentElement) startObserve();
        else document.addEventListener('DOMContentLoaded', startObserve);
      } catch (e) {}
      document.addEventListener('DOMContentLoaded', function () { window.__mmScan(); });
      setInterval(function () { scanVideo(); }, 1500);

      // 尝试触发播放（很多站要点播放按钮才发 m3u8 请求）：
      // 只点 class/id 含 play 的非链接元素与 video 本身，避免点到广告跳转。
      window.__mmTryPlay = function () {
        try {
          document.querySelectorAll('video').forEach(function (v) {
            v.muted = true;
            var p = v.play && v.play();
            if (p && p.catch) p.catch(function () {});
          });
        } catch (e) {}
        try {
          var selectors = ['.vjs-big-play-button', '.dplayer-play-icon', '.dplayer-mobile-play',
            '.art-play', '.plyr__control--overlaid', '.jw-icon-display', '.xgplayer-start',
            '[class*="play-btn"]', '[class*="playBtn"]', '[id*="play-btn"]', 'button[class*="play"]'];
          for (var i = 0; i < selectors.length; i++) {
            var el = document.querySelector(selectors[i]);
            if (el && el.tagName !== 'A') { el.click(); break; }
          }
        } catch (e) {}
      };
    })();
    """#

    /// DOM 提取函数体（callAsyncJavaScript，参数 cfgJSON）。
    /// cfg: {mode: home|category|search|detail, listSelector?, itemTitle?, ...}
    /// 选择器规格：css / css@attr / css&&attr，|| 备选，attr 可为 Text/Html。
    /// 无规则时走通用启发式（a+img+标题评分、nav 分类、同站集数链接分组）。
    static let extractionBody = #"""
    var cfg = {};
    try { cfg = JSON.parse(cfgJSON || '{}'); } catch (e) {}
    function txt(el) {
      if (!el) return '';
      return (el.innerText || el.textContent || '').replace(/\s+/g, ' ').trim();
    }
    function abs(u) {
      if (!u) return '';
      try { return new URL(u, location.href).href; } catch (e) { return ''; }
    }
    function pick(root, spec) {
      if (!spec) return '';
      var parts = String(spec).split('||');
      for (var i = 0; i < parts.length; i++) {
        var p = parts[i].trim();
        if (!p) continue;
        var sel = p, attr = null;
        var amp = p.lastIndexOf('&&');
        var at = p.lastIndexOf('@');
        if (amp >= 0) { sel = p.slice(0, amp); attr = p.slice(amp + 2); }
        else if (at > 0) { sel = p.slice(0, at); attr = p.slice(at + 1); }
        var el = null;
        try { el = sel ? root.querySelector(sel) : root; } catch (e) { el = null; }
        if (!el) continue;
        var v;
        if (!attr || attr === 'Text' || attr === 'text') v = txt(el);
        else if (attr === 'Html' || attr === 'html') v = el.innerHTML || '';
        else v = el.getAttribute(attr) || '';
        v = String(v).trim();
        if (v) return v;
      }
      return '';
    }
    function imgSrc(img) {
      if (!img) return '';
      var attrs = ['data-src', 'data-original', 'data-lazy-src', 'data-echo', 'src'];
      for (var i = 0; i < attrs.length; i++) {
        var v = img.getAttribute(attrs[i]);
        if (v && v.indexOf('data:') !== 0 && !/placeholder|loading|blank|logo/i.test(v)) return abs(v);
      }
      return '';
    }
    function anchorTitle(a) {
      var t = (a.getAttribute('title') || '').trim();
      if (t) return t;
      var img = a.querySelector('img');
      if (img && (img.getAttribute('alt') || '').trim()) return img.getAttribute('alt').trim();
      var named = a.querySelector('[class*="title"],[class*="name"],h3,h4');
      if (named && txt(named)) return txt(named);
      return txt(a).slice(0, 80);
    }
    function remarksOf(a) {
      var box = a.closest('li') || a.parentElement;
      if (!box) return '';
      var el = box.querySelector('[class*="remark"],[class*="note"],[class*="status"],[class*="score"],[class*="year"]');
      if (el && txt(el) && txt(el).length <= 24) return txt(el);
      var m = txt(box).match(/(更新至?\d+集|全\d+集|第\d+集|已完结|完结|HD|预告)/);
      return m ? m[1] : '';
    }

    function ruleItems() {
      var nodes = [];
      try { nodes = [].slice.call(document.querySelectorAll(cfg.listSelector)); } catch (e) {}
      var items = [], seen = {};
      nodes.forEach(function (node) {
        var a = node.tagName === 'A' ? node : node.querySelector('a[href]');
        var link = abs(pick(node, cfg.itemLink) || (a ? a.getAttribute('href') : ''));
        if (!/^https?:/.test(link) || seen[link]) return;
        var title = pick(node, cfg.itemTitle) || (a ? anchorTitle(a) : txt(node).slice(0, 80));
        if (!title) return;
        var pic = abs(pick(node, cfg.itemPic)) || imgSrc(node.querySelector('img'));
        seen[link] = true;
        items.push({ id: link, title: title, pic: pic, remarks: pick(node, cfg.itemRemarks) || (a ? remarksOf(a) : '') });
      });
      return items;
    }

    function genericItems() {
      var stop = /^(首页|上一页|下一页|更多|登录|注册|搜索|分类|排行|留言|反馈|APP|下载|会员|充值|收藏|历史|播放记录)$/;
      var scored = [];
      document.querySelectorAll('a[href]').forEach(function (a, idx) {
        if (a.closest('header,footer,nav')) return;
        var href = abs(a.getAttribute('href'));
        if (!/^https?:/.test(href)) return;
        var path = '';
        try { path = new URL(href).pathname; } catch (e) {}
        if (/(login|register|search|member|user|tag|author)/i.test(path)) return;
        var img = a.querySelector('img');
        var pic = imgSrc(img);
        if (!pic) {
          var box = a.closest('li') || a.parentElement;
          if (box) pic = imgSrc(box.querySelector('img'));
        }
        if (!img && /\/(vodtype|type|category|class|list|vodshow)\//i.test(path)) return;
        var title = anchorTitle(a);
        if (!title || title.length < 2 || title.length > 80 || stop.test(title)) return;
        var score = 0;
        if (pic) score += 3;
        if (/(detail|vod|play|movie|video|show|bangumi|anime|film)/i.test(path)) score += 2;
        if (/\d{2,}/.test(path)) score += 1;
        if (title.length >= 2 && title.length <= 40) score += 1;
        scored.push({ idx: idx, score: score, item: { id: href, title: title, pic: pic, remarks: remarksOf(a) } });
      });
      var kept = scored.filter(function (s) { return s.score >= 4; });
      if (kept.length < 3) kept = scored.filter(function (s) { return s.score >= 3; });
      var seen = {}, items = [];
      kept.forEach(function (s) {
        if (seen[s.item.id]) return;
        seen[s.item.id] = true;
        items.push(s.item);
      });
      return items.slice(0, 80);
    }

    function extractCategories() {
      var cats = [], seen = {};
      var anchors;
      if (cfg.categorySelector) {
        try { anchors = [].slice.call(document.querySelectorAll(cfg.categorySelector)); } catch (e) { anchors = []; }
        // 选择器命中的可能是容器，展开其内部链接。
        var expanded = [];
        anchors.forEach(function (el) {
          if (el.tagName === 'A') expanded.push(el);
          else el.querySelectorAll('a[href]').forEach(function (a) { expanded.push(a); });
        });
        anchors = expanded;
      } else {
        anchors = [].slice.call(document.querySelectorAll(
          'header a[href], nav a[href], [class*="nav"] a[href], [class*="menu"] a[href], [class*="category"] a[href]'));
      }
      anchors.forEach(function (a) {
        var name = txt(a);
        var href = abs(a.getAttribute('href'));
        if (!name || name.length > 10 || !/^https?:/.test(href)) return;
        if (/^(首页|登录|注册|搜索|会员|APP|下载|排行|留言)$/.test(name)) return;
        if (seen[href]) return;
        seen[href] = true;
        cats.push({ id: href, name: name });
      });
      return cats.slice(0, 24);
    }

    function episodeAnchorsIn(root) {
      var list = [];
      root.querySelectorAll('a[href]').forEach(function (a) {
        var href = abs(a.getAttribute('href'));
        if (!/^https?:/.test(href)) return;
        list.push({ title: txt(a) || a.getAttribute('title') || '', url: href });
      });
      return list;
    }

    function extractDetail() {
      var title = pick(document, cfg.detailTitle);
      if (!title) {
        var h1 = document.querySelector('h1');
        title = txt(h1);
      }
      if (!title) {
        var og = document.querySelector('meta[property="og:title"]');
        title = og ? (og.getAttribute('content') || '').trim() : '';
      }
      if (!title) title = (document.title || '').split(/[-_|]/)[0].trim();
      var pic = abs(pick(document, cfg.detailPic));
      if (!pic) {
        var ogImg = document.querySelector('meta[property="og:image"]');
        pic = ogImg ? abs(ogImg.getAttribute('content')) : '';
      }
      if (!pic) pic = imgSrc(document.querySelector('[class*="poster"] img,[class*="pic"] img,.thumb img'));
      var desc = pick(document, cfg.detailDesc);
      if (!desc) {
        var meta = document.querySelector('meta[name="description"]');
        desc = meta ? (meta.getAttribute('content') || '').trim() : '';
      }
      if (!desc) desc = txt(document.querySelector('[class*="desc"],[class*="intro"],[class*="synopsis"]')).slice(0, 600);

      var lines = [];
      if (cfg.lineSelector) {
        var containers = [];
        try { containers = [].slice.call(document.querySelectorAll(cfg.lineSelector)); } catch (e) {}
        containers.forEach(function (box, i) {
          var eps = cfg.episodeSelector
            ? [].slice.call(box.querySelectorAll(cfg.episodeSelector)).map(function (el) {
                var a = el.tagName === 'A' ? el : el.querySelector('a[href]');
                return a ? { title: txt(a), url: abs(a.getAttribute('href')) } : null;
              }).filter(function (e) { return e && /^https?:/.test(e.url); })
            : episodeAnchorsIn(box);
          if (!eps.length) return;
          var name = pick(box, cfg.lineName) || box.getAttribute('data-name') || ('线路' + (lines.length + 1));
          lines.push({ name: name, episodes: eps.slice(0, 500) });
        });
      }
      if (!lines.length && cfg.episodeSelector) {
        var eps2 = [];
        try {
          document.querySelectorAll(cfg.episodeSelector).forEach(function (el) {
            var a = el.tagName === 'A' ? el : el.querySelector('a[href]');
            if (!a) return;
            var href = abs(a.getAttribute('href'));
            if (/^https?:/.test(href)) eps2.push({ title: txt(a), url: href });
          });
        } catch (e) {}
        if (eps2.length) lines.push({ name: '线路1', episodes: eps2.slice(0, 500) });
      }
      if (!lines.length) {
        // 通用：集数样式链接按所在 ul/ol 分组为线路。
        var epPattern = /(第\s*\d+\s*[集话期回]|EP?\s*\d+|正片|播放|HD|蓝光|高清|^\d{1,4}$)/i;
        var groups = [], byList = new Map();
        document.querySelectorAll('a[href]').forEach(function (a) {
          if (a.closest('header,footer,nav')) return;
          var href = abs(a.getAttribute('href'));
          if (!/^https?:/.test(href)) return;
          var label = txt(a);
          var isPlay = /\/(play|vodplay|watch)\//i.test(href);
          if (!isPlay && !epPattern.test(label)) return;
          if (label.length > 30) return;
          var listEl = a.closest('ul,ol') || a.parentElement;
          if (!byList.has(listEl)) {
            var group = { el: listEl, episodes: [] };
            byList.set(listEl, group);
            groups.push(group);
          }
          byList.get(listEl).episodes.push({ title: label, url: href });
        });
        groups.filter(function (g) { return g.episodes.length >= 1; })
          .slice(0, 10)
          .forEach(function (g) {
            var name = '';
            var node = g.el;
            for (var i = 0; i < 3 && node && !name; i++) {
              var prev = node.previousElementSibling;
              if (prev && txt(prev) && txt(prev).length <= 16 && !prev.querySelector('a[href]')) name = txt(prev);
              node = node.parentElement;
            }
            lines.push({ name: name || ('线路' + (lines.length + 1)), episodes: g.episodes.slice(0, 500) });
          });
      }
      return { detail: { title: title, pic: pic, desc: desc }, lines: lines };
    }

    var result = { url: location.href, title: document.title || '' };
    if (cfg.mode === 'detail') {
      var d = extractDetail();
      result.detail = d.detail;
      result.lines = d.lines;
    } else {
      result.items = cfg.listSelector ? ruleItems() : genericItems();
      if (cfg.mode === 'home') result.categories = extractCategories();
    }
    return JSON.stringify(result);
    """#
}
