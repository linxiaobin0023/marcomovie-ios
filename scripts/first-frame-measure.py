#!/usr/bin/env python3
"""缤果TV 首帧干净同线实测（Mac 本地串行执行；VM 侧只做 plan/summarize 自测）。

口径（与 docs/首帧实测-2026-12-22.md 一致，脚本负责强制执行）：
- 同线 = 同一 source + item + line + 首集；探针轮（probe）只定身份、不计样本。
  任一轮身份漂移（首页排序变化/切源/线路表变化）该轮记 invalid，不并入统计，
  且整组结论标注「身份不干净」，不得宣称同线中位/p90。
- 主指标 tapToFirstFrameMs：验收驱动 beginPlay 时刻 -> firstFrame && playing
  （100ms 轮询，量化误差 <=100ms）。场景 A 无点播时刻，只能报
  enterToFirstFrameMs（detailStart -> 引擎首帧日志），与 B/C 分开统计、永不混池。
- 失败轮计入分母报成功率；中位/p90 只对成功轮计算并标注「成功轮条件分布」。
  成功轮 <5 或成功率 <80% 时结论=inconclusive，不做达标判定。
- p90 用 nearest-rank（ceil(0.9*n) 名次）；n=5 时 p90 即最大值附近，
  正式判定建议每场景 n>=10，n=5 只作探索。
- 目标判定（冷点播中位<=1500ms / p90<=5000ms）只对场景 A/B 的成功轮分布，
  且身份干净、n>=10、成功率>=80% 三条同时满足才输出 pass/fail，否则 inconclusive。

场景：
  A 冷点播近似：清持久解析缓存 + -MMDetailAutoPlay（详情加载完立即播）。
  B 详情停留>=3s：每轮清持久解析缓存，验收驱动固定 4s 预缓冲窗口后点播。
  C 解析缓存命中：不清缓存重复 B；日志无「持久解析缓存命中」则该轮 invalid。
  D 历史续播：进页自动小窗，enter->首帧（日志拼），与 A 同为 enter 口径但单列。
  E 夸克原画：同 B，但线路名须含「夸克」，否则 invalid（防测错线）。

用法：
  # VM/任意机：只看将要执行的命令，不碰 Mac/模拟器
  python3 scripts/first-frame-measure.py plan --scenario B --rounds 10 \
      --detail-index 0 --line 0
  # Mac 本地（IPA/模拟器版落地后、确认无构建在跑时串行执行）：
  python3 scripts/first-frame-measure.py run --scenario B --rounds 10 \
      --detail-index 0 --line 0 --expect-line 官方
  # 汇总已有样本（可多文件合并，但身份/场景不同会自动分池）
  python3 scripts/first-frame-measure.py summarize build/first-frame/*.jsonl

安全边界：run 只在 macOS 执行；发现 xcodebuild/ci-build 在跑直接退出（不排队抢 Mac）；
只删 Library/Caches/firstframe-play-cache-v1.json 一个缓存文件，
绝不清账号/源/历史；输出样本不含播放直链（日志只抽布尔信号）。
"""
import argparse
import json
import math
import os
import re
import subprocess
import sys
import time
from datetime import datetime

BUNDLE_ID = "app.marcomovie.ios"
CACHE_REL = "Library/Caches/firstframe-play-cache-v1.json"
LOCK_DIR = "/tmp/marcomovie-first-frame.lock"
TARGET_MEDIAN_MS = 1500
TARGET_P90_MS = 5000
MIN_ROUNDS_FOR_VERDICT = 10
MIN_SUCCESS_FOR_STATS = 5
MIN_SUCCESS_RATE = 0.8

SCENARIOS = {
    "A": {"clear_cache": True, "autoplay": True, "metric": "enterToFirstFrameMs"},
    "B": {"clear_cache": True, "autoplay": False, "metric": "tapToFirstFrameMs"},
    "C": {"clear_cache": False, "autoplay": False, "metric": "tapToFirstFrameMs"},
    "D": {"clear_cache": False, "autoplay": False, "metric": "enterToFirstFrameMs"},
    "E": {"clear_cache": True, "autoplay": False, "metric": "tapToFirstFrameMs"},
}

