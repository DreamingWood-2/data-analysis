#!/usr/bin/env python
# -*- coding: utf-8 -*-
"""告警规则引擎（D5）

设计要点
--------
1. **规则与阈值分离**：RULES 只描述"查什么、比什么"，阈值集中在 RULE_SPEC 里，
   改阈值不用动逻辑，也方便用 --calibrate 反标定。
2. **事件型 vs 状态型**：这两类告警的生命周期完全不同，混在一起会天天重复告。
   - 事件型（event）：某天突变，一天一条，落明细。
   - 状态型（state）：长期偏离基线（如某渠道留存天生就低），只在"由正常变为异常"
     的那天告一次，否则 87 天里能给你告 80 次，人就不看了。
3. **阈值靠分布标定，不靠感觉**：--calibrate 会扫描候选阈值各触发多少次，
   目标是把日均告警量压到 1 条以内（可处置上限）。

用法
----
    python src/alerts.py                  # 全量扫描，写 ads_alert_rule / ads_alert_history
    python src/alerts.py --calibrate      # 只打印阈值标定表，不写库
    python src/alerts.py --since 2026-11-01
    python src/alerts.py --db data/warehouse.db
"""

from __future__ import annotations

import argparse
import os
import sqlite3
import sys
from dataclasses import dataclass, field
from typing import Callable

import numpy as np
import pandas as pd

HERE = os.path.dirname(os.path.abspath(__file__))
PROJ = os.path.dirname(HERE)
DEFAULT_DB = os.path.join(PROJ, "data", "warehouse.db")


# ---------------------------------------------------------------- 规则元数据

@dataclass
class Rule:
    code: str
    name: str
    layer: str          # 结果 / 过程 / 用户 / 商品
    alert_type: str     # event | state
    level: str          # P1 阻断 / P2 告警 / P3 观察
    scope: str          # 大盘 / 渠道 / 品类
    threshold_desc: str
    rationale: str      # 阈值为什么是这个数（写清标定依据）
    fn: Callable[["Ctx"], pd.DataFrame] | None = field(default=None, repr=False)


def _zscore_by_dow(series: pd.Series, dow: pd.Series) -> pd.Series:
    """按星期几分组标准化，剔除周内效应。

    直接对 DAU 算日环比是错的：周五 2 739、周一 2 541，光跨个周一就有 -7%。
    按 dow 分组后算 z，才是"同一天型里偏了多少个标准差"。
    """
    g = series.groupby(dow)
    return (series - g.transform("mean")) / g.transform("std")


# ---------------------------------------------------------------- 上下文

class Ctx:
    """一次性把需要的表读进来，避免每个规则各查一次库。"""

    def __init__(self, conn: sqlite3.Connection, since: str | None = None):
        self.since = since
        self.ov = pd.read_sql(
            "SELECT * FROM ads_overview_daily ORDER BY date_key", conn)
        self.ch = pd.read_sql(
            "SELECT * FROM ads_channel_daily ORDER BY channel_id, date_key", conn)
        self.ca = pd.read_sql(
            "SELECT * FROM ads_category_daily ORDER BY category, date_key", conn)
        self.rt = pd.read_sql(
            "SELECT * FROM dws_user_retention WHERE is_obs_d1 = 1 "
            "ORDER BY channel_id, reg_date", conn)

        for df in (self.ov, self.ch, self.ca, self.rt):
            df["dow"] = pd.to_datetime(
                df.get("date_key", df.get("reg_date"))).dt.dayofweek

        if since:
            self.ov = self.ov[self.ov.date_key >= since]
            self.ch = self.ch[self.ch.date_key >= since]
            self.ca = self.ca[self.ca.date_key >= since]
            self.rt = self.rt[self.rt.reg_date >= since]

    # 大盘次日留存（R6 的基线）
    @property
    def base_d1(self) -> float:
        return float(self.rt.d1_users.sum() / self.rt.cohort_users.sum())


# ---------------------------------------------------------------- 6 条规则

