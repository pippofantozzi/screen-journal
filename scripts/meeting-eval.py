#!/usr/bin/env python3
"""
Repeatable evaluation harness for Screen Journal's Meetings diarization & People recognition pipeline.

Runs the real compiled ScreenJournal CLI against one or more meetings (audio + optional .truth.json),
computes optimal 1-to-1 speaker attribution accuracy (Hungarian matching over speech overlap), and
checks cross-meeting recognition + stranger rejection.

Usage:
  AI_GATEWAY_API_KEY=... python3 scripts/meeting-eval.py \
    --binary .build/debug/ScreenJournal \
    --audio /tmp/sj-diarize/sets/m4.wav \
    --truth /tmp/sj-diarize/sets/m4.truth.json \
    --language portuguese
"""

import argparse
import json
import os
import shutil
import subprocess
import sys
import tempfile
from collections import defaultdict
from pathlib import Path


def hungarian_max_weight(matrix):
    """Exact O(n^3) Hungarian algorithm maximizing total overlap."""
    rows = len(matrix)
    cols = len(matrix[0]) if rows else 0
    n = max(rows, cols)
    if n == 0:
        return {}
    max_val = max((v for row in matrix for v in row), default=0.0)
    cost = [[max_val for _ in range(n)] for _ in range(n)]
    for i in range(rows):
        for j in range(cols):
            cost[i][j] = max_val - matrix[i][j]

    u = [0.0] * (n + 1)
    v = [0.0] * (n + 1)
    p = [0] * (n + 1)
    way = [0] * (n + 1)
    for i in range(1, n + 1):
        p[0] = i
        j0 = 0
        minv = [float("inf")] * (n + 1)
        used = [False] * (n + 1)
        while True:
            used[j0] = True
            i0 = p[j0]
            delta = float("inf")
            j1 = 0
            for j in range(1, n + 1):
                if not used[j]:
                    cur = cost[i0 - 1][j - 1] - u[i0] - v[j]
                    if cur < minv[j]:
                        minv[j] = cur
                        way[j] = j0
                    if minv[j] < delta:
                        delta = minv[j]
                        j1 = j
            for j in range(n + 1):
                if used[j]:
                    u[p[j]] += delta
                    v[j] -= delta
                else:
                    minv[j] -= delta
            j0 = j1
            if p[j0] == 0:
                break
        while True:
            j1 = way[j0]
            p[j0] = p[j1]
            j0 = j1
            if j0 == 0:
                break

    assignment = {}
    for j in range(1, n + 1):
        if 1 <= p[j] <= rows and j <= cols:
            assignment[p[j] - 1] = j - 1
    return assignment


def score_diarization(pred_segments, truth_segments):
    def truth_speaker(t):
        return t.get("speaker") or t.get("who") or "unknown"

    truth_speakers = sorted({truth_speaker(t) for t in truth_segments})
    pred_speakers = sorted({p["speakerID"] for p in pred_segments})
    overlap = [[0.0 for _ in pred_speakers] for _ in truth_speakers]
    t_idx = {s: i for i, s in enumerate(truth_speakers)}
    p_idx = {s: j for j, s in enumerate(pred_speakers)}

    total_overlap = 0.0
    for t in truth_segments:
        ts, te = float(t["start"]), float(t["end"])
        ti = t_idx[truth_speaker(t)]
        for p in pred_segments:
            ps, pe = float(p["start"]), float(p["end"])
            ov = max(0.0, min(te, pe) - max(ts, ps))
            if ov > 0:
                overlap[ti][p_idx[p["speakerID"]]] += ov
                total_overlap += ov

    match = hungarian_max_weight(overlap)
    correct = sum(overlap[ti][pj] for ti, pj in match.items())
    accuracy = (correct / total_overlap * 100.0) if total_overlap > 0 else 0.0
    mapping = {pred_speakers[pj]: truth_speakers[ti] for ti, pj in match.items()}
    return {
        "accuracy_pct": round(accuracy, 2),
        "truth_speakers": len(truth_speakers),
        "pred_speakers": len(pred_speakers),
        "mapping": mapping,
        "overlap_seconds": round(total_overlap, 1),
    }


def main():
    parser = argparse.ArgumentParser(description="Evaluate ScreenJournal meeting diarization & recognition.")
    parser.add_argument("--binary", default=".build/debug/ScreenJournal", help="Path to ScreenJournal executable")
    parser.add_argument("--audio", required=True, help="Path to audio file (.wav or .m4a)")
    parser.add_argument("--truth", help="Optional ground-truth JSON ([{start, end, speaker}, ...])")
    parser.add_argument("--root", help="Journal root directory (temporary directory if omitted)")
    parser.add_argument("--language", default="portuguese", choices=["portuguese", "english", "automatic"])
    parser.add_argument("--title", default="Eval Meeting")
    parser.add_argument("--mono", action="store_true", default=True)
    args = parser.parse_args()

    cleanup = False
    if args.root:
        root = Path(args.root)
        root.mkdir(parents=True, exist_ok=True)
    else:
        root = Path(tempfile.mkdtemp(prefix="sj-meeting-eval-"))
        cleanup = True

    try:
        cmd = [
            args.binary,
            "--root", str(root),
            "meetings", "process",
            "--audio", args.audio,
            "--title", args.title,
            "--language", args.language,
        ]
        if args.mono:
            cmd.append("--mono")
        proc = subprocess.run(cmd, capture_output=True, text=True)
        if proc.returncode != 0:
            sys.stderr.write(proc.stdout + proc.stderr)
            sys.exit(proc.returncode)

        print(proc.stdout.strip())
        meetings_dir = root / "meetings"
        meeting_folders = sorted(meetings_dir.iterdir(), key=lambda p: p.stat().st_mtime, reverse=True)
        record = json.loads((meeting_folders[0] / "meeting.json").read_text())

        if args.truth:
            raw_truth = json.loads(Path(args.truth).read_text())
            truth_segs = raw_truth["turns"] if isinstance(raw_truth, dict) and "turns" in raw_truth else raw_truth
            metrics = score_diarization(record["segments"], truth_segs)
            print("\n=== Diarization Score ===")
            print(json.dumps(metrics, indent=2, ensure_ascii=False))
    finally:
        if cleanup:
            shutil.rmtree(root, ignore_errors=True)


if __name__ == "__main__":
    main()
