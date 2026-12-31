#!/usr/bin/env python3
"""AI 制作源脚本（python3 标准库，clean-room 自有代码）。

制作源不放 App 端（2026-12-27 用户纠正）：用户给站点，AI 探测接口、
按模板写规则，本脚本负责探测/生成/校验/打包/更新索引；产物放到独立
源仓库托管，App 只订阅其 index.json 导入与更新（主 App 公开仓库不入库
真实源包）。规范见 sources/README.md 与 docs/source-lessons.md。

用法：
  # 1) 制作：探测 MacCMS 接口 -> 写模板目录 -> 打包 -> 更新索引
  python3 scripts/make-source.py --name 示例影视 \\
      --api https://api.example.com/api.php/provide/vod/ \\
      --template film --version 1.0.0 \\
      --update-base https://raw.githubusercontent.com/<owner>/<source-repo>/main/packages/ \\
      --slug example-film --self-test
  #    （make 子命令可省略；--template short-drama 为短剧模板：
  #      只保留命中短剧关键词的分类，名称确保含「短剧」）

  # 2) 打包：从模板目录 templates/<模板名>/{manifest.json,source.js}
  #    校验后打包到 packages/<id>.json 并更新 index.json
  python3 scripts/make-source.py pack --template-dir templates/example-film --self-test

  # 3) 校验（preflight）：包结构 + JS 语法 + 接口四步
  #    （home / category / search / detail+play 直链）
  python3 scripts/make-source.py check --package packages/<id>.json
  python3 scripts/make-source.py check --template-dir templates/example-film
  python3 scripts/make-source.py check --package packages/<id>.json --no-network

与 App 转换器（MacCMSPluginConverter.swift）同口径：插件 id 种子、
子分类过滤（跳过按 t 查询为空的父分类）、短剧关键词、版本号与
https 更新地址校验、媒体域名精确白名单（最多 32、无通配）、
多线路平铺集号 line*100000+ep+1、探测实测可拉清单的线路优先。
"""
import argparse
import hashlib
import json
import re
import shutil
import subprocess
import sys
import tempfile
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
MAX_MEDIA_ORIGINS = 32
MAX_CHANNELS = 200
EPISODE_STRIDE = 100000
SHORT_DRAMA_KEYWORDS = ["微短剧", "短剧", "竖屏剧", "竖屏", "漫剧",
                        "动态漫", "短视频剧"]
UA = ("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) "
      "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 "
      "Mobile/15E148 Safari/604.1")


class MakeError(Exception):
    pass


# ---------------------------------------------------------------- 基础工具

def fetch_bytes(url, timeout=12):
    req = urllib.request.Request(url, headers={
        "User-Agent": UA, "Accept": "application/json,text/plain,*/*",
        "Accept-Encoding": "identity"})
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return resp.read()


def fetch_json(url, timeout=12):
    data = fetch_bytes(url, timeout)
    try:
        root = json.loads(data.decode("utf-8", "replace"))
    except json.JSONDecodeError as exc:
        raise MakeError(f"响应不是标准 JSON：{url.split('?')[0]}") from exc
    if isinstance(root, list):
        return {"list": root}
    if isinstance(root, dict):
        return root
    raise MakeError("响应结构不符合标准形态")


def build_url(api, params):
    parts = urllib.parse.urlsplit(api)
    query = dict(urllib.parse.parse_qsl(parts.query))
    query.update({k: str(v) for k, v in params.items()})
    return urllib.parse.urlunsplit(parts._replace(
        query=urllib.parse.urlencode(query)))


def origin_of(url):
    if not url:
        return None
    parts = urllib.parse.urlsplit(str(url).strip())
    if parts.scheme.lower() not in ("http", "https") or not parts.hostname:
        return None
    origin = f"{parts.scheme.lower()}://{parts.hostname.lower()}"
    if parts.port:
        origin += f":{parts.port}"
    return origin


def validated_version(raw):
    version = (raw or "").strip()
    if not version or len(version) > 32 or not re.fullmatch(
            r"[A-Za-z0-9][A-Za-z0-9._+\-]*", version):
        raise MakeError("版本号不合法：请用如 1.0.0 的形式（字母、数字、点、横线）")
    return version


def validated_update_base(raw):
    text = (raw or "").strip()
    if not text:
        return None
    parts = urllib.parse.urlsplit(text)
    if parts.scheme.lower() != "https" or not parts.hostname \
            or parts.username or parts.password:
        raise MakeError("更新地址基址必须是 https 且无账号密码")
    return text if text.endswith("/") else text + "/"


