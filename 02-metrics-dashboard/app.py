#!/usr/bin/env python
# -*- coding: utf-8 -*-
"""电商经营指标看板（D4）

四个视图 + 一个告警中心，全部只读 ADS / DWS 层，不碰明细表。

    有效GMV 3,013.60 万 · 12 项指标

数据源（自动选，见 resolve_db）：
    data/warehouse.db 完整数仓 1.2 GB（本地构建）
    deploy/serve.db   精简库 2.6 MB（随仓库提交，公网部署用）

启动：
    python tools/build_warehouse.py     # 首次或重建
    python src/alerts.py                # 生成告警（可选，缺表时看板自动降级）
    streamlit run app.py

设计取舍
--------
1. **比值指标一律用"分子和÷分母和"**，不用"日均值再平均"。后者会让小店权重
   和大店一样，是报表对不上的头号原因。
2. **大盘只用 ads_overview_daily**。渠道表按渠道相加会重复计人（一个用户一天
   可能从两个渠道进来），口径争议第 6 条。
3. **归因用 ARPPU 而不是 AOV**：DAU × 支付转化率 × ARPPU = 有效GMV 严格成立，
   换成 AOV 会漏掉"一人多单"（这份数据订单/买家 = 1.42）。
"""

from __future__ import annotations

import os
import sqlite3

import numpy as np
import pandas as pd
import plotly.express as px
import plotly.graph_objects as go
import streamlit as st

HERE = os.path.dirname(os.path.abspath(__file__))


def resolve_db() -> tuple[str, str]:
    """按优先级选数据源，返回 (路径, 人读名字)。

    1. `WAREHOUSE_DB` 环境变量 —— 部署、测试或数据放在别处时显式指定
    2. `data/warehouse.db`    —— 本地完整数仓（构建产物，1.2 GB，不入库）
    3. `deploy/serve.db`      —— 仓库内置精简库（仅 DWS/ADS，2.6 MB）

    第 3 条是给公网部署用的。看板只读汇总层，那 284 万条明细一条都不需要，
    所以没必要把 1.2 GB 传上去——既慢，也会顶到托管平台的内存上限。
    """
    cands: list[tuple[str, str]] = []
    env = os.environ.get("WAREHOUSE_DB", "").strip()
    if env:
        cands.append((env if os.path.isabs(env) else os.path.join(HERE, env),
                      f"{os.path.basename(env)}（环境变量）"))
    cands += [
        (os.path.join(HERE, "data", "warehouse.db"), "data/warehouse.db（完整数仓）"),
        (os.path.join(HERE, "deploy", "serve.db"), "deploy/serve.db（精简库）"),
    ]
    tried = []
    for path, label in cands:
        tried.append(label)
        if os.path.exists(path):
            return path, label
    st.error("找不到任何数据源，已尝试：\n\n"
             + "\n".join(f"- `{t}`" for t in tried)
             + "\n\n本地首次运行：\n\n```bash\npython src/gen_data.py\n"
               "python tools/build_warehouse.py\npython tools/export_serve_db.py\n```\n\n"
               "或用 `WAREHOUSE_DB=/path/to/warehouse.db streamlit run app.py` 指定。")
    st.stop()


DB, DB_LABEL = resolve_db()

# ------------------------------------------------------------------ 全局样式

st.set_page_config(page_title="电商经营指标看板", page_icon="📈", layout="wide")

# 六列 KPI 在 1280–1400 宽的笔记本上一行放不下，默认 2.25rem 会被省略号截成
# 「1,055.5…」。收一档字号 + 收紧行高，保证金额这类最长值完整显示。
st.markdown(
    """<style>
    [data-testid="stMetricValue"] { font-size: 1.55rem; line-height: 1.3; }
    [data-testid="stMetricLabel"] { font-size: 0.82rem; }
    [data-testid="stMetricDelta"] { font-size: 0.8rem; }
    </style>""",
    unsafe_allow_html=True,
)

C_MAIN, C_WARN, C_BAD, C_OK = "#2563eb", "#f59e0b", "#dc2626", "#16a34a"
C_MUTED, GRID, TEXT = "#94a3b8", "#e8ecf1", "#334155"
PALETTE = ["#2563eb", "#f59e0b", "#16a34a", "#dc2626", "#7c3aed", "#0891b2"]
FONT = "PingFang SC, Hiragino Sans GB, Microsoft YaHei, Arial, sans-serif"


def style(fig, h: int = 300, unified: bool = True):
    fig.update_layout(
        font=dict(family=FONT, size=12, color=TEXT),
        height=h,
        margin=dict(l=8, r=8, t=8, b=8),
        plot_bgcolor="white",
        paper_bgcolor="white",
        hovermode="x unified" if unified else "closest",
        legend=dict(orientation="h", yanchor="bottom", y=1.0, x=0, font=dict(size=11)),
        colorway=PALETTE,
    )
    fig.update_xaxes(showgrid=False, linecolor=GRID, tickfont=dict(size=11))
    fig.update_yaxes(showgrid=True, gridcolor=GRID, zeroline=False, tickfont=dict(size=11))
    return fig


def yuan(v: float) -> str:
    """把金额压成中文习惯的单位。"""
    if v is None or pd.isna(v):
        return "—"
    if abs(v) >= 1e8:
        return f"{v / 1e8:.2f} 亿"
    if abs(v) >= 1e4:
        return f"{v / 1e4:,.1f} 万"
    return f"{v:,.0f}"


def pct(v: float, nd: int = 2) -> str:
    return "—" if v is None or pd.isna(v) else f"{v * 100:.{nd}f}%"


# ------------------------------------------------------------------ 数据层

