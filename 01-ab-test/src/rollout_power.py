# -*- coding: utf-8 -*-
"""灰度阶段的检验力与 ARPU 临界点测算。

回答两个问题：
1. 护栏指标（7 日局数）在当前样本量下能检出多大的降幅？灰度期需要多少人？
2. 留存 +1.3pp 带来的内购增量，要多大比例的广告变现才会被"局数 -7%"吃掉？

用法：python src/rollout_power.py
依赖：仅标准库（读 results.json 后纯计算）
"""
from __future__ import annotations

import json
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
Z_A = 1.959964   # α=0.05 双尾
Z_B = 0.841621   # power=80%


def load() -> dict:
    return json.loads((ROOT / "data" / "results.json").read_text(encoding="utf-8"))


def guardrail_power(res: dict) -> dict:
    """由结果反推局数指标的标准误，再算各样本量下的最小可检测效应。"""
    g = res["gamerounds"]["all"]
    # 用已报告的 95% CI 反推标准误（比从原始数据重算更稳，重尾分布下两者一致）
    se = (g["ci_high"] - g["ci_low"]) / (2 * Z_A)
    mean_control = g["mean_control"]
    n_per_group = res["sample"]["n_control"]

    mde_abs = (Z_A + Z_B) * se
    mde_pct = mde_abs / mean_control

    out = {
        "se_abs": se,
        "n_per_group_current": n_per_group,
        "mde_abs_current": mde_abs,
        "mde_pct_current": mde_pct,
        "observed_abs": g["diff"],
        "observed_pct": g["diff_pct"],
        "observed_vs_mde": abs(g["diff"]) / mde_abs,
    }
    # 若要检出 X% 的降幅，需要多少每组样本：MDE ∝ 1/sqrt(n)
    for target_pct in (0.05, 0.07, 0.10, 0.15):
        target_abs = mean_control * target_pct
        n_need = n_per_group * (mde_abs / target_abs) ** 2
        out[f"n_per_group_for_{int(target_pct*100)}pct"] = n_need
    return out


def arpu_breakeven(res: dict) -> dict:
    """净 ARPU 变化的广告占比临界点。

    内购 ARPU 份额 ≈ 付费率相对变化（ARPPU 视为不变）
    广告 ARPU 份额 ≈ 局数相对变化（曝光量与局数同比）
    混合：ΔARPU = (1-α)·Δ付费率 + α·Δ局数，令其 = 0 解 α
    """
    pay_rel = res["paid"]["rel_lift_pct"] / 100
    rounds_rel = res["gamerounds"]["all"]["diff_pct"] / 100
    alpha_star = pay_rel / (pay_rel - rounds_rel)
    scenarios = {}
    for a in (0.0, 0.2, 0.3, 0.5, 0.7):
        scenarios[a] = (1 - a) * pay_rel + a * rounds_rel
    return {
        "paid_rel": pay_rel,
        "rounds_rel": rounds_rel,
        "alpha_breakeven": alpha_star,
        "scenarios": scenarios,
    }


def gray_ratio_table(need_total: int, days: int = 28) -> list[tuple[int, float, int]]:
    """按"4 周内累积到所需总样本"反算灰度比例，而不是拍一个 15%。

    灰度比例应由检验力决定：比例太低，4 周攒不够样本，护栏指标看不见。
    """
    rows = []
    for dau in (5_000, 8_000, 10_000, 15_000, 20_000):
        ratio = need_total / (dau * days)
        ratio = min(max(ratio, 0.10), 1.0)
        rows.append((dau, ratio, int(dau * ratio * days)))
    return rows


def main() -> None:
    res = load()
    p = guardrail_power(res)
    a = arpu_breakeven(res)

    print("=" * 68)
    print("1. 护栏指标（7 日局数）的检验力")
    print("=" * 68)
    print(f"  标准误（由 95% CI 反推）      {p['se_abs']:.3f} 局")
    print(f"  当前每组样本                  {p['n_per_group_current']:,} 人")
    print(f"  当前可检出最小降幅（80% 检力） {p['mde_abs_current']:.2f} 局 = {p['mde_pct_current']*100:.1f}%")
    print(f"  实测降幅                      {p['observed_abs']:.2f} 局 = {p['observed_pct']:.1f}%")
    print(f"  实测 / 可检出                  {p['observed_vs_mde']*100:.0f}%  ← 贴着检出力下限")
    print()
    print("  要检出目标降幅所需每组样本：")
    for t in (5, 7, 10, 15):
        print(f"    {t:>2}%  → {p[f'n_per_group_for_{t}pct']:>9,.0f} 人")
    print()
    print("=" * 68)
    print("2. 净 ARPU 的广告占比临界点")
    print("=" * 68)
    print(f"  付费率相对变化（内购侧）  {a['paid_rel']*100:+.1f}%")
    print(f"  局数相对变化（广告侧）    {a['rounds_rel']*100:+.1f}%")
    print(f"  → 广告收入占比超过        {a['alpha_breakeven']*100:.0f}%  时净 ARPU 转负")
    print()
    print("  不同广告占比下的净 ARPU 变化：")
    for k, v in a["scenarios"].items():
        print(f"    α={k:.0%}  →  {v*100:+.1f}%")
    print()
    print("=" * 68)
    print("3. 灰度比例：按 4 周内可检出 10% 局数降幅反算")
    print("=" * 68)
    need_total = int(p["n_per_group_for_10pct"] * 2)
    print(f"  需累计总样本 {need_total:,} 人（10% 降幅，80% 检力）")
    print(f"  {'日新增':>8} {'灰度比例':>10} {'4 周累计':>12}")
    for dau, ratio, got in gray_ratio_table(need_total):
        flag = "  ✅" if got >= need_total else "  ⚠️ 不足"
        print(f"  {dau:>8,} {ratio:>9.0%} {got:>12,}{flag}")


if __name__ == "__main__":
    main()