def plugin_id(api, kind="cms-json"):
    seed = api.strip() if kind == "cms-json" else kind + "|" + api.strip()
    digest = hashlib.sha256(seed.encode()).hexdigest()
    return "local.converted." + digest[:16]


def is_short_drama_category(name):
    return any(k in name for k in SHORT_DRAMA_KEYWORDS)


def ensure_short_drama_name(name):
    trimmed = name.strip()
    if "短剧" in trimmed:
        return trimmed
    return "短剧" if not trimmed else trimmed + "短剧"


def display_name(name, api, short_drama):
    base = name.strip() or (urllib.parse.urlsplit(api).hostname or "转换源")
    if base.endswith("（插件源）"):
        base = base[:-5]
    if short_drama:
        base = ensure_short_drama_name(base)
    return base + "（插件源）"


def candidate_apis(api):
    text = api.strip()
    parts = urllib.parse.urlsplit(text)
    if parts.scheme.lower() not in ("http", "https") or not parts.hostname:
        raise MakeError("请输入 http(s) 接口地址")
    if parts.path in ("", "/"):
        return [urllib.parse.urlunsplit(parts._replace(path="/" + suffix))
                for suffix in ("api.php/provide/vod/",
                               "api.php/provide/vod",
                               "api.php/provide/vod/at/json/")]
    return [text]


# ---------------------------------------------------------------- 接口解析

def parse_categories(root):
    raw = root.get("class") or root.get("types") or []
    categories = []
    for entry in raw:
        if not isinstance(entry, dict):
            continue
        cid = entry.get("type_id", entry.get("id"))
        name = entry.get("type_name", entry.get("name"))
        if cid is None or not str(name or "").strip():
            continue
        categories.append({"id": str(cid), "name": str(name).strip(),
                           "pid": str(entry.get("type_pid", "0")).strip()})
    return categories


def leaf_categories(categories):
    """子分类过滤：type_pid 指向的即父分类（按 t 查询常为空）。"""
    parent_ids = {c["pid"] for c in categories if c["pid"] not in ("", "0")}
    if not parent_ids:
        return categories, 0
    leaf = [c for c in categories if c["id"] not in parent_ids]
    if not leaf:
        return categories, 0
    return leaf, len(categories) - len(leaf)


def list_of(root):
    for key in ("list", "data"):
        if isinstance(root.get(key), list):
            return root[key]
    return []


def numeric_items(root):
    items = []
    for entry in list_of(root):
        if not isinstance(entry, dict):
            continue
        try:
            vid = int(str(entry.get("vod_id", "")).strip())
        except ValueError:
            continue
        title = str(entry.get("vod_name") or "").strip()
        if vid > 0 and title:
            items.append({"id": vid, "title": title,
                          "poster": str(entry.get("vod_pic") or "").strip()})
    return items


def poster_origin(poster, origins):
    text = poster.strip()
    if text.startswith("//"):
        text = "https:" + text
    origin = origin_of(text)
    if origin:
        origins.add(origin)


def collect_play_origins(root, origins):
    """从一页条目的 vod_play_url 采集播放域名。

    2026-12-27 复测：只采首个详情样本会漏掉同站其他 CDN 首标签
    （如不同分类走 vod/vip/super），App 媒体策略按 mediaOrigins 精确
    origin + 首标签轮换通道校验，漏采的标题在用户网络也播不了。
    分类/搜索 ac=detail 的整页条目已带 vod_play_url，零额外请求。
    """
    for entry in list_of(root):
        if not isinstance(entry, dict):
            continue
        for line in parse_lines(entry):
            for episode in line["episodes"]:
                origin = origin_of(episode["url"])
                if origin:
                    origins.add(origin)


def playable_url(hint):
    text = str(hint or "").strip()
    if "$" in text:
        tail = text.rsplit("$", 1)[1].strip()
        if tail.startswith(("http://", "https://")):
            return tail
    return text


def parse_lines(detail):
    names = str(detail.get("vod_play_from") or "").split("$$$")
    groups = str(detail.get("vod_play_url") or "").split("$$$")
    lines = []
    for index, group in enumerate(groups):
        name = (names[index].strip() if index < len(names) else "") \
            or f"线路{index + 1}"
        episodes = []
        for part in group.split("#"):
            segment = part.strip()
            if not segment:
                continue
            title, hint = "", segment
            if "$" in segment:
                title, hint = (s.strip() for s in segment.split("$", 1))
            url = playable_url(hint)
            if not url.startswith(("http://", "https://")):
                continue
            episodes.append({"title": title or f"第{len(episodes) + 1}集",
                             "url": url})
        if episodes:
            lines.append({"name": name, "episodes": episodes})
    return lines