# 日志布尔信号：只记是否出现，绝不抄日志原文（内含播放直链）。
LOG_SIGNALS = {
    "persistentCacheHit": "持久解析缓存命中",
    "preloadHit": "秒播命中预加载",
    "waitedPreload": "等预解析完成",
    "raceAlternate": "竞速备选线",
    "prebufferEngine": "预缓冲小窗引擎",
    "historyFastPath": "历史快路完成",
}
FIRST_FRAME_LOG_RE = re.compile(
    r"^\[(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}\.\d{3})\] \[PLAYER\] .*首帧"
)


def percentile_nearest_rank(sorted_vals, q):
    if not sorted_vals:
        return None
    rank = max(1, math.ceil(q * len(sorted_vals)))
    return sorted_vals[min(rank, len(sorted_vals)) - 1]


def median(sorted_vals):
    n = len(sorted_vals)
    if n == 0:
        return None
    mid = n // 2
    if n % 2:
        return sorted_vals[mid]
    return (sorted_vals[mid - 1] + sorted_vals[mid]) / 2


def summarize_samples(samples):
    """按 (scenario, source, item, line, metric) 分池，返回结构化汇总。"""
    pools = {}
    for s in samples:
        if s.get("probe"):
            continue
        key = (s.get("scenario"), s.get("source"), s.get("item"),
               s.get("line"), s.get("metric"))
        pools.setdefault(key, []).append(s)
    out = []
    for key in sorted(pools, key=lambda k: tuple(str(x) for x in k)):
        rows = pools[key]
        scenario = key[0]
        valid = [r for r in rows if r.get("status") in ("ok", "fail")]
        invalid = [r for r in rows if r.get("status") == "invalid"]
        ok_vals = sorted(r["valueMs"] for r in valid
                         if r.get("status") == "ok" and r.get("valueMs") is not None)
        n_valid, n_ok = len(valid), len(ok_vals)
        rate = (n_ok / n_valid) if n_valid else None
        med = median(ok_vals)
        p90 = percentile_nearest_rank(ok_vals, 0.9)
        verdict = "inconclusive"
        reasons = []
        if invalid:
            reasons.append(f"invalid轮={len(invalid)}（身份漂移/分类不符）")
        if n_valid < MIN_ROUNDS_FOR_VERDICT:
            reasons.append(f"有效轮{n_valid}<{MIN_ROUNDS_FOR_VERDICT}")
        if rate is None or rate < MIN_SUCCESS_RATE:
            reasons.append(f"成功率{rate if rate is None else round(rate, 3)}<{MIN_SUCCESS_RATE}")
        if scenario not in ("A", "B"):
            reasons.append("该场景不做冷点播目标判定")
        if not reasons and med is not None and p90 is not None:
            verdict = ("pass" if med <= TARGET_MEDIAN_MS and p90 <= TARGET_P90_MS
                       else "fail")
        out.append({
            "scenario": scenario, "source": key[1], "item": key[2],
            "line": key[3], "metric": key[4],
            "rounds": len(rows), "validRounds": n_valid,
            "invalidRounds": len(invalid), "okRounds": n_ok,
            "successRate": rate,
            "medianMs": med if n_ok >= MIN_SUCCESS_FOR_STATS else None,
            "p90Ms": p90 if n_ok >= MIN_SUCCESS_FOR_STATS else None,
            "minMs": ok_vals[0] if ok_vals else None,
            "maxMs": ok_vals[-1] if ok_vals else None,
            "valuesMs": ok_vals,
            "failReasons": [r.get("reason") for r in valid if r.get("status") == "fail"],
            "verdict": verdict, "verdictReasons": reasons,
        })
    return out