@st.cache_data(show_spinner="读取数仓…")
def load(mtime: float) -> dict[str, pd.DataFrame]:
    """mtime 作为缓存键：重建数仓后自动失效，不用手动清缓存。"""
    conn = sqlite3.connect(f"file:{DB}?mode=ro", uri=True)
    want = ["ads_overview_daily", "ads_channel_daily", "ads_category_daily",
            "ads_product_health", "ads_metric_summary", "dws_user_retention",
            "dws_user_repurchase", "ads_alert_history", "ads_alert_rule"]
    out = {}
    for t in want:
        try:
            out[t] = pd.read_sql(f"SELECT * FROM {t}", conn)
        except Exception:
            out[t] = pd.DataFrame()          # 告警表未生成时降级
    conn.close()
    for k in ("ads_overview_daily", "ads_channel_daily", "ads_category_daily"):
        if not out[k].empty:
            out[k]["d"] = pd.to_datetime(out[k].date_key)
    if not out["dws_user_retention"].empty:
        out["dws_user_retention"]["d"] = pd.to_datetime(out["dws_user_retention"].reg_date)
    if not out["dws_user_repurchase"].empty:
        out["dws_user_repurchase"]["d"] = pd.to_datetime(out["dws_user_repurchase"].first_date)
    if not out["ads_alert_history"].empty:
        out["ads_alert_history"]["d"] = pd.to_datetime(out["ads_alert_history"].date_key)
    return out


D = load(os.path.getmtime(DB))
ov, ch, ca = D["ads_overview_daily"], D["ads_channel_daily"], D["ads_category_daily"]
rt, rp, ph = D["dws_user_retention"], D["dws_user_repurchase"], D["ads_product_health"]
AL, AR = D["ads_alert_history"], D["ads_alert_rule"]

if ov.empty:
    st.error("ADS 层为空，请先运行 `python tools/build_warehouse.py`。")
    st.stop()

d_min, d_max = ov.d.min().date(), ov.d.max().date()

# ------------------------------------------------------------------ 侧边栏

with st.sidebar:
    st.markdown("### 电商经营指标看板")
    st.caption(f"数仓 {len(ov)} 天 · {ov.date_key.min()} ~ {ov.date_key.max()}")
    page = st.radio("视图", ["① 大盘总览", "② 渠道对比", "③ 品类与商品",
                             "④ 留存与复购", "⑤ 告警中心"],
                    label_visibility="collapsed")
    st.divider()
    # 默认看最近 30 天：全区间当默认值时，"环比上一期"没有对照期，指标卡全是空的
    default_start = max(d_min, (ov.d.max() - pd.Timedelta(days=29)).date())
    rng = st.date_input("日期范围", value=(default_start, d_max),
                        min_value=d_min, max_value=d_max, format="YYYY-MM-DD")
    if isinstance(rng, (list, tuple)) and len(rng) == 2:
        s_date, e_date = rng
    else:
        s_date, e_date = d_min, d_max
    st.divider()
    with st.expander("口径说明"):
        st.markdown(
            "- **有效GMV** 只算 `status=paid`，退款/取消剔除\n"
            "- **DAU** 按日去重后取均值，不是累计去重\n"
            "- **支付转化** 日度按人数算（36%），周期按去重买家算（69%），"
            "两个都对但别混报\n"
            "- **动销率** 用日均口径，30 日累计恒为 100% 已退化\n"
            "- 数据合成，种子 `SEED=20261127`，可完整复现")

    db_mb = os.path.getsize(DB) / 1048576
    st.caption(f"数据源 `{DB_LABEL}` · {db_mb:.1f} MB")

S, E = pd.Timestamp(s_date), pd.Timestamp(e_date)
NDAY = max((E - S).days + 1, 1)


def cut(df: pd.DataFrame, col: str = "d") -> pd.DataFrame:
    return df[(df[col] >= S) & (df[col] <= E)]


def prev(df: pd.DataFrame, col: str = "d") -> pd.DataFrame:
    return df[(df[col] >= S - pd.Timedelta(days=NDAY)) & (df[col] < S)]


def delta(now: float, before: float) -> str | None:
    # 注意：空区间的 Series.mean() 是 NaN，而 bool(nan) 为 True，
    # 只写 `if not before` 会让 NaN 漏过去，页面上就出现 "+nan%"
    if before is None or pd.isna(before) or before == 0 or pd.isna(now):
        return None
    return f"{(now - before) / abs(before) * 100:+.1f}%"


OV, OV_P = cut(ov), prev(ov)
CH, CH_P = cut(ch), prev(ch)
CA = cut(ca)

# 大盘口径：一律 sum(分子)/sum(分母)
g_now = OV.net_gmv.sum()
g_before = OV_P.net_gmv.sum()
ord_now = OV.valid_orders.sum()
aov_now = g_now / ord_now if ord_now else np.nan
con_now = OV.buyers.sum() / OV.dau.sum() if OV.dau.sum() else np.nan
con_before = OV_P.buyers.sum() / OV_P.dau.sum() if OV_P.dau.sum() else np.nan
mar_now = OV.gross_profit.sum() / g_now if g_now else np.nan
mar_before = (OV_P.gross_profit.sum() / OV_P.net_gmv.sum()) if OV_P.net_gmv.sum() else np.nan
ref_now = OV.refund_orders.sum() / OV.orders.sum() if OV.orders.sum() else np.nan
ref_before = (OV_P.refund_orders.sum() / OV_P.orders.sum()) if OV_P.orders.sum() else np.nan


# ------------------------------------------------------------------ ① 大盘总览