def fetch_head(url, timeout=8, limit=65536):
    """拉取响应头段（Range 优先，服务器忽略时只读 limit 字节）。"""
    req = urllib.request.Request(url, headers={
        "User-Agent": UA, "Accept": "*/*", "Accept-Encoding": "identity",
        "Range": f"bytes=0-{limit - 1}"})
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return resp.status, resp.read(limit)


def playlist_entries(body):
    return [line.strip() for line in body.decode("utf-8", "replace")
            .splitlines() if line.strip() and not line.startswith("#")]


def verify_play(url, timeout=8):
    """起播验证：m3u8 清单 -> （嵌套清单）-> 首分片可达才算通。

    返回 dict：ok/stage/status/host/segment_host/segment_bytes/
    segment_origins。失败带 HTTP 状态码（如地区限制 403），
    不把「清单拉到」冒充「能出画」。
    """
    info = {"ok": False, "stage": "playlist",
            "host": urllib.parse.urlsplit(url).hostname,
            "segment_origins": set()}
    try:
        status, body = fetch_head(url, timeout=timeout, limit=262144)
    except urllib.error.HTTPError as exc:
        info["status"] = exc.code
        return info
    except Exception as exc:
        info["status"] = type(exc).__name__
        return info
    info["status"] = status
    if ".m3u8" not in url.lower():
        info["ok"] = status in (200, 206) and len(body) > 0
        info["stage"] = "direct"
        info["segment_bytes"] = len(body)
        return info
    if b"#EXTM3U" not in body:
        info["stage"] = "not-playlist"
        return info
    current, entries = url, playlist_entries(body)
    for depth in range(3):
        if not entries:
            info["stage"] = "empty-playlist"
            return info
        nxt = urllib.parse.urljoin(current, entries[0])
        origin = origin_of(nxt)
        if origin:
            info["segment_origins"].add(origin)
        try:
            seg_status, seg_body = fetch_head(nxt, timeout=timeout)
        except urllib.error.HTTPError as exc:
            info["stage"] = "segment"
            info["status"] = exc.code
            info["segment_host"] = urllib.parse.urlsplit(nxt).hostname
            return info
        except Exception as exc:
            info["stage"] = "segment"
            info["status"] = type(exc).__name__
            info["segment_host"] = urllib.parse.urlsplit(nxt).hostname
            return info
        if b"#EXTM3U" in seg_body:
            current, entries = nxt, playlist_entries(seg_body)
            continue
        info["ok"] = seg_status in (200, 206) and len(seg_body) > 1024
        info["stage"] = "segment"
        info["status"] = seg_status
        info["segment_host"] = urllib.parse.urlsplit(nxt).hostname
        info["segment_bytes"] = len(seg_body)
        info["ts_sync"] = seg_body[:1] == b"\x47"
        return info
    info["stage"] = "too-deep"
    return info


# ---------------------------------------------------------------- 探测

