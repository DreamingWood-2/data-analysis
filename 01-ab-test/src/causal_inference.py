# -*- coding: utf-8 -*-
"""
因果推断对照模块：为什么观察性数据不能替代 A/B 实验

问题
----
"付费用户的留存率比非付费用户高很多"——这个说法对吗？如果对，
是不是把付费门槛做得更强、逼更多用户付费，留存就能涨？

这是一个产品会上经常出现、但非常危险的推理。本模块用同一份数据
演示三档估计，看"天真比较"和"调整后比较"差了多少，以及为什么
即使调整后仍然不能下因果结论。

三档估计
--------
1. 天真比较：直接比付费组与非付费组的留存率
2. 分层调整：按活跃度分层，组内比较后按比例加权（direct standardization）
3. 回归调整：logit 控制活跃度与渠道后的 paid 系数

结论会指向同一件事：调整能消掉一部分偏误，但消不掉"选择效应"，
因为"愿不愿意付费"本身就是用户意愿的代理变量，无法被观测变量完全控制。

运行：
    /opt/anaconda3/bin/python src/causal_inference.py
"""

from __future__ import annotations

import json
from pathlib import Path

import matplotlib

matplotlib.use("Agg")

import matplotlib.pyplot as plt
import numpy as np
import pandas as pd
import statsmodels.formula.api as smf

ROOT = Path(__file__).resolve().parent.parent
DATA_PATH = ROOT / "data" / "ab_experiment.csv"
FIG_DIR = ROOT / "figures"
OUT_PATH = ROOT / "data" / "causal_results.json"

CONTROL = "gate_40"
SEP = "=" * 74


def title(text: str) -> None:
    print(f"\n{SEP}\n{text}\n{SEP}")


def stratified_adjustment(
    data: pd.DataFrame, treat_col: str, outcome: str, strata_col: str
) -> tuple[float, int]:
    """按分层变量做直接标准化，返回加权后的组间差异与有效层数。

    思路：在每个层内部比较处理组与对照组，再按该层处理组占比加权求和。
    这样就把两组的"活跃度结构差异"掰平了，剩下的差异才是"活跃度解释不了"的部分。
    """
    weighted_diffs, weights = [], []
    for _, g in data.groupby(strata_col, observed=True):
        g1 = g.loc[g[treat_col] == 1, outcome]
        g0 = g.loc[g[treat_col] == 0, outcome]
        if len(g1) >= 5 and len(g0) >= 5:      # 层内样本太少就不参与加权
            weight = len(g1) / len(g)
            weighted_diffs.append(g1.mean() - g0.mean())
            weights.append(weight)
    if not weights:
        return float("nan"), 0
    w = np.array(weights)
    d = np.array(weighted_diffs)
    return float((w * d).sum() / w.sum()), len(weights)