def page_overview():
    st.markdown("#### 大盘总览")
    st.caption(f"{s_date} ~ {e_date}（{NDAY} 天），环比对比前 {NDAY} 天同长度区间")

    # 区间内未处置的高级别告警
    if not AL.empty:
        hot = cut(AL[AL.level.isin(["P1", "P2"])])
        if not hot.empty:
            n1 = (hot.level == "P1").sum()
            n2 = (hot.level == "P2").sum()
            msg = f"本区间有 **{n1} 条 P1**、{n2} 条 P2 告警"
            if n1:
                msg += f"，最近一条：{hot[hot.level == 'P1'].iloc[-1].message}"
            st.warning(msg, icon="⚠️")

    c = st.columns(6)
    c[0].metric("有效GMV", yuan(g_now), delta(g_now, g_before))
    c[1].metric("有效订单", f"{ord_now:,}", delta(ord_now, OV_P.valid_orders.sum()))
    c[2].metric("AOV 客单价", f"{aov_now:,.0f} 元", delta(aov_now, g_before / OV_P.valid_orders.sum()
                                                          if OV_P.valid_orders.sum() else 0))
    c[3].metric("日均 DAU", f"{OV.dau.mean():,.0f}", delta(OV.dau.mean(), OV_P.dau.mean()))
    c[4].metric("支付转化率", pct(con_now), delta(con_now, con_before),
                help="人日加权：Σ日买家 ÷ Σ日DAU。周期去重口径另算（全周期 69.09%），"
                     "两个都对但不能混报——见 docs/指标字典.md 口径争议第 2 条")
    c[5].metric("毛利率", pct(mar_now), f"{(mar_now - mar_before) * 100:+.2f}pp"
                if not pd.isna(mar_before) else None)

    # ---- GMV 趋势 + 告警标记
    st.markdown("##### 趋势与告警位置")
    trend = ov[(ov.d >= S - pd.Timedelta(days=14)) & (ov.d <= E)].copy()
    trend["ma7"] = trend.net_gmv.rolling(7).mean()
    fig = go.Figure()
    fig.add_bar(x=trend.d, y=trend.net_gmv, name="有效GMV", marker_color="#c7d7f5",
                hovertemplate="%{y:,.0f} 元<extra></extra>")
    fig.add_scatter(x=trend.d, y=trend.ma7, name="7 日均线", mode="lines",
                    line=dict(color=C_MAIN, width=2.4),
                    hovertemplate="%{y:,.0f} 元<extra></extra>")
    if not AL.empty:
        p1 = AL[(AL.rule_code == "R1_GMV_TREND") & (AL.d <= E)]
        if not p1.empty:
            y = trend.set_index("d").ma7.reindex(pd.to_datetime(p1.date_key)).values
            fig.add_scatter(x=pd.to_datetime(p1.date_key), y=y, mode="markers",
                            name="P1 趋势告警", marker=dict(color=C_BAD, size=11,
                                                          symbol="triangle-down"),
                            hovertemplate="%{x|%m-%d} 趋势告警<extra></extra>")
    fig.add_vrect(x0=S, x1=E, fillcolor=C_MAIN, opacity=0.05, line_width=0)
    st.plotly_chart(style(fig, 330), width="stretch")

    # ---- 归因：对数分解
    st.markdown("##### 日环比归因（对数分解）")
    st.caption("Δln(有效GMV) = Δln(DAU) + Δln(支付转化率) + Δln(ARPPU)。"
               "用 ARPPU 而不是 AOV，恒等式才严格成立（AOV 会漏掉一人多单，本数据 1.42 单/人）")
    a = ov.sort_values("d").copy()
    a["arppu"] = a.net_gmv / a.buyers
    parts = pd.DataFrame({
        "日期": a.d,
        "DAU": np.log(a.dau / a.dau.shift(1)) * 100,
        "支付转化": np.log(a.pay_conv_rate / a.pay_conv_rate.shift(1)) * 100,
        "ARPPU": np.log(a.arppu / a.arppu.shift(1)) * 100,
    }).dropna()
    parts = parts[(parts["日期"] >= S) & (parts["日期"] <= E)]

    fig2 = go.Figure()
    for nm, colr in (("DAU", PALETTE[0]), ("支付转化", PALETTE[1]), ("ARPPU", PALETTE[2])):
        fig2.add_bar(x=parts["日期"], y=parts[nm], name=nm, marker_color=colr)
    fig2.update_layout(barmode="relative")
    fig2.add_hline(y=0, line_color=C_MUTED, line_width=1)
    st.plotly_chart(style(fig2, 280), width="stretch")

    left, right = st.columns([1.15, 1])
    with left:
        # 上图的逐日分解求和 = 「区间首尾」变化，不等于「本期 vs 上期」的环比。
        # 这里换一个和指标卡同口径的算法：日均值的三个因子各自取对数差。
        #   Σnet_gmv/n = 日均DAU × (Σbuyers/ΣDAU) × (Σnet_gmv/Σbuyers)
        # 恒等式严格成立，所以三项之和 = ln(本期GMV / 上期GMV)，可以和指标卡对上。
        st.markdown("**区间对比归因**（本期 vs 上期，与上方指标卡环比同口径）")

        def _factors(df):
            return pd.Series({
                "DAU": df.dau.mean(),
                "支付转化": df.buyers.sum() / df.dau.sum(),
                "ARPPU": df.net_gmv.sum() / df.buyers.sum(),
            })

        now_f = _factors(OV)
        if len(OV_P):
            bef_f = _factors(OV_P)
            contrib = np.log(now_f / bef_f) * 100
            tbl = pd.DataFrame({
                "因子": now_f.index,
                "上期": bef_f.round(3).values,
                "本期": now_f.round(3).values,
                "贡献(对数点)": contrib.values.round(2),
                "含义": ["人多了还是少了", "流量转化效率", "人均花了多少"],
            }).sort_values("贡献(对数点)", ascending=False)
            st.dataframe(tbl, hide_index=True, width="stretch",
                         column_config={
                             "上期": st.column_config.NumberColumn(format="%.3f"),
                             "本期": st.column_config.NumberColumn(format="%.3f"),
                             "贡献(对数点)": st.column_config.NumberColumn(format="%+.2f")})
            real = np.log(g_now / g_before) * 100 if g_before else np.nan
            st.caption(f"三项合计 **{contrib.sum():+.2f}**，实际 GMV 对数变化 **{real:+.2f}**"
                       f"（≈ 环比 {delta(g_now, g_before)}，残差来自各比值的小数位）")
        else:
            st.info("所选区间之前没有等长对照期，无法做环比归因。把日期窗往前挪一段即可")
        st.caption("读法：对数点为正=拉动，为负=拖累；绝对值最大的那一项就是主因。"
                   "对数可加，所以三项之和直接等于 GMV 的环比变化")
    with right:
        st.markdown("**漏斗转化**（区间累计，按次数）")
        pv, ck = OV.pv.sum(), OV.clicks.sum()
        ct, py = OV.add_carts.sum(), OV.orders.sum()
        funnel = pd.DataFrame({
            "环节": ["曝光", "点击", "加购", "下单"],
            "次数": [pv, ck, ct, py],
            "环节转化": [np.nan, ck / pv, ct / ck, py / ct],
        })
        funnel["累计转化"] = funnel["次数"] / pv
        # 表格里的百分比统一先乘 100 再用 "%.2f%%"，否则 0.345 会被格式化成 "0.35%"（错一个量级）
        funnel["环节转化"] = funnel["环节转化"] * 100
        funnel["累计转化"] = funnel["累计转化"] * 100
        # 首行"曝光"没有上一环节，环节转化是 NaN；NumberColumn 会把 NaN 渲染成字面量 None，
        # 所以显式转成 "—"。不能填 0，0% 会被读成"曝光全部流失"
        funnel["环节转化"] = funnel["环节转化"].map(
            lambda v: "—" if pd.isna(v) else f"{v:.2f}%")
        funnel["累计转化"] = funnel["累计转化"].map(lambda v: f"{v:.2f}%")
        st.dataframe(funnel, hide_index=True, width="stretch",
                     column_config={
                         "次数": st.column_config.NumberColumn(format="%d")})
        st.caption("环节转化下跌但累计转化平稳 = 漏斗某一段被前序稀释，不是单点故障")

    st.markdown("**退款与金额结构**")
    k = st.columns(4)
    k[0].metric("GMV（含退款取消）", yuan(OV.gmv.sum()))
    k[1].metric("有效GMV", yuan(g_now), f"净额占比 {pct(g_now / OV.gmv.sum(), 1)}")
    k[2].metric("退款率（按单）", pct(ref_now), f"{(ref_now - ref_before) * 100:+.2f}pp"
                if not pd.isna(ref_before) else None)
    k[3].metric("退款金额占比", pct(OV.refund_amount.sum() / OV.gmv.sum(), 2),
                f"{(OV.refund_amount.sum() / OV.gmv.sum() - OV_P.refund_amount.sum() / OV_P.gmv.sum()) * 100:+.2f}pp"
                if len(OV_P) and OV_P.gmv.sum() else None,
                help="退款金额 ÷ GMV。按单算的退款率是 4.36%，按金额算是 4.00%——"
                     "金额占比低于单数占比，说明退款集中在低客单商品")


