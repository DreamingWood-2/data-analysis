"""
A/B 实验核心统计工具。

设计原则：每个函数只做一件事，返回 dict，方便在报告里直接引用字段。
所有结论都附带置信区间，不只报 p 值——这是产品岗做实验分析的基本素养。

函数清单
--------
sample_size_two_proportions  两组比例指标所需样本量（Fleiss 公式）
mde_for_sample               给定样本量能检测到的最小效应
srm_test                     分流比例校验（Sample Ratio Mismatch）
two_proportion_test          两比例 z 检验 + 差值置信区间 + 相对提升
continuous_test              连续指标 Welch t 检验 + Bootstrap 置信区间
correct_pvalues              多重比较校正（Bonferroni / BH）
fmt_p                        p 值格式化（避免出现 p=0.0000 这种外行写法）
"""

from __future__ import annotations

from typing import Iterable

import numpy as np
from scipy import stats
from statsmodels.stats.multitest import multipletests
from statsmodels.stats.proportion import confint_proportions_2indep, proportions_ztest


# --------------------------------------------------------------------------- #
# 样本量与检验力
# --------------------------------------------------------------------------- #
def sample_size_two_proportions(
    p_control: float,
    mde_abs: float,
    alpha: float = 0.05,
    power: float = 0.80,
) -> int:
    """计算两组比例检验中每组所需的最小样本量。

    使用 Fleiss 公式（比 Cohen's h 更精确，适用于比例指标）：
        n = [z_{1-α/2}·√(2·p̄(1-p̄)) + z_{power}·√(p1(1-p1)+p2(1-p2))]² / (p1-p2)²

    Args:
        p_control: 对照组基线比例，例如 0.4423
        mde_abs: 希望检测到的最小绝对提升，例如 0.01 表示 1 个百分点
    """
    p_treat = p_control + mde_abs
    p_bar = (p_control + p_treat) / 2
    z_a = stats.norm.ppf(1 - alpha / 2)
    z_b = stats.norm.ppf(power)
    numerator = (
        z_a * np.sqrt(2 * p_bar * (1 - p_bar))
        + z_b * np.sqrt(p_control * (1 - p_control) + p_treat * (1 - p_treat))
    ) ** 2
    return int(np.ceil(numerator / mde_abs**2))


def mde_for_sample(
    n_per_group: int,
    p_control: float,
    alpha: float = 0.05,
    power: float = 0.80,
) -> float:
    """反过来问：现有样本量最多只能检测到多大的效应？

    用于回答"我这个实验到底够不够灵敏"，比只看 p 值更有信息量。
    """
    from scipy.optimize import brentq

    f = lambda mde: sample_size_two_proportions(p_control, mde, alpha, power) - n_per_group
    # 搜索区间：效应从极小到 20pp
    return float(brentq(f, 1e-5, 0.20))


# --------------------------------------------------------------------------- #
# 分流质量
# --------------------------------------------------------------------------- #
def srm_test(
    n_control: int,
    n_treat: int,
    expected_ratio: float = 0.5,
    alpha: float = 0.001,
) -> dict:
    """Sample Ratio Mismatch 检验：实际分流比例是否符合预期。

    注意 α 用 0.001 而不是 0.05：SRM 是"数据可信度的前提"，
    误报代价很高（一旦判定 SRM，整个实验结论都要作废），
    所以业界惯例是卡得很严。
    """
    obs = np.array([n_control, n_treat], dtype=float)
    total = obs.sum()
    exp = np.array([total * expected_ratio, total * (1 - expected_ratio)])
    chi2, p = stats.chisquare(obs, exp)
    return {
        "n_control": int(n_control),
        "n_treat": int(n_treat),
        "actual_ratio": float(n_control / total),
        "expected_ratio": expected_ratio,
        "chi2": float(chi2),
        "p_value": float(p),
        "alpha": alpha,
        "passed": bool(p > alpha),
    }