def print_summary(pools):
    if not pools:
        print("无样本（probe 轮不计入统计）")
        return
    for p in pools:
        print(f"[{p['scenario']}] {p['source']} / {p['item']} / {p['line']} "
              f"({p['metric']})")
        print(f"  轮次={p['rounds']} 有效={p['validRounds']} "
              f"成功={p['okRounds']} invalid={p['invalidRounds']} "
              f"成功率={p['successRate']}")
        print(f"  原始成功值ms={p['valuesMs']}")
        print(f"  中位={p['medianMs']} p90={p['p90Ms']} "
              f"min={p['minMs']} max={p['maxMs']}")
        if p["failReasons"]:
            print(f"  失败原因={p['failReasons']}")
        print(f"  判定={p['verdict']}"
              + (f"（{'; '.join(p['verdictReasons'])}）" if p["verdictReasons"] else ""))


def launch_args(args):
    out = ["-MMScreenshot", "detail", "-MMAcceptance", "detail",
           "-MMDetailLine", str(args.line)]
    if args.detail_category:
        out += ["-MMDetailCategory", args.detail_category]
    if args.detail_index is not None:
        out += ["-MMDetailIndex", str(args.detail_index)]
    if SCENARIOS[args.scenario]["autoplay"]:
        out += ["-MMDetailAutoPlay"]
    return out


def cmd_plan(args):
    cfg = SCENARIOS[args.scenario]
    print(f"场景 {args.scenario}：指标={cfg['metric']} "
          f"清持久解析缓存={cfg['clear_cache']} autoplay={cfg['autoplay']}")
    print(f"轮次：1 探针（不计样本）+ {args.rounds} 正式轮，串行，轮间 terminate")
    print("每轮命令序列（Mac 本地）：")
    print(f"  xcrun simctl terminate <udid> {BUNDLE_ID}   # 容忍未运行")
    if cfg["clear_cache"]:
        print(f"  rm -f <data容器>/{CACHE_REL}   # 只删这一个缓存文件")
    print("  记录 acceptance.jsonl / marcomovie.log 当前字节偏移")
    print(f"  xcrun simctl launch <udid> {BUNDLE_ID} "
          + " ".join(launch_args(args)))
    print(f"  轮询 acceptance.jsonl 新增事件至 inlinePlay/detailFail/detailNote"
          f"（超时 {args.timeout}s）")
    print(f"  xcrun simctl terminate <udid> {BUNDLE_ID}")
    print("  抽事件+日志布尔信号（不抄直链）追加样本 JSONL；身份与探针不一致记 invalid")
    print(f"判定门槛：有效轮>={MIN_ROUNDS_FOR_VERDICT}、成功率>={MIN_SUCCESS_RATE}、"
          f"无 invalid，中位<={TARGET_MEDIAN_MS}ms 且 p90<={TARGET_P90_MS}ms 才 pass")
    return 0


def sh(cmd, check=False):
    return subprocess.run(cmd, capture_output=True, text=True, check=check)


def pick_udid(explicit):
    if explicit:
        return explicit
    out = sh(["xcrun", "simctl", "list", "devices", "available"]).stdout
    booted = [ln for ln in out.splitlines()
              if "iPhone" in ln and "(Booted)" in ln and "MM-" not in ln]
    for ln in booted:
        m = re.search(r"\(([0-9A-F-]{36})\)", ln)
        if m:
            return m.group(1)
    raise SystemExit("无 Booted iPhone 模拟器；先 sim-preview 装好最新版再测，或 --udid 指定")


def read_slice(path, offset):
    if not os.path.exists(path):
        return "", offset
    size = os.path.getsize(path)
    if size < offset:  # 日志轮转/截断：从头读并由调用方标注
        offset = 0
    with open(path, "rb") as f:
        f.seek(offset)
        data = f.read()
    return data.decode("utf-8", "replace"), size


def parse_events(text):
    events = []
    for ln in text.splitlines():
        ln = ln.strip()
        if not ln:
            continue
        try:
            events.append(json.loads(ln))
        except json.JSONDecodeError:
            continue
    return events


