#!/usr/bin/env python3
"""从本地听写历史计算按次指标，不输出正文、应用名、录音路径或标识。"""
import argparse
import json
import math
import statistics
from datetime import datetime
from pathlib import Path

EPOCH = 978307200


def summary(rows):
    first = [a[0] for a in rows]
    produced = [a["seconds"] for a in first if a["produced"]]
    through_result = []
    for attempts in rows:
        elapsed = 0
        for attempt in attempts:
            elapsed += attempt["seconds"]
            if attempt["produced"]:
                through_result.append(elapsed)
                break

    def latency(times):
        if not times:
            return "无成功记录"
        p95 = sorted(times)[math.ceil(len(times) * .95) - 1]
        return f"中位数 {statistics.median(times):.2f}s，P95 {p95:.2f}s"

    count = len(rows)
    recognized = sum(a["recognized"] for a in first)
    print(f"共 {count} 次，首次转写成功 {recognized}（{recognized/count:.1%}），"
          f"首次出文 {len(produced)}（{len(produced)/count:.1%}），"
          f"首次确认上屏 {sum(a.get('inserted') is True for a in first)}")
    print(f"  首次出文等待 {latency(produced)}，首次等待超过 10 秒（含失败）"
          f" {sum(a['seconds'] > 10 for a in first)} 次")
    print(f"  经过重试共出文 {len(through_result)} 次，累计处理等待 {latency(through_result)}，"
          f"手动重试 {sum(len(a)-1 for a in rows)} 次")
    metrics = [a["metrics"] for a in first if a.get("metrics") is not None]

    def total(key):
        return sum(m[key] for m in metrics)

    print(f"  首次流程中有诊断的 {len(metrics)} 次，备用启动 {total('backupStarts')}，"
          f"胜出 {total('backupWins')}，取消 {total('backupCancelled')}，"
          f"失败 {total('backupFailures')}，双路失败 {total('bothFailed')}")
    print(f"  自动补传 {total('automaticRetries')}，复核请求 {total('reviewRequests')}，"
          f"额外上传 {total('extraBytes')/32000:.2f} 秒音频（按豆包 PCM 折算）")
    print(f"  提前润色启动 {total('earlyCount')}，丢弃 {total('discardedCount')}，"
          f"复用 {total('earlyCount')-total('discardedCount')}，"
          f"有效重叠合计 {total('reusedOverlapMS')}ms")
    gaps = [m["maxHUDGapMS"] for m in metrics if m["maxHUDGapMS"] >= 0]
    if gaps:
        print(f"  字幕相邻更新最大间隔 {max(gaps)}ms（含说话停顿）")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--history", type=Path, default=Path.home() / "Library/Application Support/VoxKey/history.json")
    parser.add_argument("--since", type=datetime.fromisoformat, help="本地时间 YYYY-MM-DDTHH:MM:SS")
    args = parser.parse_args()
    rows = []
    for item in json.loads(args.history.read_text()):
        attempts = item.get("attempts")
        if item.get("action") != "dictation" or not attempts or attempts[0]["kind"] != "live":
            continue
        if args.since and item["date"] + EPOCH < args.since.timestamp():
            continue
        rows.append((item.get("duration", 0), attempts))
    if not rows:
        print("当前范围没有新版首次听写记录。旧版历史和仅重试的记录不计入分母。")
    for label, lo, hi in [("全部", 0, math.inf), ("短录音", 0, 35), ("35 至不足 52 秒", 35, 52),
                          ("52 秒及以上", 52, math.inf)]:
        group = [a for d, a in rows if lo <= d < hi]
        if group:
            print(label)
            summary(group)


if __name__ == "__main__":
    main()