def main() -> None:
    plt.rcParams["font.sans-serif"] = ["Arial Unicode MS", "Heiti SC", "Songti SC", "DejaVu Sans"]
    plt.rcParams["axes.unicode_minus"] = False
    plt.rcParams["savefig.dpi"] = 160
    plt.rcParams["axes.spines.top"] = False
    plt.rcParams["axes.spines.right"] = False

    df = pd.read_csv(DATA_PATH)
    # 只看现状版本，避免实验干预混进来干扰
    d = df[df["version"] == CONTROL].copy()

    title("0. 要回答的问题")
    print("「付费用户的 7 日留存比非付费用户高多少？提高付费转化能不能提留存？」")
    print(f"\n样本：现状版本 {CONTROL}，共 {len(d):,} 人，付费率 {d['paid'].mean():.2%}")

    # ------------------------------------------------------------------ #
    title("1. 天真比较：直接对比两组留存")
    # ------------------------------------------------------------------ #
    paid = d[d["paid"] == 1]
    unpaid = d[d["paid"] == 0]
    naive = paid["retention_7"].mean() - unpaid["retention_7"].mean()
    print(f"付费用户   n={len(paid):>6,}  7 日留存 {paid['retention_7'].mean():.2%}")
    print(f"非付费用户 n={len(unpaid):>6,}  7 日留存 {unpaid['retention_7'].mean():.2%}")
    print(f"\n差异：{naive*100:+.2f} pp，相对高 "
          f"{(paid['retention_7'].mean()/unpaid['retention_7'].mean()-1)*100:.0f}%")
    print("\n有人会说：那把付费门槛调强一点，让更多人付费，留存不就上去了？")
    print("先别急，这个差异里混了三层东西：")
    print("  · 选择效应：愿意付费的人本来就玩得更投入，留存高是'人'的属性，不是'付费'的效果；")
    print("  · 反向因果：可能是留存高的人才有机会付费，因果方向反了；")
    print("  · 时间顺序不清：本数据只有'7 天内是否付费'，无法判断付费发生在留存之前还是之后。")

    # ------------------------------------------------------------------ #
    title("2. 分层调整：把活跃度这个混杂因素掰平")
    # ------------------------------------------------------------------ #
    d["gr_bin"] = pd.qcut(d["sum_gamerounds"].rank(method="first"), 10, labels=False)
    stratum_table = (
        d.groupby("gr_bin", observed=True)
        .apply(
            lambda g: pd.Series(
                {
                    "样本数": len(g),
                    "付费率": g["paid"].mean(),
                    "付费者留存": g.loc[g["paid"] == 1, "retention_7"].mean(),
                    "非付费者留存": g.loc[g["paid"] == 0, "retention_7"].mean(),
                }
            ),
            include_groups=False,
        )
        .round(4)
    )
    print("按活跃度分 10 层（第 10 层的局数中位数："
          f"{d.loc[d['gr_bin']==9, 'sum_gamerounds'].median():.0f} 局）：")
    print(stratum_table.to_string())
    print("\n看这张表能发现什么：")
    print("  · 局数越多的层，付费率越高 → 付费本身就是活跃度的函数；")
    print("  · 每一层内部，付费者留存仍高于非付费者，但差距比整体小很多。")

    adjusted, n_valid = stratified_adjustment(d, "paid", "retention_7", "gr_bin")
    print(f"\n分层加权调整后的差异：{adjusted*100:+.2f} pp（有效层数 {n_valid}/10）")
    print(f"比天真比较缩小了 {(1-adjusted/naive)*100:.0f}%，说明相当一部分差异来自活跃度结构。")

    # ------------------------------------------------------------------ #
    title("3. 回归调整：同时控制活跃度与渠道")
    # ------------------------------------------------------------------ #
    model = smf.logit(
        "retention_7 ~ paid + I(np.log1p(sum_gamerounds)) + C(channel)", data=d
    ).fit(disp=0)
    coef = model.params["paid"]
    odds_ratio = float(np.exp(coef))
    p_paid = model.pvalues["paid"]
    print(f"logit 模型：retention_7 ~ paid + log(1+局数) + 渠道")
    print(f"  paid 系数 = {coef:.3f}，OR = {odds_ratio:.2f}，p = {p_paid:.4g}")
    print(f"\n解释：控制活跃度和渠道后，付费用户的留存几率是非付费用户的 "
          f"{odds_ratio:.1f} 倍。")
    print("  注意这是'几率比'不是'概率差'，不能直接读成'多几个百分点'。")

    # 把 OR 换算成基线水平上的概率差，便于和上一步比较
    base_p = unpaid["retention_7"].mean()
    p1 = (base_p * odds_ratio) / (1 - base_p + base_p * odds_ratio)
    reg_diff = p1 - base_p
    print(f"  若以非付费组基线 {base_p:.2%} 换算，对应概率差约 {reg_diff*100:+.2f} pp")

    # ------------------------------------------------------------------ #
    title("4. 三档估计放一起看")
    # ------------------------------------------------------------------ #
    rows = [
        ("天真比较", naive * 100, "未做任何调整"),
        ("分层调整", adjusted * 100, "控制活跃度（10 层）"),
        ("回归调整", reg_diff * 100, "控制活跃度 + 渠道"),
    ]
    print(f"{'方法':<10}{'估计差异(pp)':>14}   说明")
    print("-" * 58)
    for name, val, note in rows:
        print(f"{name:<10}{val:>+13.2f}   {note}")

    print("\n关键结论：调整掉可观测的混杂（活跃度、渠道）后，差异从 "
          f"{naive*100:.1f}pp 降到 {reg_diff*100:.1f}pp，")
    print("但剩下的这部分仍然不能解释为'付费导致留存'，因为：")
    print("  · 还有大量未观测混杂：付费意愿、消费能力、对游戏的兴趣强度，这些数据里没有；")
    print("  · 反向因果依然存在：留存高的人有更多机会付费；")
    print("  · 时间顺序依然不清。")
    print("\n→ 这就是为什么产品决策必须做随机实验：")
    print("  随机化能一次性切断所有混杂路径（包括你没想到、没采集的那些），")
    print("  这是任何统计调整都做不到的。")

    # ------------------------------------------------------------------ #
    # 图：三档估计
    # ------------------------------------------------------------------ #
    fig, ax = plt.subplots(figsize=(7.6, 4.2))
    labels = [r[0] for r in rows]
    vals = [r[1] for r in rows]
    colors = ["#d9534f", "#f0ad4e", "#2f6fed"]
    bars = ax.bar(labels, vals, color=colors, width=0.55)
    for b, v in zip(bars, vals):
        ax.text(b.get_x() + b.get_width() / 2, v + 0.8, f"{v:+.1f}pp",
                ha="center", va="bottom", fontsize=10)
    ax.axhline(0, color="#94a3b8", lw=1)
    ax.set_ylabel("付费者与非付费者的 7 日留存差（百分点）")
    ax.set_title("图4  同一份数据、三种估计：调整混杂后差异明显缩小，但仍非因果")
    ax.set_ylim(0, max(vals) * 1.18)
    fig.tight_layout()
    fig.savefig(FIG_DIR / "fig4_causal.png", bbox_inches="tight")
    plt.close(fig)

    OUT_PATH.write_text(
        json.dumps(
            {
                "naive_diff_pp": float(naive * 100),
                "stratified_diff_pp": float(adjusted * 100),
                "regression_odds_ratio": odds_ratio,
                "regression_diff_pp": float(reg_diff * 100),
                "n": int(len(d)),
            },
            ensure_ascii=False,
            indent=2,
        ),
        encoding="utf-8",
    )
    print(f"\n[ok] 结果已写入 {OUT_PATH}")
    print(f"[ok] 图已写入 {FIG_DIR / 'fig4_causal.png'}")


if __name__ == "__main__":
    main()