def enter_to_first_frame_ms(events, log_text):
    start = next((e for e in events if e.get("event") == "detailStart"), None)
    if not start:
        return None
    start_ts = float(start["ts"])
    for ln in log_text.splitlines():
        m = FIRST_FRAME_LOG_RE.match(ln)
        if m:
            dt = datetime.strptime(m.group(1), "%Y-%m-%d %H:%M:%S.%f")
            delta = dt.timestamp() - start_ts
            if delta >= 0:
                return int(delta * 1000)
    return None


def run_round(args, udid, container, probe_identity):
    cfg = SCENARIOS[args.scenario]
    docs = os.path.join(container, "Documents")
    acc_path = os.path.join(docs, "acceptance.jsonl")
    log_path = os.path.join(docs, "marcomovie.log")
    sh(["xcrun", "simctl", "terminate", udid, BUNDLE_ID])
    time.sleep(1)
    if cfg["clear_cache"]:
        cache = os.path.join(container, CACHE_REL)
        if os.path.exists(cache):
            os.remove(cache)
    _, acc_off = read_slice(acc_path, 0)
    _, log_off = read_slice(log_path, 0)
    launched = sh(["xcrun", "simctl", "launch", udid, BUNDLE_ID] + launch_args(args))
    if launched.returncode != 0:
        return {"status": "fail", "reason": f"launch失败: {launched.stderr.strip()[:200]}"}
    deadline = time.time() + args.timeout
    events = []
    terminal = None
    while time.time() < deadline:
        text, _ = read_slice(acc_path, acc_off)
        events = parse_events(text)
        names = [e.get("event") for e in events]
        if "inlinePlay" in names:
            terminal = "inlinePlay"
            break
        if "detailFail" in names:
            terminal = "detailFail"
            break
        if "detailNote" in names and args.scenario in ("A", "D"):
            # 历史/自动小窗：再等引擎首帧日志出现或超时
            log_text, _ = read_slice(log_path, log_off)
            if enter_to_first_frame_ms(events, log_text) is not None:
                terminal = "detailNote"
                break
        time.sleep(0.5)
    sh(["xcrun", "simctl", "terminate", udid, BUNDLE_ID])
    time.sleep(1)  # 等日志刷盘（AppLogger 批量写）
    acc_text, _ = read_slice(acc_path, acc_off)
    events = parse_events(acc_text)
    log_text, _ = read_slice(log_path, log_off)
    by_name = {}
    for e in events:
        by_name.setdefault(e.get("event"), e)
    start = by_name.get("detailStart", {})
    loaded = by_name.get("detailLoaded", {})
    identity = {"source": start.get("source"), "item": start.get("item"),
                "line": loaded.get("line0")}
    sample = {"scenario": args.scenario, "metric": cfg["metric"], **identity,
              "signals": {k: (v in log_text) for k, v in LOG_SIGNALS.items()},
              "ts": datetime.now().isoformat(timespec="seconds")}
    # 身份校验：探针定身份，漂移即 invalid；expect-* 是额外硬门
    if probe_identity and identity != probe_identity:
        return {**sample, "status": "invalid",
                "reason": f"身份漂移 {identity} != 探针 {probe_identity}"}
    for field, expect in (("source", args.expect_source),
                          ("item", args.expect_item),
                          ("line", args.expect_line)):
        if expect and expect not in str(identity.get(field) or ""):
            return {**sample, "status": "invalid",
                    "reason": f"{field}={identity.get(field)} 不含期望 {expect}"}
    if args.scenario == "E" and "夸克" not in str(identity.get("line") or ""):
        return {**sample, "status": "invalid", "reason": "E场景线路非夸克"}
    if args.scenario == "C" and not sample["signals"]["persistentCacheHit"]:
        return {**sample, "status": "invalid", "reason": "C场景无持久解析缓存命中信号"}
    if terminal is None:
        return {**sample, "status": "fail", "reason": f"{args.timeout}s内无终局事件"}
    if terminal == "detailFail":
        return {**sample, "status": "fail",
                "reason": by_name.get("detailFail", {}).get("reason", "detailFail")}
    if cfg["metric"] == "tapToFirstFrameMs":
        play = by_name.get("inlinePlay", {})
        value = int(play.get("tapToFirstFrameMs", -1))
        sample.update({"engine": play.get("kind"),
                       "tapToInlineMs": int(play.get("tapToInlineMs", -1)),
                       "videoSize": play.get("videoSize")})
        if value < 0:
            return {**sample, "status": "fail",
                    "reason": play.get("error") or "首帧超时"}
        return {**sample, "status": "ok", "valueMs": value}
    value = enter_to_first_frame_ms(events, log_text)
    if value is None:
        return {**sample, "status": "fail", "reason": "无引擎首帧日志可拼 enter 口径"}
    return {**sample, "status": "ok", "valueMs": value}


