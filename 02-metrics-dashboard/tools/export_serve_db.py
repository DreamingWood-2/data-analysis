#!/usr/bin/env python
# -*- coding: utf-8 -*-
"""导出「仅供看板」的精简库 → deploy/serve.db

完整数仓 warehouse.db 是 1.1 GB，其中 99.8% 是 dwd_event / ods_event 这类明细，
但看板一个明细表都不读——它只用 DWS / ADS 层的 15 张汇总表，合计约 2.7 万行。

所以部署时没必要上传 1.1 GB：既慢，也会顶到托管平台的内存上限
（Streamlit Community Cloud 免费档 RAM 上限 2.7 GB，装完依赖后所剩不多）。

    python tools/export_serve_db.py

产物：deploy/serve.db（约 2 MB，随仓库提交，作为部署数据源）

app.py 的取数优先级：
    WAREHOUSE_DB 环境变量  >  data/warehouse.db（完整）  >  deploy/serve.db（精简）
"""

from __future__ import annotations

import os
import sqlite3
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)

SRC = os.path.join(ROOT, "data", "warehouse.db")
DST = os.path.join(ROOT, "deploy", "serve.db")

# 只导汇总层：DWS 六个主题 + ADS 四张宽表 + 指标长表 + 告警两表，加上两张小维表
TABLES = [
    "dwd_dim_date",
    "dwd_channel",
    "dws_traffic_1d_channel",
    "dws_trade_1d_channel",
    "dws_user_retention",
    "dws_user_repurchase",
    "dws_category_1d",
    "dws_product_1d",
    "ads_overview_daily",
    "ads_channel_daily",
    "ads_category_daily",
    "ads_product_health",
    "ads_metric_summary",
    "ads_alert_rule",
    "ads_alert_history",
]


def main() -> int:
    if not os.path.exists(SRC):
        print(f"[错误] 找不到数仓 {SRC}")
        print("       先执行：python tools/build_warehouse.py")
        return 1

    os.makedirs(os.path.dirname(DST), exist_ok=True)
    if os.path.exists(DST):
        os.remove(DST)

    conn = sqlite3.connect(DST, uri=True)   # uri=True 才能用 file:...?mode=ro 挂载源库
    conn.execute("PRAGMA journal_mode = OFF")
    conn.execute("PRAGMA synchronous = OFF")
    # 源库只读挂载：ETL 绝不能有写源库的可能（见 build_warehouse.py 的踩坑记录）
    conn.execute("ATTACH DATABASE ? AS src",
                 (f"file:{SRC}?mode=ro",))

    print(f"源库 {SRC}")
    print(f"目标 {DST}\n")
    print(f"  {'表':26s}{'行数':>12s}")

    total = 0
    missing = []
    src_counts: dict[str, int] = {}
    for t in TABLES:
        row = conn.execute(
            "SELECT sql FROM src.sqlite_master WHERE type='table' AND name=?", (t,)
        ).fetchone()
        if not row:
            missing.append(t)
            continue
        # CREATE TABLE xxx → CREATE TABLE main.xxx，列定义原样保留
        ddl = row[0].replace(f"CREATE TABLE {t}", f"CREATE TABLE main.{t}", 1)
        conn.execute(ddl)

        cols = [r[1] for r in conn.execute(f"PRAGMA src.table_info('{t}')")]
        collist = ", ".join(f'"{c}"' for c in cols)
        conn.execute(f'INSERT INTO main."{t}" ({collist}) '
                     f'SELECT {collist} FROM src."{t}"')
        n = conn.execute(f'SELECT COUNT(*) FROM src."{t}"').fetchone()[0]
        src_counts[t] = n
        total += n
        print(f"  {t:26s}{n:>12,}")

    # 二级索引也一并带上（不含 sqlite 自动创建的 PK 索引），保持查询性能一致
    idx = conn.execute(
        "SELECT sql, tbl_name FROM src.sqlite_master "
        "WHERE type='index' AND sql IS NOT NULL"
    ).fetchall()
    kept = 0
    for sql, tbl in idx:
        if tbl in TABLES:
            conn.execute(sql)
            kept += 1

    conn.commit()
    conn.execute("DETACH DATABASE src")   # 落完即卸，避免后面对同名表的误操作

    # ---- 校验：行数逐表相等 + 关键金额对账相等 ----
    print("\n校验：")
    bad = 0
    for t, a in src_counts.items():
        b = conn.execute(f'SELECT COUNT(*) FROM "{t}"').fetchone()[0]
        if a != b:
            print(f"  [FAIL] {t}: 源 {a:,} ≠ 目标 {b:,}")
            bad += 1

    chk = sqlite3.connect(f"file:{SRC}?mode=ro", uri=True)
    gmv_s = chk.execute("SELECT ROUND(SUM(net_gmv),2) FROM ads_overview_daily").fetchone()[0]
    chk.close()
    gmv_d = conn.execute("SELECT ROUND(SUM(net_gmv),2) FROM ads_overview_daily").fetchone()[0]
    ok_gmv = gmv_s == gmv_d
    if not ok_gmv:
        print(f"  [FAIL] 有效GMV 对账不一致：{gmv_s} ≠ {gmv_d}")
        bad += 1

    conn.close()

    size = os.path.getsize(DST) / 1048576
    src_size = os.path.getsize(SRC) / 1048576
    print(f"  行数逐表一致：{len(TABLES) - len(missing) - bad} / {len(TABLES) - len(missing)} 张")
    print(f"  有效GMV 对账：{gmv_d:,.2f} {'✓ 一致' if ok_gmv else '✗ 不一致'}")
    print(f"  二级索引：{kept} 个")
    if missing:
        print(f"  [跳过] 源库缺表：{', '.join(missing)}")

    print(f"\n完成：{total:,} 行，{size:.1f} MB "
          f"（完整数仓 {src_size:,.0f} MB → {size / src_size:.2%}）")
    return 0 if bad == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