# ------------------------------------------------------------------ ② 渠道对比

def page_channel():
    st.markdown("#### 渠道对比")
    st.caption("表内比值一律「分子和 ÷ 分母和」，不用「日均值再平均」——后者会让小渠道和大渠道同权。"
               "支付转化为人日加权口径；渠道相加会重复计人，所以大盘数字不从这里加总")

    # 汇总：比值一律 分子和/分母和
    agg = CH.groupby("channel_name").agg(
        dau=("dau", "sum"), pv=("pv", "sum"), clicks=("clicks", "sum"),
        gmv=("net_gmv", "sum"), orders=("valid_orders", "sum"),
        buyers=("buyers", "sum"), refund_orders=("refund_orders", "sum"),
        all_orders=("orders", "sum"), gp=("gross_profit", "sum"),
    ).reset_index()
    agg["ARPU"] = agg.gmv / agg.buyers
    agg["AOV"] = agg.gmv / agg.orders
    agg["支付转化"] = agg.buyers / agg.dau
    agg["退款率"] = agg.refund_orders / agg.all_orders
    agg["毛利率"] = agg.gp / agg.gmv
    agg["GMV占比"] = agg.gmv / agg.gmv.sum()

    if not rt.empty:
        r = cut(rt).groupby("channel_name").agg(cohort=("cohort_users", "sum"),
                                                d1=("d1_users", "sum"),
                                                d7=("d7_users", "sum"))
        r["次日留存"] = r.d1 / r.cohort
        r["7日留存"] = r.d7 / r.cohort
        agg = agg.merge(r[["次日留存", "7日留存"]], on="channel_name", how="left")

    show = agg[["channel_name", "GMV占比", "gmv", "ARPU", "AOV", "支付转化",
                "退款率", "毛利率", "次日留存", "dau"]].copy()
    show.columns = ["渠道", "GMV占比", "有效GMV", "ARPU", "AOV", "支付转化",
                    "退款率", "毛利率", "次日留存", "人日"]
    for colname in ("GMV占比", "支付转化", "退款率", "毛利率", "次日留存"):
        show[colname] = show[colname] * 100
    st.dataframe(
        show.sort_values("有效GMV", ascending=False), hide_index=True, width="stretch",
        column_config={
            "GMV占比": st.column_config.NumberColumn(format="%.1f%%"),
            "有效GMV": st.column_config.NumberColumn(format="%.0f"),
            "ARPU": st.column_config.NumberColumn(format="%.1f"),
            "AOV": st.column_config.NumberColumn(format="%.0f"),
            "支付转化": st.column_config.NumberColumn(format="%.2f%%"),
            "退款率": st.column_config.NumberColumn(format="%.2f%%"),
            "毛利率": st.column_config.NumberColumn(format="%.2f%%"),
            "次日留存": st.column_config.NumberColumn(format="%.2f%%"),
            "人日": st.column_config.NumberColumn(format="%d"),
        })

    c1, c2 = st.columns(2)
    with c1:
        st.markdown("**量质匹配：ARPU × 次日留存**")
        if "次日留存" in agg:
            sc = agg.dropna(subset=["次日留存"])
            fig = px.scatter(sc, x="ARPU", y="次日留存", size="gmv", color="channel_name",
                             text="channel_name", size_max=52,
                             labels={"ARPU": "ARPU（元/人）", "次日留存": "次日留存",
                                     "channel_name": "渠道"})
            fig.update_traces(textposition="top center", textfont_size=10,
                              marker=dict(line=dict(width=1, color="white")))
            base = rt.d1_users.sum() / rt.cohort_users.sum() if not rt.empty else 0
            fig.add_hline(y=base, line_dash="dot", line_color=C_MUTED,
                          annotation_text=f"大盘 {base:.1%}", annotation_font_size=10)
            st.plotly_chart(style(fig, 320, unified=False), width="stretch")
            st.caption("右下=量质兼优；左上=留存好但客单低，适合做留存变现；"
                       "左下=两个都差，优先砍预算")
    with c2:
        st.markdown("**GMV 份额走势（7 日平滑）**")
        piv = CH.pivot_table(index="d", columns="channel_name",
                             values="net_gmv", aggfunc="sum").fillna(0)
        piv = piv.rolling(7, min_periods=1).mean()
        share = piv.div(piv.sum(axis=1), axis=0)
        fig = go.Figure()
        for i, colname in enumerate(share.columns):
            fig.add_scatter(x=share.index, y=share[colname], name=colname, stackgroup="1",
                            line=dict(width=0.6, color=PALETTE[i % len(PALETTE)]),
                            hovertemplate="%{y:.1%}<extra>" + colname + "</extra>")
        fig.update_yaxes(tickformat=".0%")
        st.plotly_chart(style(fig, 320), width="stretch")
        st.caption("份额突然换位通常是投放预算或渠道政策变动，先查运营日历再查投放")

    # 自动结论：按 GMV 占比分档给不同处置建议，避免三条都写「质在漏」
    if "次日留存" in agg:
        st.markdown("##### 自动诊断")
        big = agg.sort_values("gmv", ascending=False).iloc[0]
        base = rt.d1_users.sum() / rt.cohort_users.sum()
        low = agg[agg["次日留存"] < base * 0.7].sort_values("gmv", ascending=False)
        lines = [f"- **{big.channel_name}** 贡献 {big['GMV占比']:.1%} 的 GMV，"
                 f"ARPU {big.ARPU:,.0f} 元，次日留存 {big['次日留存']:.1%}，量质匹配"]
        for r_ in low.itertuples():
            share = r_.gmv / agg.gmv.sum()
            if share >= 0.08:
                advice = "GMV 占比不小，先做人群定向和素材迭代，不能一刀切停投"
            else:
                advice = "占比已很小，可作为对照组观察，预算优先转给留存达标的渠道"
            lines.append(f"- ⚠️ **{r_.channel_name}** 次日留存 {r_.次日留存:.1%}，"
                         f"低于大盘 {base:.1%} 的 70%（R6 告警线），"
                         f"占 GMV {share:.1%}——{advice}")
        st.markdown("\n".join(lines))