def cmd_run(args):
    if sys.platform != "darwin":
        raise SystemExit("run 只在 Mac 本地执行（不抢 Mac：等 IPA/模拟器版落地后串行跑）；"
                         "VM 侧请用 plan/summarize")
    busy = sh(["pgrep", "-f", "xcodebuild|scripts/ci-build.sh"]).stdout.strip()
    if busy:
        raise SystemExit("Mac 上有构建/自测在跑，退出不抢占；等其结束再跑")
    try:
        os.mkdir(LOCK_DIR)
    except FileExistsError:
        raise SystemExit(f"已有首帧测量在跑（{LOCK_DIR}），串行纪律下退出")
    try:
        udid = pick_udid(args.udid)
        container = sh(["xcrun", "simctl", "get_app_container", udid,
                        BUNDLE_ID, "data"], check=True).stdout.strip()
        os.makedirs(os.path.dirname(args.out) or ".", exist_ok=True)
        samples = []
        probe = run_round(args, udid, container, None)
        probe["probe"] = True
        samples.append(probe)
        print(f"探针: {json.dumps(probe, ensure_ascii=False)}")
        if probe.get("status") == "invalid" or not probe.get("line"):
            raise SystemExit("探针身份不完整/不符期望，停下先确认当前源/选片/线路")
        identity = {k: probe.get(k) for k in ("source", "item", "line")}
        for i in range(1, args.rounds + 1):
            s = run_round(args, udid, container, identity)
            s["round"] = i
            samples.append(s)
            print(f"轮{i}: {s.get('status')} valueMs={s.get('valueMs')} "
                  f"reason={s.get('reason', '')}")
            with open(args.out, "a", encoding="utf-8") as f:
                f.write(json.dumps(s, ensure_ascii=False) + "\n")
        print(f"样本已追加 {args.out}")
        print_summary(summarize_samples(samples))
        return 0
    finally:
        os.rmdir(LOCK_DIR)


def cmd_summarize(args):
    samples = []
    for path in args.files:
        with open(path, encoding="utf-8") as f:
            for ln in f:
                if ln.strip():
                    samples.append(json.loads(ln))
    pools = summarize_samples(samples)
    if args.json:
        print(json.dumps(pools, ensure_ascii=False, indent=2))
    else:
        print_summary(pools)
    return 0


def main():
    p = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = p.add_subparsers(dest="cmd", required=True)
    for name in ("plan", "run"):
        sp = sub.add_parser(name)
        sp.add_argument("--scenario", choices=sorted(SCENARIOS), default="B")
        sp.add_argument("--rounds", type=int, default=10)
        sp.add_argument("--detail-index", type=int, default=None)
        sp.add_argument("--detail-category", default=None)
        sp.add_argument("--line", type=int, default=0)
        sp.add_argument("--timeout", type=int, default=120)
        sp.add_argument("--expect-source", default=None)
        sp.add_argument("--expect-item", default=None)
        sp.add_argument("--expect-line", default=None)
        sp.add_argument("--udid", default=None)
        sp.add_argument("--out", default="build/first-frame/samples.jsonl")
    sp = sub.add_parser("summarize")
    sp.add_argument("files", nargs="+")
    sp.add_argument("--json", action="store_true")
    args = p.parse_args()
    return {"plan": cmd_plan, "run": cmd_run,
            "summarize": cmd_summarize}[args.cmd](args)


if __name__ == "__main__":
    sys.exit(main())