def probe(api, short_drama, timeout=12):
    """home/category/search/detail 四步探测，与 App 转换器同口径。"""
    warnings = []
    home = fetch_json(build_url(api, {"ac": "list"}), timeout)
    if not isinstance(home.get("class") or home.get("types"), list):
        raise MakeError("首页响应缺分类结构")
    if not isinstance(home.get("list") or home.get("data"), list):
        raise MakeError("首页响应缺列表结构")
    categories = parse_categories(home)
    home_items = numeric_items(home)
    if not categories:
        raise MakeError("首页没有可用分类")
    if not home_items:
        raise MakeError("首页没有可用条目（数字 id + 标题）")
    media_origins = set()
    for item in home_items:
        poster_origin(item["poster"], media_origins)

    leaf, parent_count = leaf_categories(categories)
    if parent_count:
        warnings.append(f"已跳过 {parent_count} 个父分类（条目挂在其子分类下，子分类已保留）。")

    probe_categories = sorted(
        leaf, key=lambda c: 0 if is_short_drama_category(c["name"]) else 1) \
        if short_drama else leaf
    category_action, category_items = None, []
    for category in probe_categories[:6]:
        for action in ("detail", "list"):
            try:
                root = fetch_json(build_url(
                    api, {"ac": action, "t": category["id"], "pg": 1}), timeout)
            except Exception:
                continue
            items = numeric_items(root)
            if items:
                category_action, category_items = action, items
                collect_play_origins(root, media_origins)
                break
        if category_action:
            break
    if not category_action:
        raise MakeError("分类接口没有返回条目，无法确认列表结构")
    for item in category_items:
        poster_origin(item["poster"], media_origins)

    sample_title = (category_items or home_items)[0]["title"]
    keywords = [sample_title]
    if len(sample_title) > 2:
        keywords.append(sample_title[:2])
    search_confirmed = search_has_results = False
    search_count = 0
    for keyword in keywords:
        try:
            root = fetch_json(build_url(
                api, {"ac": "detail", "wd": keyword, "pg": 1}), timeout)
        except Exception:
            continue
        if not isinstance(root.get("list") or root.get("data"), list):
            continue
        search_confirmed = True
        items = numeric_items(root)
        if items:
            search_has_results, search_count = True, len(items)
            for item in items:
                poster_origin(item["poster"], media_origins)
            collect_play_origins(root, media_origins)
            break
    if not search_confirmed:
        raise MakeError("搜索接口结构不符合标准形态")
    if not search_has_results:
        warnings.append("搜索接口结构已确认，但探测关键词无结果；装好后请实际搜一次确认。")

    sample = (category_items or home_items)[0]
    detail_root = fetch_json(build_url(
        api, {"ac": "detail", "ids": sample["id"]}), timeout)
    detail_list = [d for d in list_of(detail_root) if isinstance(d, dict)]
    if not detail_list and detail_root.get("vod_id") is not None:
        detail_list = [detail_root]
    if not detail_list:
        raise MakeError("详情接口没有返回条目")
    detail = detail_list[0]
    lines = parse_lines(detail)
    playable = [ep for line in lines for ep in line["episodes"]]
    if not playable:
        raise MakeError("详情分集不是 http(s) 直链（可能需要网页解析），插件源无法直接播放")
    poster_origin(str(detail.get("vod_pic") or ""), media_origins)
    for episode in playable:
        origin = origin_of(episode["url"])
        if origin:
            media_origins.add(origin)
    channels = leaf
    if len(channels) > MAX_CHANNELS:
        channels = channels[:MAX_CHANNELS]
        warnings.append(f"分类较多，插件包只写入前 {MAX_CHANNELS} 个分类。")
    if short_drama:
        kept = [c for c in channels if is_short_drama_category(c["name"])]
        if kept:
            warnings.append(f"短剧模板：已只保留命中短剧关键词的 {len(kept)} 个分类。")
            channels = kept
        else:
            warnings.append(f"短剧模板：分类里没有命中短剧关键词，已保留全部 "
                            f"{len(channels)} 个分类，请确认该接口确为短剧内容。")
    if len(lines) > 1:
        warnings.append("详情有多条线路；插件源会按「线路名 · 集名」平铺选集。")

    # 跨分类抽样采集媒体域名：不同分类常走不同 CDN 首标签
    # （如电影 setup/vod、剧集 super/vip），只采首分类一页
    # 会漏标签，漏采标题被 App 媒体策略拒绝。均匀抽最多 8 个
    # 货架分类各拉一页 detail（失败忽略，不拖垮制源）。
    if len(channels) > 1:
        step = max(1, len(channels) // 8)
        sampled = channels[::step][:8]
        for category in sampled:
            try:
                root = fetch_json(build_url(
                    api, {"ac": "detail", "t": category["id"], "pg": 1}),
                    timeout)
            except Exception:
                continue
            collect_play_origins(root, media_origins)
            for item in numeric_items(root):
                poster_origin(item["poster"], media_origins)

    # 线路实测：首集清单+分片都可达的线路优先平铺；分片域名一并
    # 声明（清单与分片常不同首标签，如 play.*/bf.*）。
    preferred = []
    for line in lines:
        episode = next((ep for ep in line["episodes"]
                        if ".m3u8" in ep["url"].lower()), None)
        if not episode:
            continue
        result = verify_play(episode["url"], timeout=min(timeout, 8))
        media_origins.update(result["segment_origins"])
        if result["ok"]:
            preferred.append(line["name"])
    media_origins.discard(origin_of(api))
    sorted_origins = sorted(media_origins)
    if len(sorted_origins) > MAX_MEDIA_ORIGINS:
        sorted_origins = sorted_origins[:MAX_MEDIA_ORIGINS]
        warnings.append(f"探测到的媒体域名较多，插件包只声明前 {MAX_MEDIA_ORIGINS} 个精确域名。")

    return {
        "categories": channels, "category_action": category_action,
        "media_origins": sorted_origins, "preferred_lines": preferred,
        "warnings": warnings,
        "counts": {"home": len(home_items), "category": len(category_items),
                   "search": search_count, "detail_episodes": len(playable),
                   "channels": len(channels)},
        "sample": sample,
    }


# ---------------------------------------------------------------- JS 模板
# 与 App 转换器同口径的自有模板：只调宿主 host.fetch，origin 精确声明。

JS_TEMPLATE = r"""'use strict';
var API = __API_JSON__;
var HEADERS = __HEADERS_JSON__;
var CATEGORY_ACTION = __CATEGORY_ACTION_JSON__;
var LINE_ORDER = __LINE_ORDER_JSON__;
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
  var tags = [remarks, str(dict.vod_year), str(dict.vod_area),
              str(dict.type_name)].filter(function (p) { return p; });
  var total = 0;
  var matched = remarks.match(/(\d+)\s*集/);
  if (matched) total = parseInt(matched[1], 10) || 0;
  return {
    id: id,
    title: title,
    cover: poster(dict.vod_pic),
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
"""


def plugin_code(api, category_action, preferred_lines):
    return (JS_TEMPLATE
            .replace("__API_JSON__", json.dumps(api, ensure_ascii=False))
            .replace("__HEADERS_JSON__", "{}")
            .replace("__CATEGORY_ACTION_JSON__",
                     json.dumps(category_action))
            .replace("__LINE_ORDER_JSON__",
                     json.dumps(preferred_lines, ensure_ascii=False)))


def build_manifest(name, api, template, version, update_base, probed):
    short_drama = template == "short-drama"
    kind = "short-drama" if short_drama else "cms-json"
    pid = plugin_id(api, kind)
    network = {"origins": [origin_of(api)],
               "mediaOrigins": probed["media_origins"]}
    manifest = {
        "id": pid,
        "name": display_name(name, api, short_drama),
        "version": version,
        "author": "AI制作",
        "description": ("由 AI 按短剧模板制作：只保留短剧分类，接口直链播放。"
                        if short_drama else
                        "由 AI 按影视模板制作：分类、搜索、详情直链播放。"),
        "network": network,
        "capabilities": {"home": True, "category": True, "search": True,
                         "detail": True, "playback": True},
        "catalog": {"channels": [{"id": c["id"], "label": c["name"]}
                                 for c in probed["categories"]]},
        "converted": {"kind": kind,
                      "categoryAction": probed["category_action"]},
    }
    if update_base:
        update_url = update_base + pid + ".json"
        network["releaseOrigins"] = [origin_of(update_url)]
        manifest["update"] = {"url": update_url}
    return manifest


# ---------------------------------------------------------------- preflight

def check_package(package, network=True, timeout=12):
    """返回 (errors, warnings, counts)。结构/origin/能力/JS/接口四步。"""
    errors, warnings, counts = [], [], {}
    if not isinstance(package, dict) or package.get("schemaVersion") != 1:
        errors.append("schemaVersion 必须为 1")
        return errors, warnings, counts
    manifest = package.get("manifest")
    code = package.get("code")
    if not isinstance(manifest, dict):
        errors.append("缺 manifest 对象")
        return errors, warnings, counts
    if not isinstance(code, str) or not code.strip():
        errors.append("缺 code")
        code = ""
    if len(code.encode()) > 2 * 1024 * 1024:
        errors.append("code 过大（>2MB）")
    pid = manifest.get("id") or ""
    if not re.fullmatch(r"[A-Za-z0-9._-]{3,80}", str(pid)):
        errors.append(f"manifest.id 不合法：{pid!r}")
    if not str(manifest.get("name") or "").strip():
        errors.append("manifest.name 为空")
    try:
        validated_version(str(manifest.get("version") or ""))
    except MakeError as exc:
        errors.append(str(exc))

    net = manifest.get("network") or {}
    for field in ("origins", "mediaOrigins", "releaseOrigins"):
        values = net.get(field) or []
        if not isinstance(values, list):
            errors.append(f"network.{field} 不是数组")
            continue
        for value in values:
            parts = urllib.parse.urlsplit(str(value))
            if "*" in str(value) or parts.scheme not in ("http", "https") \
                    or not parts.hostname or parts.path not in ("", "/") \
                    or parts.query:
                errors.append(f"network.{field} 不是精确 origin：{value}")
    if not net.get("origins"):
        errors.append("network.origins 为空（接口域名必须精确声明）")

    caps = manifest.get("capabilities") or {}
    for cap in ("home", "category", "search", "detail", "playback"):
        if caps.get(cap) is not True:
            errors.append(f"capabilities.{cap} 未声明 true")

    channels = ((manifest.get("catalog") or {}).get("channels") or [])
    if not channels:
        warnings.append("catalog.channels 为空（货架无分类）")
    seen = set()
    for channel in channels:
        if not isinstance(channel, dict) \
                or not str(channel.get("id") or "") \
                or not str(channel.get("label") or ""):
            errors.append(f"channel 缺 id/label：{channel!r}")
        elif channel["id"] in seen:
            errors.append(f"channel id 重复：{channel['id']}")
        else:
            seen.add(channel["id"])
    kind = (manifest.get("converted") or {}).get("kind") or ""
    if kind == "short-drama":
        bad = [c["label"] for c in channels
               if not is_short_drama_category(str(c.get("label") or ""))]
        if bad:
            warnings.append(f"短剧模板含非短剧分类：{bad}")
        if "短剧" not in str(manifest.get("name") or ""):
            errors.append("短剧模板名称必须含「短剧」")

    update = manifest.get("update") or {}
    if update.get("url"):
        url = str(update["url"])
        parts = urllib.parse.urlsplit(url)
        if parts.scheme != "https" or not parts.hostname \
                or parts.username or parts.password:
            errors.append("update.url 必须是 https 且无账号密码")
        release = net.get("releaseOrigins") or []
        if release and origin_of(url) not in release:
            errors.append("update.url 的 origin 不在 network.releaseOrigins 内")
        if not url.endswith(str(pid) + ".json"):
            warnings.append("update.url 文件名与包 id 不一致，确认分发路径无误")

    for method in ("home", "category", "search", "detail", "playback"):
        if not re.search(rf"\b{method}\s*:\s*function", code):
            errors.append(f"code 缺 {method} 方法")
    if "module.exports" not in code:
        errors.append("code 缺 module.exports")
    if re.search(r"(cookie|authorization|token)\s*[:=]\s*['\"][^'\"]{8,}",
                 code, re.IGNORECASE):
        errors.append("code 疑似含凭据（cookie/authorization/token），禁止入库")

    node = shutil.which("node")
    if node and code:
        with tempfile.NamedTemporaryFile(
                "w", suffix=".js", delete=False) as tmp:
            tmp.write(code)
            tmp_path = tmp.name
        try:
            result = subprocess.run([node, "--check", tmp_path],
                                    capture_output=True, text=True,
                                    timeout=30)
            if result.returncode != 0:
                errors.append("JS 语法错误：" +
                              (result.stderr.strip().splitlines() or ["?"])[-1])
        finally:
            Path(tmp_path).unlink(missing_ok=True)
    elif code:
        warnings.append("本机无 node，JS 语法未校验（只做了方法存在性检查）")

    if network and not errors:
        api_match = re.search(r"var API = (\".*?\");", code)
        if not api_match:
            errors.append("code 里找不到 var API，无法做接口四步自测")
        else:
            api = json.loads(api_match.group(1))
            if origin_of(api) not in (net.get("origins") or []):
                errors.append("API origin 未声明在 network.origins（沙箱会拒绝）")
            counts = interface_steps(api, channels, timeout, errors, warnings)
    return errors, warnings, counts


def interface_steps(api, channels, timeout, errors, warnings):
    """home / category / search / detail+play 四步，返回条目数。"""
    counts = {}
    try:
        home_items = numeric_items(fetch_json(
            build_url(api, {"ac": "list"}), timeout))
    except Exception as exc:
        errors.append(f"home 失败：{exc}")
        return counts
    counts["home"] = len(home_items)
    if not home_items:
        errors.append("home 无可用条目")
        return counts

    sample = home_items[0]
    if channels:
        channel = channels[0]
        category_items = []
        for action in ("detail", "list"):
            try:
                category_items = numeric_items(fetch_json(build_url(
                    api, {"ac": action, "t": channel["id"], "pg": 1}),
                    timeout))
            except Exception:
                continue
            if category_items:
                break
        counts["category"] = len(category_items)
        counts["category_label"] = channel.get("label")
        if category_items:
            sample = category_items[0]
        else:
            errors.append(f"category「{channel.get('label')}」无条目")

    search_items = []
    for keyword in [sample["title"], sample["title"][:2]]:
        try:
            search_items = numeric_items(fetch_json(build_url(
                api, {"ac": "detail", "wd": keyword, "pg": 1}), timeout))
        except Exception:
            continue
        if search_items:
            break
    counts["search"] = len(search_items)
    if not search_items:
        warnings.append("search 无结果（结构已通，关键词未命中或站点搜索关闭）")

    try:
        detail_root = fetch_json(build_url(
            api, {"ac": "detail", "ids": sample["id"]}), timeout)
        detail_list = [d for d in list_of(detail_root) if isinstance(d, dict)]
        lines = parse_lines(detail_list[0]) if detail_list else []
    except Exception as exc:
        errors.append(f"detail 失败：{exc}")
        return counts
    episodes = [ep for line in lines for ep in line["episodes"]]
    counts["detail_episodes"] = len(episodes)
    counts["detail_title"] = sample["title"]
    if not episodes:
        errors.append("detail 无可播放直链分集")
        return counts

    play_url = episodes[0]["url"]
    counts["play_host"] = urllib.parse.urlsplit(play_url).hostname
    result = verify_play(play_url, timeout=min(timeout, 10))
    counts["play_status"] = result["status"]
    if result.get("segment_host"):
        counts["play_segment_host"] = result["segment_host"]
        counts["play_segment_bytes"] = result.get("segment_bytes", 0)
    if result["ok"]:
        counts["play_ok"] = True
    else:
        warnings.append(
            f"play 首集未测通（{result['stage']} 状态={result['status']}，"
            "可能地区限制/需请求头），确认线路可用再分发")
    return counts


def report_check(label, errors, warnings, counts):
    print(f"== check {label} ==")
    if counts:
        print("条目数：" + "，".join(
            f"{k}={v}" for k, v in counts.items()))
    for warning in warnings:
        print(f"警告：{warning}")
    for error in errors:
        print(f"错误：{error}")
    print("结果：" + ("通过" if not errors else f"失败（{len(errors)} 个错误）"))
    return not errors


# ---------------------------------------------------------------- 打包/索引

def sources_dir(root):
    return Path(root) / "sources"


def write_package_and_index(root, manifest, code):
    package = {"schemaVersion": 1, "manifest": manifest, "code": code}
    packages = sources_dir(root) / "packages"
    packages.mkdir(parents=True, exist_ok=True)
    package_path = packages / (manifest["id"] + ".json")
    package_path.write_text(
        json.dumps(package, ensure_ascii=False, indent=2, sort_keys=True)
        + "\n", encoding="utf-8")

    index_path = sources_dir(root) / "index.json"
    if index_path.exists():
        index = json.loads(index_path.read_text(encoding="utf-8"))
    else:
        index = {"schemaVersion": 1, "name": "我的源仓库", "sources": []}
    index.setdefault("schemaVersion", 1)
    index.setdefault("name", "我的源仓库")
    kind = (manifest.get("converted") or {}).get("kind") or ""
    entry = {
        "id": manifest["id"],
        "name": manifest["name"],
        "version": manifest["version"],
        "kind": "short-drama" if kind == "short-drama" else "film",
        "description": manifest.get("description", ""),
        "packageUrl": f"packages/{manifest['id']}.json",
        "updateUrl": f"packages/{manifest['id']}.json",
    }
    entries = [e for e in index.get("sources", [])
               if e.get("id") != manifest["id"]]
    entries.append(entry)
    index["sources"] = entries
    index_path.write_text(
        json.dumps(index, ensure_ascii=False, indent=2) + "\n",
        encoding="utf-8")
    return package_path, index_path


def load_template_dir(template_dir):
    template_dir = Path(template_dir)
    manifest_path = template_dir / "manifest.json"
    code_path = template_dir / "source.js"
    if not manifest_path.exists() or not code_path.exists():
        raise MakeError(f"模板目录缺 manifest.json / source.js：{template_dir}")
    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    code = code_path.read_text(encoding="utf-8")
    return manifest, code


def apply_overrides(manifest, version, update_base):
    if version:
        manifest["version"] = validated_version(version)
    if update_base:
        base = validated_update_base(update_base)
        update_url = base + manifest["id"] + ".json"
        manifest.setdefault("network", {})["releaseOrigins"] = \
            [origin_of(update_url)]
        manifest["update"] = {"url": update_url}
    return manifest


# ---------------------------------------------------------------- 子命令

def cmd_make(args):
    version = validated_version(args.version)
    update_base = validated_update_base(args.update_base)
    short_drama = args.template == "short-drama"
    failures = []
    for api in candidate_apis(args.api):
        try:
            probed = probe(api, short_drama, timeout=args.timeout)
        except Exception as exc:
            failures.append(str(exc))
            continue
        manifest = build_manifest(args.name, api, args.template,
                                  version, update_base, probed)
        code = plugin_code(api, probed["category_action"],
                           probed["preferred_lines"])
        slug = args.slug or (
            (urllib.parse.urlsplit(api).hostname or "source")
            .split(".")[0] + ("-short-drama" if short_drama else "-film"))
        if not re.fullmatch(r"[A-Za-z0-9._-]+", slug):
            raise MakeError(f"--slug 不合法：{slug}")
        template_dir = sources_dir(args.root) / "templates" / slug
        template_dir.mkdir(parents=True, exist_ok=True)
        (template_dir / "manifest.json").write_text(
            json.dumps(manifest, ensure_ascii=False, indent=2) + "\n",
            encoding="utf-8")
        (template_dir / "source.js").write_text(code, encoding="utf-8")

        print(f"探测通过：{manifest['name']} id={manifest['id']} "
              f"version={version} template={args.template}")
        print("探测条目数：" + "，".join(
            f"{k}={v}" for k, v in probed["counts"].items()))
        for warning in probed["warnings"]:
            print(f"警告：{warning}")
        print(f"模板目录：{template_dir}")

        package = {"schemaVersion": 1, "manifest": manifest, "code": code}
        errors, warnings, counts = check_package(
            package, network=args.self_test, timeout=args.timeout)
        if not report_check(manifest["name"], errors, warnings, counts):
            raise MakeError("preflight 未通过，未打包（模板目录已保留供修正）")
        package_path, index_path = write_package_and_index(
            args.root, manifest, code)
        print(f"包文件：{package_path}")
        print(f"索引已更新：{index_path}")
        return 0
    raise MakeError("探测未通过：" + (failures[0] if failures else "未知原因"))


def cmd_pack(args):
    manifest, code = load_template_dir(args.template_dir)
    manifest = apply_overrides(manifest, args.version, args.update_base)
    if args.version or args.update_base:
        # 模板目录是源头：覆盖参数写回 manifest.json 再打包。
        Path(args.template_dir, "manifest.json").write_text(
            json.dumps(manifest, ensure_ascii=False, indent=2) + "\n",
            encoding="utf-8")
    package = {"schemaVersion": 1, "manifest": manifest, "code": code}
    errors, warnings, counts = check_package(
        package, network=args.self_test, timeout=args.timeout)
    if not report_check(str(args.template_dir), errors, warnings, counts):
        raise MakeError("preflight 未通过，未打包")
    package_path, index_path = write_package_and_index(
        args.root, manifest, code)
    print(f"包文件：{package_path}")
    print(f"索引已更新：{index_path}")
    return 0


def cmd_check(args):
    if args.package:
        package = json.loads(Path(args.package).read_text(encoding="utf-8"))
        label = str(args.package)
    else:
        manifest, code = load_template_dir(args.template_dir)
        package = {"schemaVersion": 1, "manifest": manifest, "code": code}
        label = str(args.template_dir)
    errors, warnings, counts = check_package(
        package, network=not args.no_network, timeout=args.timeout)
    return 0 if report_check(label, errors, warnings, counts) else 1


def main(argv=None):
    parser = argparse.ArgumentParser(
        description="AI 制作源：探测 -> 模板目录 -> preflight -> 打包 -> 索引")
    sub = parser.add_subparsers(dest="command")

    def common(p):
        p.add_argument("--root", default=str(ROOT),
                       help="仓库根目录（默认脚本所在仓库）")
        p.add_argument("--timeout", type=float, default=12,
                       help="单请求超时秒数（默认 12）")

    make = sub.add_parser("make", help="探测接口并制作源（默认子命令）")
    make.add_argument("--name", required=True, help="源名称")
    make.add_argument("--api", required=True, help="MacCMS 接口地址（或站点根地址）")
    make.add_argument("--template", choices=["film", "short-drama"],
                      default="film", help="模板（默认 film）")
    make.add_argument("--version", default="1.0.0", help="版本号（默认 1.0.0）")
    make.add_argument("--update-base", default="",
                      help="更新地址基址（https，包文件所在目录）")
    make.add_argument("--slug", default="",
                      help="模板目录名 sources/templates/<slug>（默认按域名生成）")
    make.add_argument("--self-test", action="store_true",
                      help="打包前跑接口四步自测（home/category/search/detail+play）")
    common(make)

    pack = sub.add_parser("pack", help="从模板目录校验并打包")
    pack.add_argument("--template-dir", required=True,
                      help="sources/templates/<模板名>")
    pack.add_argument("--version", default="", help="覆盖版本号（写回模板）")
    pack.add_argument("--update-base", default="",
                      help="覆盖更新地址基址 https（写回模板）")
    pack.add_argument("--self-test", action="store_true",
                      help="打包前跑接口四步自测")
    common(pack)

    check = sub.add_parser("check", help="preflight 校验（结构/JS/接口四步）")
    group = check.add_mutually_exclusive_group(required=True)
    group.add_argument("--package", help="sources/packages/<id>.json")
    group.add_argument("--template-dir", help="sources/templates/<模板名>")
    check.add_argument("--no-network", action="store_true",
                       help="只做结构/JS 校验，不跑接口四步")
    common(check)

    argv = list(sys.argv[1:] if argv is None else argv)
    if not argv or argv[0] not in ("make", "pack", "check", "-h", "--help"):
        argv = ["make"] + argv
    args = parser.parse_args(argv)
    handler = {"make": cmd_make, "pack": cmd_pack, "check": cmd_check}[
        args.command]
    try:
        return handler(args)
    except MakeError as exc:
        print(f"失败：{exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