# ------------------------------------------------------------------ ③ 品类与商品

def page_category():
    st.markdown("#### 品类与商品健康")
    st.caption("没有库存表，所以这里看的是动销、毛利、价格带——不编一个算不出来的库存周转天数")

    cat = CA.groupby("category").agg(
        gmv=("net_gmv", "sum"), units=("units", "sum"), orders=("valid_orders", "sum"),
        gp=("gross_profit", "sum"), sku=("sku_on_shelf", "max"),
        active=("sku_active", "mean")).reset_index()
    cat["GMV占比"] = cat.gmv / cat.gmv.sum()
    cat["AOV"] = cat.gmv / cat.orders
    cat["毛利率"] = cat.gp / cat.gmv
    cat["日均动销率"] = cat.active / cat.sku

    c1, c2 = st.columns([1, 1.1])
    with c1:
        # 双轴图在这里是有害的：毛利率只在 41%~44% 之间，套一个窄轴会让 1pp 的差异
        # 看起来像暴跌。改成单轴条形 + 文本标注，一屏只讲一件事
        st.markdown("**GMV 份额**（标签同时给毛利率）")
        d = cat.sort_values("gmv", ascending=True)
        fig = go.Figure(go.Bar(
            x=d["GMV占比"], y=d["category"], orientation="h",
            marker_color=PALETTE[0],
            text=[f"{s:.1%}　毛利 {m:.1%}" for s, m in zip(d["GMV占比"], d["毛利率"])],
            textposition="outside",
            hovertemplate="%{y}<br>GMV 占比 %{x:.1%}<extra></extra>"))
        fig.update_xaxes(tickformat=".0%", range=[0, d["GMV占比"].max() * 1.7])
        st.plotly_chart(style(fig, 300), width="stretch")
        st.caption("毛利率区间 41.0%~43.3%，四个品类差异很小——"
                   "说明毛利不是拉分项，品类策略要看份额和动销")
    with c2:
        st.markdown("**品类明细**")
        tbl = cat[["category", "GMV占比", "gmv", "AOV", "毛利率", "日均动销率", "units"]].copy()
        tbl.columns = ["品类", "GMV占比", "有效GMV", "AOV", "毛利率", "日均动销率", "件数"]
        for colname in ("GMV占比", "毛利率", "日均动销率"):
            tbl[colname] = tbl[colname] * 100
        st.dataframe(
            tbl.sort_values("有效GMV", ascending=False), hide_index=True, width="stretch",
            column_config={
                "GMV占比": st.column_config.NumberColumn(format="%.1f%%"),
                "有效GMV": st.column_config.NumberColumn(format="%.0f"),
                "AOV": st.column_config.NumberColumn(format="%.0f"),
                "毛利率": st.column_config.NumberColumn(format="%.2f%%"),
                "日均动销率": st.column_config.NumberColumn(format="%.1f%%"),
                "件数": st.column_config.NumberColumn(format="%d"),
            })

    st.markdown("**日均动销率走势**")
    st.caption("30 日累计动销率在这份数据里恒为 100%（300 个 SKU 一个月内全卖过），"
               "作为监控指标已退化，所以改看日均口径")
    dl = CA.groupby("d")[["sku_active", "sku_on_shelf"]].sum()
    dl = dl.sku_active / dl.sku_on_shelf
    fig = go.Figure(go.Scatter(x=dl.index, y=dl.values, mode="lines",
                               line=dict(color=C_MAIN, width=2),
                               hovertemplate="%{y:.1%}<extra>日均动销率</extra>"))
    fig.add_hline(y=dl.mean(), line_dash="dot", line_color=C_MUTED,
                  annotation_text=f"区间均值 {dl.mean():.1%}", annotation_font_size=10)
    fig.update_yaxes(tickformat=".0%")
    st.plotly_chart(style(fig, 240), width="stretch")
    st.caption("注意 y 轴未从 0 起，只用来看波动形态；绝对水平在 86%~94%，属于健康区间。"
               "对外汇报时若截这张图，务必保留本条说明，否则会被读成「动销崩了」")

    st.markdown("**价格带表现**")
    pb = ph.groupby("price_band").agg(
        sku=("product_id", "count"), units=("units_30d", "sum"),
        gmv=("net_gmv_30d", "sum"), gp=("gross_profit_30d", "sum"),
        dead=("units_30d", lambda s: int((s == 0).sum()))).reset_index()
    pb["实收毛利率"] = pb.gp / pb.gmv.replace(0, np.nan)
    pb["滞销SKU"] = pb.dead
    pb = pb.drop(columns=["gp", "dead"])
    pb.columns = ["价格带", "SKU数", "近30天件数", "近30天GMV", "实收毛利率", "滞销SKU"]
    pb["实收毛利率"] = pb["实收毛利率"] * 100
    st.dataframe(pb, hide_index=True, width="stretch",
                 column_config={
                     "近30天GMV": st.column_config.NumberColumn(format="%.0f"),
                     "实收毛利率": st.column_config.NumberColumn(format="%.2f%%"),
                     "近30天件数": st.column_config.NumberColumn(format="%d")})

    st.markdown("**滞销与低动销 SKU**")
    st.caption("判定：近 30 天零成交，或距上次成交超过 30 天。"
               "对应 SQL 里 `NOT EXISTS` 的写法（见 03 进销存项目）")
    dead = ph[(ph.units_30d == 0) | (ph.days_since_last_sale > 30)].copy()
    dead = dead.sort_values(["units_30d", "days_since_last_sale"],
                            ascending=[True, False])
    st.caption(f"共 {len(dead)} 个 SKU / 在架 {len(ph)} 个，占 {len(dead) / len(ph):.1%}")
    dshow = dead.copy()
    dshow["margin_rate_price"] = dshow["margin_rate_price"] * 100
    st.dataframe(
        dshow[["product_id", "product_name", "category", "price", "price_band",
               "units_30d", "days_since_last_sale", "margin_rate_price"]],
        hide_index=True, width="stretch", height=260,
        column_config={
            "product_id": st.column_config.TextColumn("SKU"),
            "product_name": st.column_config.TextColumn("商品"),
            "category": st.column_config.TextColumn("品类"),
            "price": st.column_config.NumberColumn("标价", format="%.0f"),
            "price_band": st.column_config.TextColumn("价格带"),
            "units_30d": st.column_config.NumberColumn("30天件数", format="%d"),
            "days_since_last_sale": st.column_config.NumberColumn("距上次成交(天)", format="%d"),
            "margin_rate_price": st.column_config.NumberColumn("标价毛利率", format="%.1f%%"),
        })
    st.download_button("下载滞销清单 CSV",
                       dead.to_csv(index=False).encode("utf-8-sig"),
                       file_name=f"滞销SKU_{s_date}_{e_date}.csv", mime="text/csv")


