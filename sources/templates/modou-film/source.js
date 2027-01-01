'use strict';
var API = "https://www.mdzyapi.com/api.php/provide/vod/";
var HEADERS = {};
var CATEGORY_ACTION = "detail";
var LINE_ORDER = ["modum3u8"];
var EPISODE_STRIDE = 100000;

function str(v) {
  if (v === null || v === undefined || typeof v === 'boolean') return '';
  return String(v).trim();
}
function cleanText(v) {
  var text = str(v);
  if (!text) return '';
  text = text.replace(/<[^>]+>/g, ' ')
    .replace(/&nbsp;/g, ' ').replace(/&amp;/g, '&')
    .replace(/&lt;/g, '<').replace(/&gt;/g, '>')
    .replace(/&quot;/g, '"').replace(/&#39;/g, "'");
  return text.split(/\s+/).filter(function (p) { return p; }).join(' ');
}
function buildUrl(params) {
  var parts = API.split('?');
  var base = parts[0];
  var query = {};
  if (parts.length > 1) {
    parts.slice(1).join('?').split('&').forEach(function (pair) {
      if (!pair) return;
      var idx = pair.indexOf('=');
      var key = idx >= 0 ? pair.slice(0, idx) : pair;
      var value = idx >= 0 ? pair.slice(idx + 1) : '';
      try { query[decodeURIComponent(key)] = decodeURIComponent(value); }
      catch (e) { query[key] = value; }
    });
  }
  Object.keys(params).forEach(function (key) { query[key] = String(params[key]); });
  var encoded = Object.keys(query).map(function (key) {
    return encodeURIComponent(key) + '=' + encodeURIComponent(query[key]);
  }).join('&');
  return encoded ? base + '?' + encoded : base;
}
function fetchJson(params) {
  var response = host.fetch({
    url: buildUrl(params), method: 'GET',
    headers: HEADERS, timeoutMs: 10000
  });
  if (!response || response.status === 0) {
    throw new Error((response && response.error) || '接口请求失败');
  }
  if (!response.ok) throw new Error('接口 HTTP ' + response.status);
  var root = JSON.parse(response.text || '{}');
  if (Array.isArray(root)) return { list: root };
  return root || {};
}
function listOf(root) {
  if (Array.isArray(root.list)) return root.list;
  if (Array.isArray(root.data)) return root.data;
  return [];
}
function poster(v) {
  var text = str(v);
  if (text.indexOf('//') === 0) text = 'https:' + text;
  return /^https?:\/\//.test(text) ? text : '';
}
function mapItem(dict) {
  if (!dict || typeof dict !== 'object') return null;
  var id = parseInt(str(dict.vod_id), 10);
  var title = str(dict.vod_name);
  if (!(id > 0) || !title) return null;
  var remarks = str(dict.vod_remarks);
  // tags 只留真类型：备注/年份/地区拼进 tags 会污染
  // 首页筛选类型行（更新至第X集/2026/大陆…）。
  var tags = [str(dict.type_name), str(dict.vod_class)]
    .filter(function (p) { return p; });
  var total = 0;
  var matched = remarks.match(/(\d+)\s*集/);
  if (matched) total = parseInt(matched[1], 10) || 0;
  return {
    id: id,
    title: title,
    cover: poster(dict.vod_pic),
    year: str(dict.vod_year),
    area: str(dict.vod_area),
    tags: tags,
    description: cleanText(dict.vod_content || dict.vod_blurb),
    score: parseFloat(str(dict.vod_score)) || 0,
    total_episodes: total,
    is_finished: remarks.indexOf('完结') >= 0
  };
}
function mapItems(root) {
  return listOf(root).map(mapItem).filter(function (item) { return item; });
}
function pagination(root, page) {
  return {
    page: parseInt(str(root.page), 10) || page || 1,
    pages: parseInt(str(root.pagecount), 10) || 0,
    size: parseInt(str(root.limit), 10) || 24,
    total: parseInt(str(root.total), 10) || 0
  };
}
function playableUrl(hint) {
  var text = str(hint);
  var idx = text.lastIndexOf('$');
  if (idx >= 0) {
    var tail = text.slice(idx + 1).trim();
    if (/^https?:\/\//.test(tail)) return tail;
  }
  return text;
}
function parseLines(dict) {
  var fromRaw = str(dict.vod_play_from);
  var urlRaw = str(dict.vod_play_url);
  if (!urlRaw) return [];
  var names = fromRaw ? fromRaw.split('$$$') : [];
  var groups = urlRaw.split('$$$');
  var lines = [];
  groups.forEach(function (group, lineIndex) {
    var name = str(names[lineIndex]) || ('线路' + (lineIndex + 1));
    var episodes = [];
    group.split('#').forEach(function (part) {
      var segment = part.trim();
      if (!segment) return;
      var title = '';
      var hint = segment;
      var dollar = segment.indexOf('$');
      if (dollar >= 0) {
        title = segment.slice(0, dollar).trim();
        hint = segment.slice(dollar + 1).trim();
      }
      if (!title) title = '第' + (episodes.length + 1) + '集';
      var url = playableUrl(hint);
      if (!/^https?:\/\//.test(url)) return;
      episodes.push({ title: title, url: url });
    });
    if (episodes.length) lines.push({ name: name, episodes: episodes });
  });
  // 平铺后首集即详情自动播放目标：实测可拉清单的线路与 m3u8 线路优先。
  function lineScore(line) {
    var url = line.episodes[0] ? line.episodes[0].url.toLowerCase() : '';
    if (url.indexOf('.m3u8') >= 0) return 0;
    if (url.indexOf('.mp4') >= 0) return 1;
    return 2;
  }
  return lines.map(function (line, index) {
    var preferred = LINE_ORDER.indexOf(line.name);
    return { line: line, index: index,
             score: (preferred >= 0 ? preferred : 100 + lineScore(line)) };
  }).sort(function (a, b) {
    return a.score - b.score || a.index - b.index;
  }).map(function (entry) { return entry.line; });
}
function flattenLines(lines) {
  var result = [];
  lines.forEach(function (line, lineIndex) {
    line.episodes.forEach(function (episode, episodeIndex) {
      result.push({
        ep_num: lineIndex * EPISODE_STRIDE + episodeIndex + 1,
        title: lines.length > 1 ? line.name + ' · ' + episode.title : episode.title,
        url: episode.url
      });
    });
  });
  return result;
}
function detailDict(id) {
  var root = fetchJson({ ac: 'detail', ids: id });
  var list = listOf(root);
  if (list.length && list[0] && typeof list[0] === 'object') return list[0];
  if (root.vod_id !== undefined) return root;
  throw new Error('详情接口没有返回条目');
}
function categoryPage(cate, page) {
  var first = fetchJson({ ac: CATEGORY_ACTION, t: cate, pg: page });
  var items = mapItems(first);
  if (items.length || page > 1) {
    return { items: items, pagination: pagination(first, page) };
  }
  var other = CATEGORY_ACTION === 'detail' ? 'list' : 'detail';
  var second = fetchJson({ ac: other, t: cate, pg: page });
  return { items: mapItems(second), pagination: pagination(second, page) };
}

module.exports = {
  home: function (input) {
    // ac=list 不带 vod_pic，首页海报全占位；先走分类动作
    // （detail 带海报），空结果再回退另一动作。
    var first = fetchJson({ ac: CATEGORY_ACTION });
    var items = mapItems(first);
    if (items.length) {
      return { items: items, pagination: pagination(first, 1) };
    }
    var other = CATEGORY_ACTION === 'detail' ? 'list' : 'detail';
    var second = fetchJson({ ac: other });
    return { items: mapItems(second), pagination: pagination(second, 1) };
  },
  category: function (input) {
    return categoryPage(input.cate, Math.max(parseInt(input.page, 10) || 1, 1));
  },
  search: function (input) {
    var keyword = str(input.q);
    if (!keyword) throw new Error('搜索关键词为空');
    var page = Math.max(parseInt(input.page, 10) || 1, 1);
    var root = fetchJson({ ac: 'detail', wd: keyword, pg: page });
    return { items: mapItems(root), pagination: pagination(root, page) };
  },
  detail: function (input) {
    var dict = detailDict(input.id);
    var item = mapItem(dict);
    if (!item) throw new Error('详情接口没有返回条目');
    var lines = parseLines(dict);
    var flat = flattenLines(lines);
    var maxEpisodes = 0;
    lines.forEach(function (line) {
      maxEpisodes = Math.max(maxEpisodes, line.episodes.length);
    });
    item.episodes = flat.map(function (episode) {
      return { ep_num: episode.ep_num, title: episode.title };
    });
    item.total_episodes = Math.max(item.total_episodes || 0, maxEpisodes);
    return item;
  },
  playback: function (input) {
    var dict = detailDict(input.id);
    var flat = flattenLines(parseLines(dict));
    var ep = parseInt(input.ep, 10);
    for (var i = 0; i < flat.length; i++) {
      if (flat[i].ep_num === ep) {
        return { video_url: flat[i].url, headers: HEADERS };
      }
    }
    throw new Error('该集播放地址已变化，请重新进入详情');
  }
};
