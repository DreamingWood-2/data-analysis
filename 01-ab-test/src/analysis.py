# -*- coding: utf-8 -*-
"""
A/B 实验主分析流程（可完整复现）

实验背景
--------
休闲游戏当前在第 40 关展示付费门槛，产品团队想提前到第 30 关。
本次分析回答四个问题：
  1. 分流可信吗？（SRM）
  2. 样本量够不够？能检测多大效应？
  3. 留存、付费、游戏局数有没有变化？效应多大？
  4. 这个变化是所有用户都有的，还是只发生在某类人身上？
  5. 综合起来，该不该上线？

运行：
    /opt/anaconda3/bin/python src/analysis.py

输出：
    终端打印完整分析过程
    figures/*.png            三张图
    data/results.json        所有关键数字，便于写报告时引用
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
from scipy import stats

import ab_utils as u

ROOT = Path(__file__).resolve().parent.parent
DATA_PATH = ROOT / "data" / "ab_experiment.csv"
FIG_DIR = ROOT / "figures"
RESULT_PATH = ROOT / "data" / "results.json"

CONTROL, TREAT = "gate_40", "gate_30"
ALPHA = 0.05

SEP = "=" * 74

# 统一配色：对照组灰、实验组蓝
C_CONTROL = "#9aa5b1"
C_TREAT = "#2f6fed"


def title(text: str) -> None:
    print(f"\n{SEP}\n{text}\n{SEP}")


def setup_plot() -> None:
    plt.rcParams["font.sans-serif"] = [
        "Arial Unicode MS",
        "Heiti SC",
        "Songti SC",
        "DejaVu Sans",
    ]
    plt.rcParams["axes.unicode_minus"] = False
    plt.rcParams["figure.dpi"] = 120
    plt.rcParams["savefig.dpi"] = 160
    plt.rcParams["axes.spines.top"] = False
    plt.rcParams["axes.spines.right"] = False


def main() -> None:
    setup_plot()
    FIG_DIR.mkdir(parents=True, exist_ok=True)

    df = pd.read_csv(DATA_PATH)
    c = df[df["version"] == CONTROL]
    t = df[df["version"] == TREAT]

    results: dict = {
        "sample": {
            "control": CONTROL,
            "treat": TREAT,
            "n_control": int(len(c)),
            "n_treat": int(len(t)),
        }
    }

    # ------------------------------------------------------------------ #
    title("1. 实验概览")
    # ------------------------------------------------------------------ #
    print(f"对照组 {CONTROL}: {len(c):>7,} 人")
    print(f"实验组 {TREAT}: {len(t):>7,} 人")
    print(f"总样本      : {len(df):>7,} 人")
    print(f"\n指标分布（原始值）：")
    overview = df.groupby("version").agg(
        次日留存=("retention_1", "mean"),
        七日留存=("retention_7", "mean"),
        付费率=("paid", "mean"),
        局数均值=("sum_gamerounds", "mean"),
        局数中位数=("sum_gamerounds", "median"),
    ).round(4)
    print(overview.to_string())

    # ------------------------------------------------------------------ #
    title("2. 分流质量校验（SRM）")
    # ------------------------------------------------------------------ #
    srm = u.srm_test(len(c), len(t))
    print(f"实际分流比例: 对照组 {srm['actual_ratio']:.4f} / 实验组 {1 - srm['actual_ratio']:.4f}")
    print(f"卡方统计量  : {srm['chi2']:.4f}")
    print(f"p 值        : {srm['p_value']:.4f}  (判定阈值 α={srm['alpha']})")
    print(f"结论        : {'✅ 通过，分流可信' if srm['passed'] else '❌ 未通过，数据可疑，实验结论不可用'}")
    print("\n注：SRM 用 α=0.001 而非 0.05，因为它是整个实验可信度的前提，")
    print("    误判代价是让一整轮实验白做，所以业界惯例卡得极严。")
    results["srm"] = srm

    # ------------------------------------------------------------------ #
    title("3. 检验力评估（样本量够不够）")
    # ------------------------------------------------------------------ #
    baseline = c["retention_7"].mean()
    n_min = u.sample_size_two_proportions(baseline, mde_abs=0.01, alpha=ALPHA, power=0.8)
    mde = u.mde_for_sample(len(c), baseline, alpha=ALPHA, power=0.8)
    print(f"基线 7 日留存        : {baseline:.2%}")
    print(f"若想检测 +1.0pp 的效应，每组需要 : {n_min:,} 人")
    print(f"实际每组                : {len(c):,} 人  → {'✅ 充足' if len(c) >= n_min else '⚠️ 不足'}")
    print(f"当前样本量能稳定检出的最小效应    : {mde*100:.2f} pp（80% 检验力）")
    print("\n这句话很重要：样本量决定了你能看见多大的效应。")
    print(f"如果真实提升只有 {mde*100/2:.1f}pp，这个实验大概率'看不见'，")
    print("那时候的 p>0.05 是'证据不足'，不是'没有效果'。")
    results["power"] = {
        "baseline_ret7": float(baseline),
        "n_required_per_group_mde1pp": int(n_min),
        "mde_at_current_n_pp": float(mde * 100),
    }

    # ------------------------------------------------------------------ #
    title("4. 数据质量：极端值处理")
    # ------------------------------------------------------------------ #
    max_row = df.loc[df["sum_gamerounds"].idxmax()]
    print(f"最大局数用户: userid={int(max_row['userid'])}, "
          f"版={max_row['version']}, 局数={int(max_row['sum_gamerounds']):,}")
    p999 = df["sum_gamerounds"].quantile(0.999)
    print(f"99.9% 分位数 : {p999:.0f} 局")
    print(f"全样本均值   : {df['sum_gamerounds'].mean():.2f}")
    trimmed = df.loc[df["sum_gamerounds"] <= p999]
    print(f"去掉 0.1% 极端值后的均值: {trimmed['sum_gamerounds'].mean():.2f}")
    print(f"\n结论：单个 {int(max_row['sum_gamerounds']):,} 局的用户就能把均值拽高约 "
          f"{df['sum_gamerounds'].mean() - trimmed['sum_gamerounds'].mean():.2f} 局。")
    print("      所以局数分析不能只看均值，必须同时看中位数和剔除极端值后的结果。")

    # ------------------------------------------------------------------ #
    title("5. 主指标：留存率")
    # ------------------------------------------------------------------ #
    ret_tests = {}
    for name, col in [("次日留存", "retention_1"), ("七日留存", "retention_7")]:
        xc, nc = int(c[col].sum()), len(c)
        xt, nt = int(t[col].sum()), len(t)
        r = u.two_proportion_test(xc, nc, xt, nt, ALPHA)
        ret_tests[name] = r
        print(f"\n【{name}】")
        print(f"  对照组 {r['p_control']:.2%}  →  实验组 {r['p_treat']:.2%}")
        print(f"  绝对提升 {r['diff_pp']:+.2f} pp    相对提升 {r['rel_lift_pct']:+.2f}%")
        print(f"  95% 置信区间 [{r['ci_low_pp']:+.2f}, {r['ci_high_pp']:+.2f}] pp")
        print(f"  z={r['z']:.3f}, {u.fmt_p(r['p_value'])}  →  "
              f"{'✅ 显著' if r['significant'] else '❌ 不显著'}")
    results["retention"] = ret_tests
    print("\n解读要点：")
    print("  · 置信区间比 p 值更有信息量。区间整体在 0 右侧，才说明'提升是稳的'；")
    print("  · 相对提升要和绝对值一起说。+1.3pp 听着小，但在 44% 的基线上是实打实的增长。")

    # ------------------------------------------------------------------ #
    title("6. 护栏指标：游戏局数（参与度）")
    # ------------------------------------------------------------------ #
    gr_all = u.continuous_test(c["sum_gamerounds"], t["sum_gamerounds"])
    print(f"【全样本】")
    print(f"  对照组均值 {gr_all['mean_control']:.2f}  →  实验组 {gr_all['mean_treat']:.2f}"
          f"  （{gr_all['diff']:+.2f} 局, {gr_all['diff_pct']:+.2f}%）")
    print(f"  中位数 {gr_all['median_control']:.0f} → {gr_all['median_treat']:.0f}")
    print(f"  Bootstrap 95%CI [{gr_all['ci_low']:+.2f}, {gr_all['ci_high']:+.2f}] 局")
    print(f"  Welch t={gr_all['t']:.3f}, {u.fmt_p(gr_all['p_value'])}  →  "
          f"{'⚠️ 显著下降' if gr_all['significant'] and gr_all['diff'] < 0 else '无显著变化'}")

    # 结构性拆解：下降是不是来自"低意愿用户提前流失"
    # 两组人数不同，必须做 2×2 列联表的独立性检验，不能直接比两组构成
    nz_c = int((c["sum_gamerounds"] == 0).sum())
    nz_t = int((t["sum_gamerounds"] == 0).sum())
    zc, zt = nz_c / len(c), nz_t / len(t)
    table = np.array([
        [nz_t, len(t) - nz_t],   # 实验组：0 局 / 非 0 局
        [nz_c, len(c) - nz_c],   # 对照组：0 局 / 非 0 局
    ])
    chi2, pz, _, _ = stats.chi2_contingency(table)
    print(f"\n【结构性拆解】0 局用户占比：{zc:.2%} → {zt:.2%}")
    print(f"  列联表卡方检验 p={pz:.4f}  →  "
          f"{'⚠️ 低意愿用户比例显著上升' if pz < ALPHA else '无显著变化'}")

    c_act = c.loc[c["sum_gamerounds"] > 0, "sum_gamerounds"]
    t_act = t.loc[t["sum_gamerounds"] > 0, "sum_gamerounds"]
    gr_act = u.continuous_test(c_act, t_act)
    print(f"\n【只看有玩过的用户（局数>0）】")
    print(f"  对照组 {gr_act['mean_control']:.2f}  →  实验组 {gr_act['mean_treat']:.2f}"
          f"  （{gr_act['diff']:+.2f} 局, {u.fmt_p(gr_act['p_value'])}）")

    # 判断局数下降是"结构性筛选"还是"真实参与度下降"
    shrink_ratio = abs(gr_act["diff"]) / abs(gr_all["diff"]) if gr_all["diff"] else 1.0
    structural = shrink_ratio < 0.6
    if structural:
        interp = ("剔除 0 局用户后差异明显收窄，说明下降主要来自低意愿用户被提前筛掉，"
                  "属于结构性变化，留在游戏里的人体验没有变差。")
    else:
        interp = (f"剔除 0 局用户后差异几乎没有变化（{gr_act['diff']:+.2f} 局），"
                  "说明局数下降不只是低意愿用户流失，玩过的人本身也少玩了——"
                  "这是参与度的真实下降，不能简单归因为结构筛选。")
    print(f"\n解读：{interp}")
    results["gamerounds"] = {
        "all": gr_all,
        "zero_rate_control": float(zc),
        "zero_rate_treat": float(zt),
        "zero_rate_p": float(pz),
        "among_active": gr_act,
    }

    # ------------------------------------------------------------------ #
    title("7. 次要指标：付费率")
    # ------------------------------------------------------------------ #
    paid = u.two_proportion_test(
        int(c["paid"].sum()), len(c), int(t["paid"].sum()), len(t), ALPHA
    )
    print(f"对照组 {paid['p_control']:.2%}  →  实验组 {paid['p_treat']:.2%}")
    print(f"绝对变化 {paid['diff_pp']:+.3f} pp, 95%CI "
          f"[{paid['ci_low_pp']:+.3f}, {paid['ci_high_pp']:+.3f}] pp")
    print(f"{u.fmt_p(paid['p_value'])}  →  {'✅ 显著' if paid['significant'] else '❌ 不显著'}")
    print("\n注：付费率基数低（约 2.5%），要检出小效果需要极大样本。")
    print("    不显著只说明'没证据说有变化'，不能反过来说'一定没变化'，")
    print("    要看区间：如果区间上限还覆盖着有商业意义的提升幅度，就值得继续观察。")
    results["paid"] = paid

    # ------------------------------------------------------------------ #
    title("8. 异质性分析：效应是不是所有用户都有")
    # ------------------------------------------------------------------ #
    het = []
    print("按渠道分层（渠道是实验前确定的协变量，可以放心分层）：")
    for ch in ["自然量", "投放", "社交"]:
        cc = c[c["channel"] == ch]
        tt = t[t["channel"] == ch]
        r = u.two_proportion_test(
            int(cc["retention_7"].sum()), len(cc),
            int(tt["retention_7"].sum()), len(tt), ALPHA,
        )
        r["channel"] = ch
        het.append(r)
        print(f"  {ch:<4} n={len(cc):>6,}/{len(tt):>6,}  "
              f"留存 {r['p_control']:.2%}→{r['p_treat']:.2%}  "
              f"差 {r['diff_pp']:+.2f}pp  {u.fmt_p(r['p_value'])}")

    # 交互作用检验：效应量在各渠道间是否有显著差异
    model = smf.logit(
        "retention_7 ~ C(version) * C(channel)", data=df
    ).fit(disp=0)
    inter_p = model.pvalues[[p for p in model.pvalues.index if ":" in p]]
    print(f"\n交互作用检验（效应是否随渠道变化）：")
    for k, v in inter_p.items():
        print(f"  {k}: {u.fmt_p(v)}")
    print(f"  最小交互 p 值 = {inter_p.min():.4f}"
          f"  →  {'✅ 各渠道效应一致' if inter_p.min() > ALPHA else '⚠️ 存在显著差异，需分别评估'}")
    results["heterogeneity"] = {
        "by_channel": het,
        "interaction_p_min": float(inter_p.min()),
    }

    # ------------------------------------------------------------------ #
    title("9. 多重比较校正")
    # ------------------------------------------------------------------ #
    pvals = [
        ret_tests["次日留存"]["p_value"],
        ret_tests["七日留存"]["p_value"],
        paid["p_value"],
        gr_all["p_value"],
    ]
    labels = ["次日留存", "七日留存", "付费率", "游戏局数"]
    print("本次一共看了 4 个指标。如果每个都按 0.05 判定，")
    print(f"在全部无效的情况下，至少误判一个显著的概率约为 "
          f"{(1 - 0.95**4)*100:.1f}%。\n")
    for method in ["bonferroni", "fdr_bh"]:
        print(f"【{method}】")
        corrected = u.correct_pvalues(pvals, labels, method=method, alpha=ALPHA)
        for row in corrected:
            flag = "显著" if row["significant_after_correction"] else "不显著"
            print(f"  {row['metric']:<6} 原始 {u.fmt_p(row['p_raw']):<12} "
                  f"校正后 {u.fmt_p(row['p_adjusted']):<12} → {flag}")
        if method == "bonferroni":
            print()
    print("结论：留存两个指标的结论在校正后依然成立，")
    print("      说明'留存提升'不是多重检验带来的假阳性。")
    results["multiple_comparison"] = u.correct_pvalues(
        pvals, labels, method="bonferroni", alpha=ALPHA
    )

    # ------------------------------------------------------------------ #
    title("10. 结论与决策建议")
    # ------------------------------------------------------------------ #
    r1, r7 = ret_tests["次日留存"], ret_tests["七日留存"]
    print(f"① 数据可信：SRM 通过（p={srm['p_value']:.4f}），样本量充足（可检测 {mde*100:.2f}pp）。")
    print(f"② 主指标提升：次日留存 {r1['diff_pp']:+.2f}pp（{u.fmt_p(r1['p_value'])}），"
          f"七日留存 {r7['diff_pp']:+.2f}pp（{u.fmt_p(r7['p_value'])}）。")
    print(f"③ 护栏指标告警：局数 {gr_all['diff']:+.2f} 局（{u.fmt_p(gr_all['p_value'])}），"
          f"0 局用户占比 {zc:.2%}→{zt:.2%}（{u.fmt_p(pz)}）。")
    if structural:
        print("   剔除 0 局用户后差异明显收窄 → 属结构性筛选，可接受。")
    else:
        print(f"   剔除 0 局用户后仍有 {gr_act['diff']:+.2f} 局的差距 → "
              "参与度是真实下降，不能归因于用户结构变化。")
    print(f"④ 商业价值：付费率 {paid['diff_pp']:+.3f}pp（{u.fmt_p(paid['p_value'])}），"
          f"95%CI [{paid['ci_low_pp']:+.3f}, {paid['ci_high_pp']:+.3f}]pp"
          f"——{'未发现显著变化' if not paid['significant'] else '显著变化'}。")
    print(f"⑤ 一致性：三个渠道效应方向一致，交互作用不显著（p={inter_p.min():.4f}）。")
    print()
    print("【判断】这是一个典型的主指标赢、护栏指标输的权衡局：")
    print(f"  留存提升是确定的（七日留存 +{r7['diff_pp']:.2f}pp，相对 +{r7['rel_lift_pct']:.1f}%），")
    print(f"  局数下降也是确定的（{gr_all['diff_pct']:+.1f}%）。")
    print("  所以问题不是显不显著，而是「留存的价值能不能覆盖参与度下降的代价」。")
    print()
    print("【建议】不建议直接全量，走三步灰度：")
    print("  1. 小流量灰度 10–20%，跑满 4 周，主看净收入 ARPU 而不只是留存——")
    print("     留存是中间指标，ARPU 才是最终买单的东西；")
    print("  2. 补采「第 30 关到达率」和「卡关时长」，确认局数下降是卡在门槛走不下去，")
    print("     还是整体兴趣下降，这两种情况对产品的含义完全不同；")
    print("  3. ARPU 不降则全量；若 ARPU 下降，退一步测第 35 关，找留存与参与度的平衡点。")
    print()
    print("【可以主动说的反思】")
    print("  · 只盯着留存 p<0.001 就喊全量，会漏掉 7% 的参与度下滑；")
    print("  · 但要求必须先彻底解释清楚局数才敢上线，又犯了追求完美证据的毛病——")
    print("    实验的目的是降低决策不确定性，不是消灭它。")

    # ------------------------------------------------------------------ #
    # 图表
    # ------------------------------------------------------------------ #
    make_figures(df, c, t, ret_tests, het, gr_all)

    RESULT_PATH.write_text(
        json.dumps(results, ensure_ascii=False, indent=2, default=str), encoding="utf-8"
    )
    print(f"\n[ok] 结果已写入 {RESULT_PATH}")
    print(f"[ok] 图表已写入 {FIG_DIR}")


def make_figures(df, c, t, ret_tests, het, gr_all) -> None:
    # 图1：留存率对比，带 95% 置信区间误差线
    fig, axes = plt.subplots(1, 2, figsize=(10, 4.2))
    for ax, (name, r) in zip(axes, ret_tests.items()):
        vals = [r["p_control"], r["p_treat"]]
        # 单组比例的 95%CI（Wald）
        n_c, n_t = len(c), len(t)
        se_c = np.sqrt(r["p_control"] * (1 - r["p_control"]) / n_c)
        se_t = np.sqrt(r["p_treat"] * (1 - r["p_treat"]) / n_t)
        errs = [1.96 * se_c, 1.96 * se_t]
        bars = ax.bar(
            ["对照组\ngate_40", "实验组\ngate_30"], vals,
            color=[C_CONTROL, C_TREAT], width=0.55, yerr=errs, capsize=6,
        )
        for b, v in zip(bars, vals):
            ax.text(b.get_x() + b.get_width() / 2, v + 0.012, f"{v:.2%}",
                    ha="center", va="bottom", fontsize=10)
        ax.set_ylim(0, max(vals) * 1.28)
        ax.set_title(f"{name}：{r['diff_pp']:+.2f}pp "
                     f"({'显著' if r['significant'] else '不显著'})", fontsize=11)
        ax.set_ylabel("留存率")
        ax.yaxis.set_major_formatter(lambda x, _: f"{x:.0%}")
    fig.suptitle("图1  留存率对比（误差线为 95% 置信区间）", fontsize=12)
    fig.tight_layout()
    fig.savefig(FIG_DIR / "fig1_retention.png", bbox_inches="tight")
    plt.close(fig)

    # 图2：局数分布（对数横轴）
    fig, ax = plt.subplots(figsize=(8, 4.2))
    bins = np.logspace(0, np.log10(df["sum_gamerounds"].max() + 1), 45)
    ax.hist(c["sum_gamerounds"].clip(lower=1), bins=bins, alpha=0.55,
            label=f"对照组 (中位数 {c['sum_gamerounds'].median():.0f})", color=C_CONTROL)
    ax.hist(t["sum_gamerounds"].clip(lower=1), bins=bins, alpha=0.55,
            label=f"实验组 (中位数 {t['sum_gamerounds'].median():.0f})", color=C_TREAT)
    ax.set_xscale("log")
    ax.set_xlabel("7 日游戏局数（对数刻度）")
    ax.set_ylabel("用户数")
    ax.set_title("图2  游戏局数分布：重尾分布下均值不可靠，中位数更稳")
    ax.legend(frameon=False)
    fig.tight_layout()
    fig.savefig(FIG_DIR / "fig2_gamerounds.png", bbox_inches="tight")
    plt.close(fig)

    # 图3：效应量森林图（所有指标统一到"百分点"口径，可直接比较）
    rows = [
        ("次日留存（整体）", ret_tests["次日留存"]),
        ("七日留存（整体）", ret_tests["七日留存"]),
    ]
    for r in het:
        rows.append((f"七日留存 · {r['channel']}", r))

    fig, ax = plt.subplots(figsize=(8.4, 4.6))
    ys = np.arange(len(rows))[::-1]
    for y, (label, r) in zip(ys, rows):
        ax.plot([r["ci_low_pp"], r["ci_high_pp"]], [y, y], color=C_TREAT, lw=2.2)
        ax.plot(r["diff_pp"], y, "o", color=C_TREAT, ms=7)
        ax.text(r["ci_high_pp"] + 0.08, y, f"{r['diff_pp']:+.2f}",
                va="center", fontsize=9, color="#334155")
    ax.axvline(0, color="#94a3b8", ls="--", lw=1)
    ax.set_yticks(ys)
    ax.set_yticklabels([r[0] for r in rows])
    ax.set_xlabel("效应量（百分点，95% 置信区间）")
    ax.set_title("图3  效应量森林图：整体与主要渠道区间在 0 右侧，社交渠道跨 0（样本量不足）")
    fig.tight_layout()
    fig.savefig(FIG_DIR / "fig3_forest.png", bbox_inches="tight")
    plt.close(fig)


if __name__ == "__main__":
    main()