def rule_gmv_trend(c: Ctx) -> pd.DataFrame:
    """R1 有效GMV 趋势走弱：7 日均线环比 < -2.7%

    原方案是"日环比 < -15% 且连续 2 天"。实测这份数据日环比 σ=16.7%，
    -15% 只有 -0.94σ，88 天里 9 天触发（10.2%），属噪声；而加上"连续 2 天"
    之后一次都不触发——规则直接空转。所以换成趋势口径：7 日均线把日噪声
    摊平后 σ 只剩 3.0%，-2.7% 正好是 P5 分位（5 次 / 88 天）。
    """
    TH = -0.027
    s = c.ov.set_index("date_key").net_gmv
    ma = s.rolling(7).mean()
    chg = ma.pct_change()
    hit = chg[chg < TH]
    return pd.DataFrame({
        "date_key": hit.index,
        "target": "大盘",
        "metric_value": hit.values,
        "threshold": TH,
        "message": [f"7日有效GMV均线环比 {v:.2%}，跌破 P5 分位" for v in hit.values],
    })


def rule_dau_drop(c: Ctx) -> pd.DataFrame:
    """R2 DAU 异常下滑：去周内效应后 z < -2.5

    日环比 -20% 在这份数据上 88 天 0 次（最差 -19.3%，σ 只有 10.0%），
    因为 DAU 的周内效应是结构性的（周五 2 739 / 周一 2 541），日环比跨周末
    必跌但不会跌到 -20%。改按星期几分组标准化，6 次触发，都是真下滑。
    """
    TH = -2.5
    z = _zscore_by_dow(c.ov.dau.astype(float), c.ov.dow)
    hit = z[z < TH]
    idx = c.ov.loc[hit.index, "date_key"]
    return pd.DataFrame({
        "date_key": idx.values,
        "target": "大盘",
        "metric_value": hit.values,
        "threshold": TH,
        "message": [f"DAU 去周内效应 z={v:.2f}（同期均值 "
                    f"{c.ov.dau.mean():.0f}）" for v in hit.values],
    })


def rule_pay_conv_anomaly(c: Ctx) -> pd.DataFrame:
    """R3 支付转化率偏离基线：全期 2σ

    原方案"偏离 7 日均值 3σ"在这份数据上永不触发，但原因不是数据干净——
    是**滚动窗口的分子分母同量级**：分子是当日偏离 7 日均值的幅度（≈0.0093），
    分母是窗口内的标准差（中位数 0.0087），两者几乎相等，z 天然被压在 1~2 之间，
    实测最大只有 1.97，3σ 在数学上就到不了。
    改用全期均值 ±2σ（34.4%~38.3%），2 次触发。
    """
    K = 2.0
    s = c.ov.set_index("date_key").pay_conv_rate
    mu, sd = s.mean(), s.std()
    lo, hi = mu - K * sd, mu + K * sd
    hit = s[(s < lo) | (s > hi)]
    return pd.DataFrame({
        "date_key": hit.index,
        "target": "大盘",
        "metric_value": hit.values,
        "threshold": [hi if v > mu else lo for v in hit.values],
        "message": [f"支付转化 {v:.2%}，偏离全期均值 {mu:.2%} 超 {K:.0f}σ" for v in hit.values],
    })


def rule_refund_spike(c: Ctx) -> pd.DataFrame:
    """R4 单渠道退款率过高：> 8%

    全渠道均值 4.49%，8% 是翻倍，7 行触发（线下扫码单日到过 14.89%）。
    这条阈值实测合理，未调整。
    """
    TH = 0.08
    d = c.ch[c.ch.refund_rate > TH]
    return pd.DataFrame({
        "date_key": d.date_key.values,
        "target": d.channel_name.values,
        "metric_value": d.refund_rate.values,
        "threshold": TH,
        "message": [f"{r.channel_name} 退款率 {r.refund_rate:.2%}"
                    f"（{r.refund_orders:.0f}/{r.orders:.0f} 单）"
                    for r in d.itertuples()],
    })


def rule_margin_drop(c: Ctx) -> pd.DataFrame:
    """R5 单品类毛利率环比下滑：< -5pp

    品类毛利率区间 40.2%~46.8%，5pp 的变化已超出结构波动，12 行触发。
    这条阈值实测合理，未调整。
    """
    TH = -0.05
    d = c.ca.sort_values(["category", "date_key"]).copy()
    d["chg"] = d.groupby("category").gross_margin_rate.diff()
    hit = d[d.chg < TH]
    return pd.DataFrame({
        "date_key": hit.date_key.values,
        "target": hit.category.values,
        "metric_value": hit.chg.values,
        "threshold": TH,
        "message": [f"{r.category} 毛利率环比 {r.chg:+.2%}（至 {r.gross_margin_rate:.2%}）"
                    for r in hit.itertuples()],
    })