# ------------------------------------------------------------------ ④ 留存与复购

def page_retention():
    st.markdown("#### 留存与复购")
    st.caption("留存按注册日 cohort 算，分母是当日注册用户；7 日留存只取观察窗完整的 cohort")

    R = cut(rt, "d").copy()
    if R.empty:
        st.info("区间内无留存数据")
        return

    # 7 日加权平滑，避免逐日抖动误判
    R = R.sort_values("reg_date")
    daily = R.groupby("d").agg(cohort=("cohort_users", "sum"),
                               d1=("d1_users", "sum"), d7=("d7_users", "sum")).reset_index()
    daily["d1_rate"] = daily.d1 / daily.cohort
    daily["d7_rate"] = daily.d7 / daily.cohort
    daily["d1_ma7"] = (daily.d1.rolling(7, min_periods=1).sum()
                       / daily.cohort.rolling(7, min_periods=1).sum())

    base_d1 = daily.d1.sum() / daily.cohort.sum()
    obs7 = R[R.is_obs_d7 == 1]
    combo = obs7.groupby("d").agg(cohort=("cohort_users", "sum"), d7=("d7_users", "sum"))
    base_d7 = (combo.d7.sum() / combo.cohort.sum()) if len(combo) else np.nan

    k = st.columns(4)
    k[0].metric("次日留存（区间）", pct(base_d1), f"cohort {int(R.cohort_users.sum()):,} 人")
    k[1].metric("7 日留存（观察完整）", pct(base_d7) if not pd.isna(base_d7) else "—",
                f"仅 {obs7.d.nunique()} 个 cohort 可算")
    if not rp.empty:
        # 关键：7 日复购只能用观察窗完整的 cohort。末尾 cohort 的首单刚发生，
        # 还没来得及复购，混进去会把复购率机械性拉低（实测尾部掉到 10%，是假的）
        RP = cut(rp, "d")
        RPo = RP[RP.is_obs_d7 == 1]
        rpv = (RPo.repurchase_users.sum() / RPo.cohort_users.sum()) if len(RPo) else np.nan
        k[2].metric("7 日复购率", pct(rpv), f"仅 {RPo.d.nunique()} 个 cohort 观察完整",
                    help="首单后 7 日内再次有效下单 ÷ 首单用户。"
                         "只统计观察窗完整（is_obs_d7=1）的 cohort，否则末尾会被系统性低估")
        k[3].metric("复购用户数（可观测）", f"{int(RPo.repurchase_users.sum()):,}",
                    help=f"区间内复购用户 {int(RP.repurchase_users.sum()):,} 人，"
                         f"其中 {int(RPo.repurchase_users.sum()):,} 人所属 cohort 观察窗完整")

    st.markdown("**次日留存走势（虚线为 7 日加权平滑）**")
    fig = go.Figure()
    fig.add_bar(x=daily.d, y=daily.d1_rate, name="当日 cohort 次日留存",
                marker_color="#dbe4f3", hovertemplate="%{y:.1%}<extra></extra>")
    fig.add_scatter(x=daily.d, y=daily.d1_ma7, name="7 日加权", mode="lines",
                    line=dict(color=C_MAIN, width=2.4, dash="dash"),
                    hovertemplate="%{y:.1%}<extra></extra>")
    fig.add_hline(y=base_d1, line_dash="dot", line_color=C_MUTED,
                  annotation_text=f"区间均值 {base_d1:.1%}", annotation_font_size=10)
    fig.update_yaxes(tickformat=".0%")
    st.plotly_chart(style(fig, 280), width="stretch")
    st.caption("逐日 cohort 只有几十人，单日波动会掩盖趋势；判断渠道质量必须看 7 日加权")

    c1, c2 = st.columns(2)
    with c1:
        st.markdown("**分渠道留存**")
        rch = R.groupby("channel_name").agg(cohort=("cohort_users", "sum"),
                                            d1=("d1_users", "sum"))
        rch["次日留存"] = rch.d1 / rch.cohort
        rch = rch.sort_values("次日留存")
        colors = [C_BAD if v < base_d1 * 0.7 else (C_WARN if v < base_d1 else C_OK)
                  for v in rch["次日留存"]]
        fig = go.Figure(go.Bar(x=rch["次日留存"], y=rch.index, orientation="h",
                               marker_color=colors,
                               text=[f"{v:.1%}" for v in rch["次日留存"]],
                               textposition="outside",
                               hovertemplate="%{y}<br>%{x:.1%}<extra></extra>"))
        fig.add_vline(x=base_d1, line_dash="dot", line_color=C_MUTED)
        fig.add_vline(x=base_d1 * 0.7, line_dash="dash", line_color=C_BAD)
        fig.update_xaxes(tickformat=".0%",
                         range=[0, rch["次日留存"].max() * 1.22])
        fig.update_layout(margin=dict(l=8, r=40, t=8, b=8))
        st.plotly_chart(style(fig, 300), width="stretch")
        st.caption("红=低于大盘 70%（R6 告警线），黄=低于大盘，绿=达标")
    with c2:
        st.markdown("**7 日复购率走势（仅观察完整 cohort）**")
        if not rp.empty:
            RPo = cut(rp, "d")
            RPo = RPo[RPo.is_obs_d7 == 1]          # 不带这层过滤，尾部会画出一段假断崖
            if RPo.empty:
                st.info("本区间内没有观察窗完整的 cohort（7 日复购需要 cohort 存在满 7 天）")
            else:
                rpd = RPo.groupby("d").agg(cohort=("cohort_users", "sum"),
                                           rep=("repurchase_users", "sum")).reset_index()
                rpd["rate"] = rpd.rep / rpd.cohort
                rpd["ma7"] = (rpd.rep.rolling(7, min_periods=1).sum()
                              / rpd.cohort.rolling(7, min_periods=1).sum())
                fig = go.Figure()
                fig.add_bar(x=rpd.d, y=rpd.rate, name="当日 cohort", marker_color="#dbe4f3",
                            hovertemplate="%{y:.1%}<extra></extra>")
                fig.add_scatter(x=rpd.d, y=rpd.ma7, name="7 日加权", mode="lines",
                                line=dict(color=PALETTE[2], width=2.4),
                                hovertemplate="%{y:.1%}<extra></extra>")
                fig.update_yaxes(tickformat=".0%")
                st.plotly_chart(style(fig, 300), width="stretch")
                gap = cut(rp, "d").d.nunique() - RPo.d.nunique()
                st.caption(f"最近 {gap} 天首单的用户还不满 7 天，无法判定是否复购，已剔除"
                           f"——不剔除的话图上会出现一段假下滑")


