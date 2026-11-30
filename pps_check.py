#!/usr/bin/env python3
"""实时读 fold_pps 的共享内存折叠图，算 PPS 相位并刷新 pps.png。

判据沿用 doc/pps_capture_procedure.md §3：PPS 紧邻数据流起点（AXISGate 在
PPS 上升沿开闸，seq=0 即 PPS 边沿），所以只在开头 WINDOW 点里找 |IQ| 最大处，
不做全图搜索——全图会被 10 Hz 周期干扰和信号特征峰带偏。

fold_pps 输出的是裸 f32 交错 I/Q，长度 = fold_len 个复点，没有文件头。
进程以 MAP_SHARED 就地更新，所以这里 memmap 读到的就是当前图；
没有快照语义，但读的是前 100 点、写的是逐点独立的 f32，不存在撕裂。

用法：
    ./pps_check.py                       # 读 /dev/shm/pps{0,2,4,6}.bin
    ./pps_check.py --label r1_t20        # 给这一帧打标签（轮次/时刻）
"""

import argparse
import csv
import datetime as dt
import os
import sys

import numpy as np
import matplotlib

matplotlib.use("Agg")
import matplotlib.pylab as plt

# 只看开头这么多个点找峰。窗口 100 是文档 §3 的口径：峰在 26（100MSps）附近，
# 离起点不到 40 点，100 足够宽裕又不会把 100 ms 处的干扰圈进来。
WINDOW = 100

DEFAULT_FILES = [f"/dev/shm/pps{i}.bin" for i in (0, 2, 4, 6)]
LOG = "pps_phase_log.csv"


def read_channel(path):
    """返回 (前 WINDOW 点的复数据, 文件总点数)。文件不存在/为空时抛异常。"""
    n_bytes = os.path.getsize(path)
    if n_bytes == 0:
        raise ValueError("文件为空（fold_pps 还没建映射，或进程已退出）")
    data = np.memmap(path, dtype=np.complex64, mode="r")
    head = np.asarray(data[:WINDOW])
    return head, len(data)


def phase_of(head):
    """返回 (峰值位置, 峰值幅度)。NaN 表示这块还没被写过。"""
    mag = np.abs(head)
    if np.isnan(mag).all():
        return -1, float("nan")
    return int(np.argmax(mag)), float(np.nanmax(mag))


def y_limit(gmax, margin=1.35, floor=10.0):
    """全图统一的对称纵轴上限：先留 margin 倍余量，再向上取到 10 的整倍数。

    margin 是给峰标注（peak 值 + 偏移 6 px）和红色三角留的空；floor 只在全部通道
    都没数据（gmax=0/NaN）时防退化成零高度，正常数据一律按实际幅度判，不设硬下限——
    100 MSps 的小信号会被放大到几十，320 MSps 的 ~150 峰值则落在 ±210。
    """
    if not np.isfinite(gmax):
        gmax = 0.0
    return float(np.ceil(max(gmax * margin, floor) / 10.0) * 10.0)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("files", nargs="*", default=DEFAULT_FILES)
    ap.add_argument("--label", default="", help="这一帧的标签，写进图和记录表")
    ap.add_argument("--out", default="pps.png")
    ap.add_argument("--log", default=LOG)
    args = ap.parse_args()
    files = args.files or DEFAULT_FILES

    fig, axes = plt.subplots(len(files), 1, figsize=(11, 2.0 * len(files)),
                             sharex=True, squeeze=False)
    rows = []
    # 纵轴要等所有通道都扫完才能定：取全部 trace 的全局最大幅度，统一一套限位。
    gmax = 0.0
    for ax, path in zip(axes[:, 0], files):
        chan = os.path.basename(path)
        try:
            head, n_total = read_channel(path)
            peak, val = phase_of(head)
        except Exception as e:  # 文件还没建/被删/为空，都当成"无数据"
            ax.set_title(f"{chan}: {e}", fontsize=9)
            rows.append([args.label, chan, "", "", 0])
            continue

        mag = np.abs(head)
        ax.plot(mag, "-o", ms=2.5, lw=1.0, label="|IQ|")
        ax.plot(np.real(head), lw=0.7, alpha=0.5, label="I")
        ax.plot(np.imag(head), lw=0.7, alpha=0.5, label="Q")
        if peak >= 0:
            ax.plot(peak, mag[peak], "rv", ms=9)
            ax.annotate(f"peak {peak} @ {val:.1f}",
                        xy=(peak, mag[peak]), xytext=(6, 6),
                        textcoords="offset points", fontsize=9)
        # 本通道三条 trace（|IQ|、I、Q）的最大绝对值，用来累计全局范围。
        top = np.nanmax(np.concatenate([mag, np.abs(head.real), np.abs(head.imag)]))
        if np.isfinite(top):
            gmax = max(gmax, float(top))
        ax.set_title(f"{chan}  N={n_total}  peak={peak}  mag={val:.2f}", fontsize=9)
        ax.grid(alpha=0.3)
        ax.legend(fontsize=7, loc="upper right")
        rows.append([args.label, chan, peak, f"{val:.3f}", n_total])

    # 所有子图共用同一套对称限位：±limit，limit 是 10 的整倍数且容得下全部 trace。
    limit = y_limit(gmax)
    for ax in axes[:, 0]:
        ax.set_ylim(-limit, limit)

    axes[-1, 0].set_xlabel(f"sample index within fold (first {WINDOW} points)")
    # 时间戳在 savefig 前取：标题上的时刻就是这张 PNG 生成/刷新的时刻，
    # 而不是开始读共享内存的时刻（两者差着整轮取数与绘图的时间）。
    stamp = dt.datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    prefix = f"PPS phase check  {args.label}  " if args.label else "PPS phase check  "
    fig.suptitle(f"{prefix}{stamp}", fontsize=10)
    fig.tight_layout()
    fig.savefig(args.out, dpi=110)

    # 记录表：append 一行一通道，方便事后看跨轮分布
    new = not os.path.exists(args.log)
    with open(args.log, "a", newline="") as f:
        w = csv.writer(f)
        if new:
            w.writerow(["time", "label", "channel", "peak", "mag", "n_total"])
        w.writerows([[stamp] + r for r in rows])

    peaks = [r[2] for r in rows]
    mags = [r[3] for r in rows]
    print(f"[{stamp}] {args.label or '-'}  y=±{limit:.0f}  peaks={peaks}  mags={mags}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