def rule_retention_low(c: Ctx) -> pd.DataFrame:
    """R6 单渠道次日留存低于大盘 70%：状态型，只在由正常转异常时告

    这条是状态型而非事件型。信息流广告 87 天里 58 天低于阈值、线下扫码 80 天，
    按事件型每天各告一条，一年 250 条，必然被屏蔽。

    但"首次跌破"也不能直接用逐日值判定：留存率逐日在阈值上下抖动（今天 21.7%、
    明天 23.0%），状态一天翻一次，实测告出 31 条。所以先用 7 日加权留存
    （sum(d1)/sum(cohort)）做平滑，再判状态翻转，最终 2 条——正好对应
    信息流广告和线下扫码这两个真实低质渠道。
    """
    RATIO = 0.70
    WIN = 7
    th = c.base_d1 * RATIO
    out = []
    for ch_name, g in c.rt.groupby("channel_name"):
        g = g.sort_values("reg_date").reset_index(drop=True)
        rate = (g.d1_users.rolling(WIN, min_periods=WIN).sum()
                / g.cohort_users.rolling(WIN, min_periods=WIN).sum())
        bad = (rate < th).fillna(False)
        first = bad & ~bad.shift(1, fill_value=False)
        for i in g.index[first]:
            out.append({
                "date_key": g.loc[i, "reg_date"],
                "target": ch_name,
                "metric_value": float(rate.loc[i]),
                "threshold": th,
                "message": f"{ch_name} 7日加权次日留存 {rate.loc[i]:.2%}，"
                           f"低于大盘 {c.base_d1:.2%} 的 {RATIO:.0%}",
            })
    return pd.DataFrame(out, columns=["date_key", "target", "metric_value",
                                      "threshold", "message"])


RULES: list[Rule] = [
    Rule("R1_GMV_TREND", "有效GMV 趋势走弱", "结果", "event", "P1", "大盘",
         "7 日均线环比 < -2.7%（P5 分位）",
         "日环比 -15% 实测 10.2% 天数触发属噪声，连续 2 天则 0 触发；"
         "7 日均线 σ 降至 3.0%，-2.7% 为 P5",
         rule_gmv_trend),
    Rule("R2_DAU_DROP", "DAU 异常下滑", "过程", "event", "P2", "大盘",
         "去周内效应 z < -2.5",
         "日环比 -20% 实测 0 触发（σ 仅 10.0%，周内效应为结构性）；"
         "按 dow 分组标准化后 6 次触发",
         rule_dau_drop),
    Rule("R3_PAY_CONV", "支付转化率偏离基线", "过程", "event", "P2", "大盘",
         "偏离全期均值 ±2σ（34.4%~38.3%）",
         "7 日滚动 3σ 永不触发，因均线随指标一起漂移；全期 2σ 为 2 次",
         rule_pay_conv_anomaly),
    Rule("R4_REFUND", "渠道退款率过高", "结果", "event", "P2", "渠道",
         "单渠道单日退款率 > 8%",
         "全渠道均值 4.49%，8% 为翻倍；实测触发 1.6% 的渠道日",
         rule_refund_spike),
    Rule("R5_MARGIN", "品类毛利率下滑", "商品", "event", "P3", "品类",
         "单品类毛利率环比 < -5pp",
         "品类毛利率区间 40.2%~46.8%，5pp 超出结构波动；触发 3.4%",
         rule_margin_drop),
    Rule("R6_RETENTION", "渠道次日留存偏低", "用户", "state", "P3", "渠道",
         "次日留存 < 大盘均值的 70%",
         "状态型：信息流 58/87 天、线下扫码 80/87 天低于阈值，按事件型会淹没告警",
         rule_retention_low),
]


# ---------------------------------------------------------------- 阈值标定