# ------------------------------------------------------------------ ⑤ 告警中心

def page_alert():
    st.markdown("#### 告警中心")
    if AL.empty:
        st.info("告警表为空。先运行 `python src/alerts.py` 生成规则扫描结果。")
        return

    A = cut(AL)
    n_all = len(AL)
    c = st.columns(4)
    # delta_color="off"：这些副标题是口径说明，不是涨跌，带红绿箭头会让人误读成好坏
    c[0].metric("全周期告警", f"{n_all} 条", f"日均 {n_all / len(ov):.2f} 条", delta_color="off")
    c[1].metric("P1 阻断", int((AL.level == "P1").sum()), "趋势级，当日响应", delta_color="off")
    c[2].metric("P2 告警", int((AL.level == "P2").sum()), "定位到渠道", delta_color="off")
    c[3].metric("P3 观察", int((AL.level == "P3").sum()), "进周报不打扰", delta_color="off")

    st.markdown("**告警时间轴**")
    fig = px.scatter(A, x="d", y="rule_name", color="level", symbol="level",
                     color_discrete_map={"P1": C_BAD, "P2": C_WARN, "P3": C_MUTED},
                     hover_data={"target": True, "message": True, "d": False},
                     labels={"d": "", "rule_name": "", "level": "级别"})
    fig.update_traces(marker=dict(size=11, line=dict(width=1, color="white")))
    fig.update_layout(legend_title_text="")
    st.plotly_chart(style(fig, 260, unified=False), width="stretch")
    st.caption("P3 密集但同日同类只算一条；同一规则一天连告多天 = 持续性问题，不是单点故障")

    st.markdown("**规则与阈值**")
    if not AR.empty:
        r = AR[["rule_code", "rule_name", "level", "alert_type", "threshold_desc",
                "hit_count"]].copy()
        r.columns = ["代码", "规则", "级别", "类型", "阈值", "触发"]
        r["类型"] = r["类型"].map({"event": "事件型", "state": "状态型"}).fillna(r["类型"])
        st.dataframe(r, hide_index=True, width="stretch",
                     column_config={
                         "代码": st.column_config.TextColumn(width=135),
                         "规则": st.column_config.TextColumn(width=160),
                         "级别": st.column_config.TextColumn(width=65),
                         "类型": st.column_config.TextColumn(width=80),
                         "阈值": st.column_config.TextColumn(width=280),
                         "触发": st.column_config.NumberColumn(width=70, format="%d")})
        # 依据写在表格外：长文本塞进列里会被裁，也读不清
        st.markdown("**阈值依据**")
        for row in AR.itertuples():
            st.markdown(f"- **{row.rule_code}** {row.rule_name}：{row.rationale}")

    st.markdown("**告警明细**")
    f1, f2 = st.columns([1, 2])
    lv = f1.multiselect("级别", ["P1", "P2", "P3"], default=["P1", "P2", "P3"])
    rl = f2.multiselect("规则", sorted(AL.rule_name.unique()), default=None,
                        placeholder="全部规则")
    view = A[A.level.isin(lv)]
    if rl:
        view = view[view.rule_name.isin(rl)]
    view = view.sort_values(["date_key", "level"], ascending=[False, True])
    st.dataframe(
        view[["date_key", "level", "rule_name", "target", "message"]],
        hide_index=True, width="stretch", height=300, row_height=34,
        column_config={
            "date_key": st.column_config.TextColumn("日期", width=95),
            "level": st.column_config.TextColumn("级别", width=60),
            "rule_name": st.column_config.TextColumn("规则", width=150),
            "target": st.column_config.TextColumn("对象", width=90),
            "message": st.column_config.TextColumn("说明", width=620),
        })
    st.caption(f"当前筛选 {len(view)} 条")

    with st.expander("为什么改了字典里的三个阈值（这段建议面试时讲）"):
        st.markdown(
            "字典第六节初稿的 6 条阈值是拍出来的，跑了 88 天历史才发现三条不能用：\n\n"
            "| 规则 | 初稿 | 实测 | 改成 |\n|---|---|---|---|\n"
            "| R1 有效GMV | 日环比 < −15% 且连续 2 天 | 单日触发 10.2%（σ=16.7%，−15% 只有 −0.94σ），"
            "加「连续 2 天」后 **0 次**，规则空转 | 7 日均线环比 < −2.7%（P5），5 次 |\n"
            "| R2 DAU | 日环比 < −20% | **0 次**，最差 −19.3%；DAU 周内效应是结构性的"
            "（周五 2 739 / 周一 2 541） | 去周内效应 z < −2.5，6 次 |\n"
            "| R3 支付转化 | 偏离 7 日均值 3σ | **0 次**，|z| 最大 1.97。"
            "滚动窗口的分子分母同量级，z 被天然压在 2 以内 | 全期 ±2σ，2 次 |\n\n"
            "**结论**：阈值必须用历史分布标定，不能凭「感觉这个数不对劲」定；"
            "标定后日均告警 0.39 条，落在一个人能处置的范围内。\n\n"
            "另外 R6 从事件型改成状态型：线下扫码 87 天里 80 天低于阈值，按事件型每天告一条，"
            "一年 250 条必然被屏蔽。改成「状态翻转才告」后只剩 2 条。")


# ------------------------------------------------------------------ 路由

{"① 大盘总览": page_overview, "② 渠道对比": page_channel, "③ 品类与商品": page_category,
 "④ 留存与复购": page_retention, "⑤ 告警中心": page_alert}[page]()

st.divider()
st.caption(f"数据源 `{DB_LABEL}` · ADS/DWS 层只读 · 数据合成（SEED=20261127）· "
           f"12 项指标口径见 `docs/指标字典.md` · 告警规则见 `src/alerts.py`")
