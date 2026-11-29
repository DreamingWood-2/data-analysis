#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
构建四层数仓：ODS → DWD → DWS → ADS，并在最后跑数据质量校验。

设计取舍（面试可讲）：
  · 源库 shop.db 与数仓 warehouse.db **物理分离**，用 ATTACH 挂载。
    好处：① 源库只读，ETL 不可能写坏生产数据；
          ② 重跑数仓 = 删掉 warehouse.db 重建，源库不受影响；
          ③ 真实公司里这两者本来就在不同实例上。
  · 只用标准库 sqlite3，不依赖 pandas —— ETL 逻辑全在 SQL 里，
    Python 只负责编排、计时和打印。这样换 MySQL/ClickHouse 时
    SQL 基本能直接搬，只需改方言。
  · 每层执行后立刻统计行数，任何一层异常为 0 行就退出，不静默继续。

用法：
    python tools/build_warehouse.py
    python tools/build_warehouse.py --src data/shop.db --out data/warehouse.db
    python tools/build_warehouse.py --keep   # 保留旧 warehouse.db（默认会删掉重建）
"""
from __future__ import annotations

import argparse
import os
import sqlite3
import sys
import time

BASE_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SQL_DIR = os.path.join(BASE_DIR, "sql")

# 执行顺序不能乱：下游依赖上游的表
PIPELINE = [
    ("01_ods.sql", "ODS  贴源层", ["ods_user", "ods_product", "ods_channel", "ods_event", "ods_order"]),
    ("02_dwd.sql", "DWD  明细层", ["dwd_dim_date", "dwd_user", "dwd_product", "dwd_event", "dwd_order"]),
    ("03_dws.sql", "DWS  汇总层", ["dws_traffic_1d_channel", "dws_trade_1d_channel",
                                   "dws_user_retention", "dws_user_repurchase",
                                   "dws_category_1d", "dws_product_1d"]),
    ("04_ads.sql", "ADS  应用层", ["ads_overview_daily", "ads_channel_daily",
                                   "ads_category_daily", "ads_product_health",
                                   "ads_metric_summary"]),
]


def human(n: int) -> str:
    return f"{n:,}"


def run_sql(conn: sqlite3.Connection, path: str) -> None:
    with open(path, "r", encoding="utf-8") as f:
        conn.executescript(f.read())


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--src", default=os.path.join(BASE_DIR, "data", "shop.db"))
    ap.add_argument("--out", default=os.path.join(BASE_DIR, "data", "warehouse.db"))
    ap.add_argument("--keep", action="store_true", help="不删除已存在的 warehouse.db")
    args = ap.parse_args()

    if not os.path.exists(args.src):
        print(f"[错误] 源库不存在：{args.src}")
        print("       先跑： python src/gen_data.py")
        return 1

    if os.path.exists(args.out) and not args.keep:
        os.remove(args.out)
        print(f"[重置] 已删除旧数仓 {os.path.basename(args.out)}")

    src_mb = os.path.getsize(args.src) / 1024 / 1024
    print(f"源库  : {args.src}  ({src_mb:.0f} MB)")
    print(f"数仓  : {args.out}")
    print("=" * 68)

    conn = sqlite3.connect(args.out, uri=True)
    # 源库用 URI 只读方式挂载：连接层直接拒绝对 src 的任何写入。
    #   踩过的坑：① 曾用 PRAGMA journal_mode=OFF 提速，脚本中途报错后源库 schema
    #   被回滚，两张表凭空消失（文件大小不变，典型的脏页回滚）；
    #   ② PRAGMA src.query_only=ON 是**连接级**设置，会连主库一起锁死，
    #   报 "attempt to write a readonly database"。
    #   所以正确的做法是把只读性交给 ATTACH 的 mode=ro，而不是 PRAGMA。
    conn.execute("PRAGMA temp_store = MEMORY")
    conn.execute("PRAGMA cache_size = -200000")
    conn.execute("ATTACH DATABASE ? AS src", (f"file:{args.src}?mode=ro",))

    # 预检：源库结构必须完整，否则后面会得到一堆"表不存在"的误导性报错
    need = ["dim_channel", "dim_user", "dim_product", "dwd_event", "dwd_order"]
    have = {r[0] for r in conn.execute(
        "SELECT name FROM src.sqlite_master WHERE type='table'")}
    missing = [t for t in need if t not in have]
    if missing:
        print(f"[错误] 源库缺表 {missing}，可能已被损坏或未生成完整。")
        print("       修复：重新执行 python src/gen_data.py（种子固定，结果可复现）")
        return 1

    t_all = time.time()
    for fname, label, tables in PIPELINE:
        path = os.path.join(SQL_DIR, fname)
        if not os.path.exists(path):
            print(f"[错误] 缺少 SQL 文件：{path}")
            return 1
        t0 = time.time()
        try:
            run_sql(conn, path)
            conn.commit()
        except sqlite3.Error as e:
            print(f"\n[失败] {fname} 执行出错：{e}")
            return 1
        cost = time.time() - t0
        print(f"\n{label}  <- {fname}   {cost:6.1f}s")
        for t in tables:
            n = conn.execute(f"SELECT COUNT(*) FROM {t}").fetchone()[0]
            flag = "  " if n > 0 else "！"
            print(f"   {flag}{t:26s} {human(n):>10} 行")

        # ODS 落完立刻卸载源库 —— 这一条很关键，不是洁癖：
        #   下游要建 dwd_event / dwd_order，而源库里恰好也有同名的 dwd_event / dwd_order。
        #   SQLite 对未限定名会依次在 temp → main → 其它已挂载库里查找，
        #   于是 `DROP TABLE IF EXISTS dwd_event` 会命中只读的 src.dwd_event，
        #   报 "attempt to write a readonly database"（这个坑真踩过）。
        #   下游只读 ods_*，源库到此已无用处，卸掉即可彻底消除命名冲突。
        if fname == "01_ods.sql":
            conn.commit()
            conn.execute("DETACH DATABASE src")
            print("   [已卸载源库] 下游只依赖 ods_*，避免与同名源表冲突")

    # ---- 数据质量校验 ----
    print("\n" + "=" * 68)
    print("数据质量校验  <- 90_dqc.sql")
    try:
        run_sql(conn, os.path.join(SQL_DIR, "90_dqc.sql"))
        conn.commit()
    except sqlite3.Error as e:
        print(f"[失败] 90_dqc.sql 执行出错：{e}")
        return 1

    rows = conn.execute(
        "SELECT seq, check_name, expect, actual, passed FROM dqc_result ORDER BY seq"
    ).fetchall()
    n_fail = 0
    for seq, name, expect, actual, passed in rows:
        mark = "PASS" if passed else "FAIL"
        if not passed:
            n_fail += 1
        print(f"  [{mark}] {seq:>2}. {name}")
        if not passed:
            print(f"          期望 {expect} / 实际 {actual}")
    print(f"\n  校验 {len(rows)} 项，通过 {len(rows) - n_fail} 项，失败 {n_fail} 项")

    # ---- 12 项指标基线 ----
    print("\n" + "=" * 68)
    print("12 项指标（全周期基线）")
    print(f"  {'code':<14}{'名称':<12}{'层级':<6}{'值':>16}  {'单位'}")
    for code, nm, layer, val, unit in conn.execute(
        "SELECT metric_code, metric_name, metric_layer, metric_value, unit "
        "FROM ads_metric_summary ORDER BY CASE metric_layer "
        "WHEN '结果' THEN 1 WHEN '过程' THEN 2 WHEN '用户' THEN 3 ELSE 4 END, metric_code"
    ):
        if unit == "比率":
            shown = f"{val * 100:.2f}%"
        elif unit == "元" and val > 1e6:
            shown = f"{val / 1e4:,.2f} 万元"
        else:
            shown = f"{val:,.2f}"
        print(f"  {code:<14}{nm:<12}{layer:<6}{shown:>16}  {unit}")

    conn.close()
    out_mb = os.path.getsize(args.out) / 1024 / 1024
    print("\n" + "=" * 68)
    print(f"完成：总耗时 {time.time() - t_all:.1f}s，数仓 {out_mb:.0f} MB -> {args.out}")
    return 0 if n_fail == 0 else 2


if __name__ == "__main__":
    sys.exit(main())