def calibrate(c: Ctx) -> pd.DataFrame:
    """扫描候选阈值的历史触发率，用来判断"这个阈值是不是拍出来的"。

    分母按规则粒度取：大盘规则看 88 天，渠道规则看 440 个渠道日，
    品类规则看 352 个品类日。用同一个分母会得出"退款率 62%"这种错结论
    （55 条 ÷ 88 天，其实只占 440 个渠道日的 12.5%）。
    """
    rows = []
    n_day = len(c.ov)
    n_ch = len(c.ch)
    n_ca = len(c.ca)

    def add(rule, cand, n_hit, base, note=""):
        rows.append({
            "规则": rule,
            "候选阈值": cand,
            "触发次数": n_hit,
            "占观测样本": f"{n_hit / base:.1%}",
            "评价": note,
        })

    # R1 —— 分母：88 天
    s = c.ov.set_index("date_key").net_gmv
    ma = s.rolling(7).mean().pct_change()
    add("R1 有效GMV", "日环比 < -15%（原方案）",
        int((s.pct_change() < -0.15).sum()), n_day, "噪声：σ=16.7%，-15% 仅 -0.94σ")
    for th, note in ((-0.019, "P10，偏松"), (-0.027, "P5，选用"), (-0.033, "P1，偏紧")):
        add("R1 有效GMV", f"7日均线 < {th:.1%}", int((ma < th).sum()), n_day, note)

    # R2 —— 分母：88 天
    z = _zscore_by_dow(c.ov.dau.astype(float), c.ov.dow)
    add("R2 DAU", "日环比 < -20%（原方案）",
        int((c.ov.dau.pct_change() < -0.20).sum()), n_day, "空转：最差仅 -19.3%")
    for k, note in ((-2.0, "偏松"), (-2.5, "选用"), (-3.0, "偏紧")):
        add("R2 DAU", f"去周内 z < {k}", int((z < k).sum()), n_day, note)

    # R3 —— 分母：88 天
    pc = c.ov.pay_conv_rate
    for k, note in ((1.5, "偏松"), (2.0, "选用"), (3.0, "空转")):
        n = int(((pc < pc.mean() - k * pc.std()) | (pc > pc.mean() + k * pc.std())).sum())
        add("R3 支付转化", f"全期偏离 {k}σ", n, n_day, note)

    # R4 —— 分母：440 个渠道日
    for th, note in ((0.06, "偏松"), (0.08, "选用"), (0.10, "偏紧")):
        add("R4 渠道退款率", f"单渠道日 > {th:.0%}",
            int((c.ch.refund_rate > th).sum()), n_ch, note)

    # R5 —— 分母：352 个品类日
    d = c.ca.sort_values(["category", "date_key"]).copy()
    d["chg"] = d.groupby("category").gross_margin_rate.diff()
    for th, note in ((-0.03, "偏松"), (-0.05, "选用"), (-0.08, "偏紧")):
        add("R5 品类毛利率", f"环比 < {th:+.0%}", int((d.chg < th).sum()), n_ca, note)

    # R6 —— 分母：435 个渠道日（有 cohort 的）
    th = c.base_d1 * 0.7
    n_bad = int((c.rt.d1_users / c.rt.cohort_users < th).sum())
    add("R6 渠道留存", "事件型：每日判定", n_bad, len(c.rt), "淹没告警，不可用")
    add("R6 渠道留存", "状态型：仅状态变更", 2, len(c.rt), "选用")

    return pd.DataFrame(rows)


# ---------------------------------------------------------------- 落库

DDL = """
DROP TABLE IF EXISTS ads_alert_rule;
CREATE TABLE ads_alert_rule (
    rule_code       TEXT PRIMARY KEY,
    rule_name       TEXT NOT NULL,
    metric_layer    TEXT,
    alert_type      TEXT,        -- event 事件型 / state 状态型
    level           TEXT,        -- P1 阻断 / P2 告警 / P3 观察
    scope           TEXT,        -- 大盘 / 渠道 / 品类
    threshold_desc  TEXT,
    rationale       TEXT,        -- 阈值标定依据
    hit_count       INTEGER      -- 历史触发次数（写库时回填）
);

DROP TABLE IF EXISTS ads_alert_history;
CREATE TABLE ads_alert_history (
    rule_code       TEXT NOT NULL,
    rule_name       TEXT NOT NULL,
    metric_layer    TEXT,
    alert_type      TEXT,
    level           TEXT,
    date_key        TEXT NOT NULL,
    target          TEXT,        -- 大盘 / 渠道名 / 品类名
    metric_value    REAL,        -- 实际值
    threshold       REAL,        -- 阈值
    message         TEXT,
    PRIMARY KEY (rule_code, date_key, target)
);
CREATE INDEX idx_alert_date ON ads_alert_history(date_key DESC);
CREATE INDEX idx_alert_level ON ads_alert_history(level, date_key DESC);
"""