# --------------------------------------------------------------------------- #
# 效应检验
# --------------------------------------------------------------------------- #
def two_proportion_test(
    x_control: int,
    n_control: int,
    x_treat: int,
    n_treat: int,
    alpha: float = 0.05,
) -> dict:
    """两比例 z 检验（双尾），并给出差值置信区间与相对提升。"""
    count = np.array([x_treat, x_control])
    nobs = np.array([n_treat, n_control])
    stat, p = proportions_ztest(count, nobs, alternative="two-sided")

    p_c = x_control / n_control
    p_t = x_treat / n_treat
    diff = p_t - p_c
    ci_low, ci_high = confint_proportions_2indep(
        x_treat, n_treat, x_control, n_control, method="wald"
    )

    se = np.sqrt(p_c * (1 - p_c) / n_control + p_t * (1 - p_t) / n_treat)
    return {
        "p_control": float(p_c),
        "p_treat": float(p_t),
        "diff_pp": float(diff * 100),          # 绝对提升，百分点
        "rel_lift_pct": float(diff / p_c * 100),  # 相对提升，%
        "z": float(stat),
        "p_value": float(p),
        "ci_low_pp": float(ci_low * 100),
        "ci_high_pp": float(ci_high * 100),
        "se_pp": float(se * 100),
        "significant": bool(p < alpha),
    }


def continuous_test(
    y_control: np.ndarray,
    y_treat: np.ndarray,
    alpha: float = 0.05,
    n_boot: int = 2000,
    seed: int = 42,
) -> dict:
    """连续指标检验：Welch t 检验（不假设等方差）+ Bootstrap 差值置信区间。

    同时给出均值差与中位数差：游戏局数这类重尾指标，
    均值会被极端值拽着走，中位数往往更能代表"典型用户"。
    """
    y_control = np.asarray(y_control, dtype=float)
    y_treat = np.asarray(y_treat, dtype=float)

    t_stat, p = stats.ttest_ind(y_treat, y_control, equal_var=False)

    diff = y_treat.mean() - y_control.mean()

    # Bootstrap：重尾分布下比正态近似更稳
    rng = np.random.default_rng(seed)
    boot = np.empty(n_boot)
    for i in range(n_boot):
        bc = rng.choice(y_control, size=len(y_control), replace=True)
        bt = rng.choice(y_treat, size=len(y_treat), replace=True)
        boot[i] = bt.mean() - bc.mean()
    ci_low, ci_high = np.percentile(boot, [2.5, 97.5])

    # Cohen's d（合并标准差）
    pooled = np.sqrt(
        (y_control.var(ddof=1) + y_treat.var(ddof=1)) / 2
    )
    d = diff / pooled if pooled > 0 else np.nan

    return {
        "mean_control": float(y_control.mean()),
        "mean_treat": float(y_treat.mean()),
        "median_control": float(np.median(y_control)),
        "median_treat": float(np.median(y_treat)),
        "diff": float(diff),
        "diff_pct": float(diff / y_control.mean() * 100),
        "ci_low": float(ci_low),
        "ci_high": float(ci_high),
        "t": float(t_stat),
        "p_value": float(p),
        "cohens_d": float(d),
        "significant": bool(p < alpha),
    }


# --------------------------------------------------------------------------- #
# 多重比较
# --------------------------------------------------------------------------- #
def correct_pvalues(
    p_values: Iterable[float],
    labels: Iterable[str],
    method: str = "bonferroni",
    alpha: float = 0.05,
) -> list[dict]:
    """多重比较校正。

    - bonferroni：最保守，把 α 除以检验次数，适合指标少、要严格控制假阳性
    - fdr_bh：控制错误发现率，指标多时更常用，比 Bonferroni 温和

    看多个指标时如果直接按 0.05 逐个判定，假阳性概率会迅速膨胀：
    看 5 个指标，全都不显著却至少误判一个显著的概率接近 23%。
    """
    p_values = list(p_values)
    labels = list(labels)
    reject, p_adj, _, _ = multipletests(p_values, alpha=alpha, method=method)
    out = []
    for lab, p_raw, p_c, rej in zip(labels, p_values, p_adj, reject):
        out.append(
            {
                "metric": lab,
                "p_raw": float(p_raw),
                "p_adjusted": float(p_c),
                "significant_after_correction": bool(rej),
            }
        )
    return out


# --------------------------------------------------------------------------- #
# 展示辅助
# --------------------------------------------------------------------------- #
def fmt_p(p: float) -> str:
    """p 值格式化：小于 0.001 就写 p<0.001，不要写成 p=0.0000。"""
    if p < 0.001:
        return "p<0.001"
    return f"p={p:.4f}"


def describe_groups(df, group_col: str, metrics: dict) -> object:
    """按组汇总指标，返回 DataFrame，方便直接打印或写进报告。"""
    import pandas as pd

    rows = []
    for name, col in metrics.items():
        agg = df.groupby(group_col)[col].agg(["size", "mean", "median"]).round(4)
        agg = agg.rename_axis("组别").reset_index()
        agg.insert(1, "指标", name)
        rows.append(agg)
    return pd.concat(rows, ignore_index=True)
