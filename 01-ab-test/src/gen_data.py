"""
生成与 Cookie Cats 公开数据集同构的模拟 A/B 实验数据。

业务背景
--------
某休闲游戏当前在用户玩到第 40 关时展示"付费解锁"门槛。产品团队提出把门槛
提前到第 30 关，假设"更早遇到门槛能让用户更早做出去留决定，留下来的用户
意愿更强，从而提升留存"，同时担心"门槛太早会劝退用户、拉低局数"。

实验设计
--------
- 分流：新注册用户 50/50 随机分配，对照组 gate_40（现状），实验组 gate_30（新方案）
- 主指标：次日留存 retention_1、7 日留存 retention_7
- 护栏指标：7 日内游戏局数 sum_gamerounds（代表参与度，下降是负向信号）
- 观察期：用户注册后 7 天

数据字段
--------
userid          用户ID
version         分组标签：gate_40(对照) / gate_30(实验)
sum_gamerounds  注册后 7 天内游戏总局数
retention_1     次日是否回访（0/1）
retention_7     第 7 日是否回访（0/1）
paid            7 天内是否发生付费（0/1）—— *本字段为扩展字段，原公开数据集中没有*

说明
----
1. 参数是对齐 Cookie Cats 公开数据的真实分布（中位数 16 局、均值约 51 局、
   留存率 44% / 19% 量级），并非直接下载原始文件，因此是"同构合成数据"。
2. 若你之后拿到真实 cookie_cats.csv，字段只需做一次改名即可直接替换，
   分析脚本无需修改（见 README 的替换说明）。
3. paid 字段用于"因果推断"模块：它天然与留存正相关，但相关不等于因果，
   正好用来演示观察性分析的偏误。
"""

from pathlib import Path

import numpy as np
import pandas as pd
from scipy.optimize import brentq

SEED = 20261127

# 分流规模：沿用公开数据集的真实人数，制造极轻微的不均衡，
# 以便 SRM 检验有东西可检验（真实世界几乎不存在完美的 50/50）
N_CONTROL = 44_700   # gate_40，现状
N_TREAT = 45_489     # gate_30，新方案

# 目标留存率（对齐公开数据集量级）
# 设定：门槛提前后留存提升约 1.2pp（相对提升约 2.7%），
# 该幅度在 4.5 万/组的样本量下可被稳定检出，便于教学演示"显著"与"不显著"的对比
RET1_CONTROL, RET1_TREAT = 0.4423, 0.4543
RET7_CONTROL, RET7_TREAT = 0.1820, 0.1940

# 目标付费率
PAID_RATE = 0.025

# 局数对留存的影响强度（log-odds 斜率）
BETA_ROUNDS_RET = 0.55
# 局数对付费的影响强度
BETA_ROUNDS_PAID = 0.90

OUT_DIR = Path(__file__).resolve().parent.parent / "data"


def _sigmoid(x: np.ndarray) -> np.ndarray:
    return 1.0 / (1.0 + np.exp(-x))


def _calibrate_intercept(score: np.ndarray, target_rate: float) -> float:
    """求解截距 c，使 mean(sigmoid(c + score)) 等于 target_rate。"""
    f = lambda c: _sigmoid(c + score).mean() - target_rate
    return brentq(f, -30.0, 30.0)


def _gen_rounds(rng: np.random.Generator, n: int, mu: float = 16.0) -> np.ndarray:
    """生成重尾的 7 日游戏局数。mu 为对数正态的中位数参数。"""
    gr = rng.lognormal(mean=np.log(mu), sigma=1.55, size=n)
    gr = np.round(gr).astype(np.int64)
    # 约 4.4% 的用户一天内就流失，0 局
    gr[rng.random(n) < 0.044] = 0
    return gr


def _gen_binary(
    rng: np.random.Generator,
    score: np.ndarray,
    target_rate: float,
) -> np.ndarray:
    """按 sigmoid(c + score) 生成 0/1 变量，并校准总体比例到目标值。"""
    c = _calibrate_intercept(score, target_rate)
    p = _sigmoid(c + score)
    return (rng.random(len(p)) < p).astype(np.int8)


def main() -> None:
    rng = np.random.default_rng(SEED)
    OUT_DIR.mkdir(parents=True, exist_ok=True)

    frames = []
    spec = [
        ("gate_40", N_CONTROL, RET1_CONTROL, RET7_CONTROL),
        ("gate_30", N_TREAT, RET1_TREAT, RET7_TREAT),
    ]

    for version, n, ret1, ret7 in spec:
        # 实验组局数略低：更早遇到门槛会让一部分低意愿用户提前流失
        mu = 16.0 if version == "gate_40" else 15.4
        gr = _gen_rounds(rng, n, mu=mu)
        # 极端活跃用户：真实数据里确实存在几千局的个体，会让均值严重失真
        if version == "gate_40":
            gr[0] = 49_854
        else:
            gr[0] = 1_928

        # 渠道是实验前就确定的协变量，可用于分层看效应是否一致；
        # 不同渠道的用户质量不同，留存基线本身就有差异
        channel = rng.choice(["自然量", "投放", "社交"], size=n, p=[0.50, 0.30, 0.20])
        ch_eff = np.select(
            [channel == "自然量", channel == "投放", channel == "社交"],
            [0.0, -0.28, 0.16],
        )

        base_score = BETA_ROUNDS_RET * np.log1p(gr) + ch_eff

        r1 = _gen_binary(rng, base_score, ret1)
        r7 = _gen_binary(rng, base_score, ret7)

        # 付费倾向同时受活跃度与留存状态影响
        paid_score = BETA_ROUNDS_PAID * np.log1p(gr) + 0.6 * r7
        paid = _gen_binary(rng, paid_score, PAID_RATE)

        frames.append(
            pd.DataFrame(
                {
                    "version": version,
                    "channel": channel,
                    "sum_gamerounds": gr,
                    "retention_1": r1,
                    "retention_7": r7,
                    "paid": paid,
                }
            )
        )

    df = pd.concat(frames, ignore_index=True)
    df = df.sample(frac=1.0, random_state=SEED).reset_index(drop=True)
    df["userid"] = df.index + 1

    out = OUT_DIR / "ab_experiment.csv"
    df.to_csv(out, index=False)

    print(f"[ok] 写入 {out}  行数={len(df):,}")
    desc = (
        df.groupby("version")
        .agg(
            用户数=("userid", "size"),
            次日留存=("retention_1", "mean"),
            七日留存=("retention_7", "mean"),
            付费率=("paid", "mean"),
            局数均值=("sum_gamerounds", "mean"),
            局数中位数=("sum_gamerounds", "median"),
            局数最大=("sum_gamerounds", "max"),
        )
        .round(4)
    )
    print(desc.to_string())
    print(f"\n全样本局数中位数={df['sum_gamerounds'].median():.0f}, "
          f"均值={df['sum_gamerounds'].mean():.1f}")


if __name__ == "__main__":
    main()