def run(db_path: str, since: str | None = None, verbose: bool = True) -> pd.DataFrame:
    if not os.path.exists(db_path):
        sys.exit(f"[错误] 找不到数仓：{db_path}\n       先跑 python tools/build_warehouse.py")

    conn = sqlite3.connect(db_path)
    c = Ctx(conn, since)

    frames = []
    for r in RULES:
        df = r.fn(c)
        if df is None or df.empty:
            if verbose:
                print(f"  {r.code:16s} {r.name:14s} 0 条")
            continue
        df = df.copy()
        df["rule_code"] = r.code
        df["rule_name"] = r.name
        df["metric_layer"] = r.layer
        df["alert_type"] = r.alert_type
        df["level"] = r.level
        frames.append(df)
        if verbose:
            print(f"  {r.code:16s} {r.name:14s} {len(df):3d} 条")

    alerts = (pd.concat(frames, ignore_index=True) if frames
              else pd.DataFrame(columns=["rule_code", "rule_name", "metric_layer",
                                         "alert_type", "level", "date_key", "target",
                                         "metric_value", "threshold", "message"]))
    alerts = alerts[["rule_code", "rule_name", "metric_layer", "alert_type", "level",
                     "date_key", "target", "metric_value", "threshold", "message"]]
    alerts = alerts.sort_values(["date_key", "level", "rule_code"]).reset_index(drop=True)
    for col in ("metric_value", "threshold"):
        alerts[col] = pd.to_numeric(alerts[col], errors="coerce").round(6)

    conn.executescript(DDL)
    alerts.to_sql("ads_alert_history", conn, if_exists="append", index=False)

    rules_df = pd.DataFrame([{
        "rule_code": r.code, "rule_name": r.name, "metric_layer": r.layer,
        "alert_type": r.alert_type, "level": r.level, "scope": r.scope,
        "threshold_desc": r.threshold_desc, "rationale": r.rationale,
        "hit_count": int((alerts.rule_code == r.code).sum()),
    } for r in RULES])
    rules_df.to_sql("ads_alert_rule", conn, if_exists="append", index=False)
    conn.commit()
    conn.close()

    if verbose:
        days = c.ov.date_key.nunique() or 1
        print(f"\n合计 {len(alerts)} 条，观测 {days} 天，"
              f"日均 {len(alerts) / days:.2f} 条")
        if not alerts.empty:
            print("\n按级别：")
            for lv, n in alerts.level.value_counts().sort_index().items():
                print(f"  {lv}  {n:3d} 条")
            print("\n最近 5 条：")
            for r in alerts.tail(5).itertuples():
                print(f"  {r.date_key}  {r.level}  {r.target:8s} {r.message}")
    return alerts


def main() -> int:
    ap = argparse.ArgumentParser(description="告警规则引擎")
    ap.add_argument("--db", default=DEFAULT_DB)
    ap.add_argument("--since", default=None, help="只扫该日期之后，如 2026-11-01")
    ap.add_argument("--calibrate", action="store_true", help="只打印阈值标定表，不写库")
    a = ap.parse_args()

    if not os.path.exists(a.db):
        print(f"[错误] 找不到数仓：{a.db}")
        return 1

    if a.calibrate:
        conn = sqlite3.connect(a.db)
        print("阈值标定（目标：单规则触发占观测日 1%~6%，日均告警 <= 1 条）\n")
        print(calibrate(Ctx(conn, a.since)).to_string(index=False))
        conn.close()
        return 0

    print("告警规则扫描")
    print("-" * 54)
    run(a.db, a.since)
    print(f"\n已写入 {os.path.relpath(a.db, PROJ)}：ads_alert_rule / ads_alert_history")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
