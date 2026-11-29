# -*- coding: utf-8 -*-
"""
生成一套贴近真实业务的 App + 电商混合数据库（SQLite）。

设计原则：
1. 渠道之间质量差异真实存在（信息流量大质差、社交量小质优），
   这样后续做渠道归因和 ROI 分析才有结论可讲；
2. 用户活跃度随注册天数衰减（真实留存曲线的形状），
   支撑 Cohort 留存与生命周期分析；
3. 行为漏斗按 session 嵌套生成（曝光 ≥ 点击 ≥ 加购 ≥ 支付），
   保证漏斗转化率在逻辑上自洽，不会算出 >100% 的转化；
4. 品类之间转化率和客单价差异明显，
   支撑"高客单低转化 vs 低客单高转化"的结构性分析。

运行：python src/gen_data.py
产出：data/shop.db
"""
from __future__ import annotations

import os
import sqlite3
import time
from datetime import date, timedelta

import numpy as np
import pandas as pd

SEED = 20261127
rng = np.random.default_rng(SEED)

BASE_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DB_PATH = os.path.join(BASE_DIR, "data", "shop.db")

# ---------------- 时间窗口 ----------------
START = date(2026, 9, 1)
END = date(2026, 11, 27)
N_DAYS = (END - START).days + 1

# ---------------- 规模 ----------------
N_USERS = 60_000

# ---------------- 渠道定义 ----------------
# share=流量占比, quality=首日活跃强度, decay=衰减速度(越大掉得越快)
CHANNELS = [
    # id, name, type, share, quality, decay, conv(转化力乘数)
    (1, "应用商店自然量", "自然流量", 0.28, 0.42, 0.90, 1.00),
    (2, "信息流广告", "付费流量", 0.34, 0.26, 0.78, 0.82),
    (3, "社交裂变", "付费流量", 0.11, 0.52, 0.94, 1.18),
    (4, "搜索引擎", "付费流量", 0.15, 0.47, 0.93, 1.10),
    (5, "线下扫码", "线下流量", 0.12, 0.21, 0.80, 0.75),
]

# 渠道 → 转化力乘数（高质量渠道不仅留存好，转化也更高）
CHANNEL_CONV = {c[0]: c[6] for c in CHANNELS}

# ---------------- 品类定义 ----------------
# 权重, CTR, 点击→加购, 加购→支付, 价格区间
CATEGORIES = [
    # name, weight, ctr, cvr_cart, cvr_pay, price_low, price_high
    ("食品饮料", 0.38, 0.36, 0.42, 0.72, 19, 199),
    ("美妆个护", 0.26, 0.30, 0.33, 0.64, 59, 799),
    ("家居日用", 0.22, 0.24, 0.28, 0.58, 39, 599),
    ("数码3C", 0.14, 0.11, 0.14, 0.46, 899, 7999),
]
CAT_NAMES = [c[0] for c in CATEGORIES]
CAT_W = np.array([c[1] for c in CATEGORIES])
CAT_W = CAT_W / CAT_W.sum()

SUB_CATS = {
    "食品饮料": ["休闲零食", "饮料冲调", "粮油调味", "乳品烘焙"],
    "美妆个护": ["面部护肤", "彩妆", "洗护", "口腔护理"],
    "家居日用": ["厨房用品", "收纳整理", "清洁用品", "床品家纺"],
    "数码3C": ["手机通讯", "电脑办公", "智能穿戴", "影音设备"],
}

CITY_LEVELS = ["一线", "新一线", "二线", "三线及以下"]
CITY_W = [0.14, 0.26, 0.31, 0.29]


def build_dim_channel() -> pd.DataFrame:
    return pd.DataFrame(
        [(c[0], c[1], c[2], c[3]) for c in CHANNELS],
        columns=["channel_id", "channel_name", "channel_type", "share"],
    ).assign(
        note=lambda d: [
            "自然流量，质量中等，成本低",
            "投放量大，首日活跃低、衰减快，需关注 ROI",
            "量小但质量最高，留存最优",
            "意图明确，质量较高但成本高",
            "线下地推，质量偏低但可触达下沉市场",
        ],
    )


def build_dim_user() -> pd.DataFrame:
    """用户注册信息。注册日不按均速分布：周末略多，后期递减。"""
    ch = build_dim_channel()
    channel_id = rng.choice(
        ch.channel_id.values, size=N_USERS, p=ch.share.values / ch.share.sum()
    )

    # 注册日分布：工作日/周末差异 + 前期略多（投放预算前置）
    day_idx = np.arange(N_DAYS)
    weekday = np.array([(START + timedelta(days=int(d))).weekday() for d in day_idx])
    base = np.where(weekday >= 5, 1.15, 1.0)  # 周末略高
    base = base * np.linspace(1.25, 0.85, N_DAYS)  # 时间上递减
    base = base / base.sum()
    reg_offset = rng.choice(day_idx, size=N_USERS, p=base)

    user_id = np.arange(1, N_USERS + 1)
    city = rng.choice(CITY_LEVELS, size=N_USERS, p=CITY_W)
    device = rng.choice(["iOS", "Android"], size=N_USERS, p=[0.38, 0.62])
    age = rng.choice(
        ["18-24", "25-30", "31-40", "40+"], size=N_USERS, p=[0.30, 0.34, 0.24, 0.12]
    )

    df = pd.DataFrame(
        {
            "user_id": user_id,
            "channel_id": channel_id,
            "reg_date": [START + timedelta(days=int(o)) for o in reg_offset],
            "city_level": city,
            "device": device,
            "age_group": age,
        }
    )
    df["reg_date"] = df["reg_date"].astype(str)
    return df.sort_values("reg_date").reset_index(drop=True)


def build_dim_product() -> pd.DataFrame:
    rows = []
    pid = 1
    for name, _w, _ctr, _cc, _cp, lo, hi in CATEGORIES:
        n_sku = {"食品饮料": 120, "美妆个护": 80, "家居日用": 60, "数码3C": 40}[name]
        subs = SUB_CATS[name]
        for i in range(n_sku):
            sub = subs[i % len(subs)]
            # 价格在对数空间均匀，贴近真实长尾
            price = float(np.exp(rng.uniform(np.log(lo), np.log(hi))))
            price = round(price, 2)
            cost_ratio = rng.uniform(0.45, 0.72)
            rows.append(
                {
                    "product_id": pid,
                    "product_name": f"{sub}-{name[:2]}{i + 1:03d}",
                    "category": name,
                    "sub_category": sub,
                    "price": price,
                    "cost": round(price * cost_ratio, 2),
                    "on_shelf_date": str(
                        START - timedelta(days=int(rng.integers(0, 400)))
                    ),
                }
            )
            pid += 1
    return pd.DataFrame(rows)


def build_user_activity(users: pd.DataFrame) -> pd.DataFrame:
    """按 tenure 衰减生成 (user_id, active_date)。

    users 已按 reg_date 升序排列，因此对给定 tenure=d，
    可活跃用户恰为「reg_date <= END - d」的前 k 个用户，可用前缀切片高效处理。
    """
    reg = pd.to_datetime(users["reg_date"])
    ch_map = {c[0]: (c[4], c[5]) for c in CHANNELS}
    quality = users["channel_id"].map(lambda x: ch_map[x][0]).values
    decay = users["channel_id"].map(lambda x: ch_map[x][1]).values

    # 周内效应：周末活跃更高
    weekday_factor = np.array(
        [0.90, 0.95, 0.97, 1.00, 1.06, 1.18, 1.12]  # 周一..周日
    )

    out_user, out_date = [], []
    reg_values = reg.values.astype("datetime64[D]")
    # 注意：users 已按 reg_date 排序，user_id 顺序被打乱，
    # 必须用 uid_arr[:k] 取对应用户，不能假设前 k 行就是 user_id 1..k
    uid_arr = users["user_id"].values

    for d in range(N_DAYS):
        # 可活跃用户：注册日 <= END - d
        cutoff = np.datetime64(END - timedelta(days=d), "D")
        k = int(np.searchsorted(reg_values, cutoff, side="right"))
        if k == 0:
            continue
        active_dates = reg_values[:k] + np.timedelta64(d, "D")
        wd = (active_dates.astype("datetime64[D]").astype(int) + 3) % 7  # 1970-01-01 是周四
        p = quality[:k] * np.power(decay[:k], d) * weekday_factor[wd]
        p = np.clip(p, 0.0, 0.95)
        if d == 0:
            p = np.ones_like(p)  # 注册当天视为必然激活，否则留存口径不干净
        hit = rng.random(k) < p
        if hit.any():
            out_user.append(uid_arr[:k][hit])
            out_date.append(active_dates[hit])

    uid = np.concatenate(out_user)
    dt = np.concatenate(out_date)
    df = pd.DataFrame({"user_id": uid, "active_date": dt.astype(str)})
    return df.sort_values(["active_date", "user_id"]).reset_index(drop=True)


def build_sessions(act: pd.DataFrame) -> pd.DataFrame:
    """每个 (用户, 活跃日) 产生 1~2 个品类会话。"""
    n = len(act)
    n_sess = rng.choice([1, 1, 1, 2], size=n)  # 平均 1.25 个
    rep_user = np.repeat(act["user_id"].values, n_sess)
    rep_ch = np.repeat(act["channel_id"].values, n_sess)
    rep_date = np.repeat(act["active_date"].values, n_sess)
    m = len(rep_user)

    cat_idx = rng.choice(len(CATEGORIES), size=m, p=CAT_W)
    sess = pd.DataFrame(
        {
            "session_seq": np.arange(1, m + 1),
            "user_id": rep_user,
            "channel_id": rep_ch,
            "session_date": rep_date,
            "cat_idx": cat_idx,
        }
    )
    # session_id 便于追踪：U{user_id}_{date}_{seq}
    sess["session_id"] = (
        "S" + sess["user_id"].astype(str) + "_" + sess["session_date"] + "_"
        + sess.groupby(["user_id", "session_date"]).cumcount().add(1).astype(str)
    )
    return sess.reset_index(drop=True)


def build_events(sess: pd.DataFrame, prod: pd.DataFrame) -> tuple[pd.DataFrame, pd.DataFrame]:
    """按 session 生成嵌套漏斗事件，并从支付事件派生订单。

    prod 必须由外部传入，不能在这里再调一次 build_dim_product()。
    【已修 bug】原实现内部重复调用了一次 build_dim_product()，而它依赖全局 rng，
    第二次抽样拿到的是**另一套价格**，导致订单金额与订单商品的主数据价格完全对不上
    （13.3 万单无一笔一致，38% 订单毛利为负，中高价格带毛利率 −7.97%）。
    这类问题在数仓里表现为"订单表与商品维表对不上"，是典型的口径断点。
    """
    m = len(sess)
    cat_idx = sess["cat_idx"].values

    ctr = np.array([CATEGORIES[i][2] for i in range(len(CATEGORIES))])[cat_idx]
    c2c = np.array([CATEGORIES[i][3] for i in range(len(CATEGORIES))])[cat_idx]
    c2p = np.array([CATEGORIES[i][4] for i in range(len(CATEGORIES))])[cat_idx]

    # 渠道质量体现在"点击意愿"上：高质量渠道用户目标更明确
    conv_mult = np.array([CHANNEL_CONV[c] for c in sess["channel_id"].values])
    ctr = np.clip(ctr * conv_mult, 0.02, 0.85)

    n_pv = rng.integers(1, 13, size=m)  # 每个会话 1~12 次曝光
    n_click = rng.binomial(n_pv, ctr)
    n_cart = rng.binomial(n_click, c2c)
    n_pay = rng.binomial(n_cart, c2p)

    # 订单号与事件号用全局递增，保证唯一
    seg_user = [sess["user_id"].values] * 4
    seg_sess = [sess["session_id"].values] * 4
    seg_cat = [cat_idx] * 4
    seg_date = [sess["session_date"].values] * 4
    seg_n = [n_pv, n_click, n_cart, n_pay]
    seg_type = ["pv", "click", "add_cart", "pay"]

    ev_user = np.concatenate([np.repeat(seg_user[i], seg_n[i]) for i in range(4)])
    ev_sess = np.concatenate([np.repeat(seg_sess[i], seg_n[i]) for i in range(4)])
    ev_cat = np.concatenate([np.repeat(seg_cat[i], seg_n[i]) for i in range(4)])
    ev_date = np.concatenate([np.repeat(seg_date[i], seg_n[i]) for i in range(4)])
    ev_type = np.concatenate(
        [np.repeat(np.full(m, seg_type[i], dtype=object), seg_n[i]) for i in range(4)]
    )
    ev_type = ev_type.astype(object)

    n_ev = len(ev_user)

    # 商品：在该品类内按价格倾向抽样（便宜商品曝光更多）
    # 注意：必须复用外部传入的 prod，保证订单金额用的价格 == 落库的主数据价格
    prod_by_cat = {c: prod.loc[prod.category == c, ["product_id", "price"]]
                   for c in CAT_NAMES}
    ev_product = np.empty(n_ev, dtype=np.int64)
    ev_price = np.empty(n_ev, dtype=float)
    for ci, cname in enumerate(CAT_NAMES):
        mask = ev_cat == ci
        cnt = int(mask.sum())
        if cnt == 0:
            continue
        sub = prod_by_cat[cname]
        # 曝光概率与价格成反比（便宜货被看得多）
        w = 1.0 / np.sqrt(sub.price.values)
        w = w / w.sum()
        pick = rng.choice(len(sub), size=cnt, p=w)
        ev_product[mask] = sub.product_id.values[pick]
        ev_price[mask] = sub.price.values[pick]

    # 事件时间：当天 08:00~23:59 随机
    sec = rng.integers(8 * 3600, 24 * 3600, size=n_ev)
    ev_time = [
        f"{d} {s // 3600:02d}:{(s % 3600) // 60:02d}:{s % 60:02d}"
        for d, s in zip(ev_date, sec)
    ]

    events = pd.DataFrame(
        {
            "event_id": np.arange(1, n_ev + 1),
            "user_id": ev_user,
            "session_id": ev_sess,
            "event_time": ev_time,
            "event_date": ev_date,
            "event_type": ev_type,
            "category": [CAT_NAMES[i] for i in ev_cat],
            "product_id": ev_product,
            "price": ev_price,
        }
    )
    # 让同一 session 内事件时间有序（点击晚于曝光等），便于路径分析
    events["_o"] = events.groupby("session_id").cumcount()
    events = events.sort_values(["event_date", "session_id", "_o"]).drop(columns="_o")
    events["event_id"] = np.arange(1, len(events) + 1)

    # ---- 订单：由 pay 事件派生 ----
    pays = events[events.event_type == "pay"].copy()
    qty = rng.choice([1, 1, 1, 2, 3], size=len(pays))
    amount = np.round(pays["price"].values * qty, 2)
    # 少量退款/取消，支撑"有效订单"口径讨论
    r = rng.random(len(pays))
    status = np.where(r < 0.045, "refund", np.where(r < 0.075, "cancel", "paid"))

    orders = pd.DataFrame(
        {
            "order_id": [f"O{1000000 + i}" for i in range(len(pays))],
            "user_id": pays["user_id"].values,
            "product_id": pays["product_id"].values,
            "category": pays["category"].values,
            "order_time": pays["event_time"].values,
            "order_date": pays["event_date"].values,
            "quantity": qty,
            "amount": amount,
            "status": status,
        }
    ).sort_values("order_time").reset_index(drop=True)
    orders["order_id"] = [f"O{1000000 + i}" for i in range(len(orders))]

    return events, orders


DDL = """
DROP TABLE IF EXISTS dim_channel;
CREATE TABLE dim_channel (
    channel_id   INTEGER PRIMARY KEY,
    channel_name TEXT NOT NULL,
    channel_type TEXT NOT NULL,
    note         TEXT
);

DROP TABLE IF EXISTS dim_user;
CREATE TABLE dim_user (
    user_id     INTEGER PRIMARY KEY,
    channel_id  INTEGER NOT NULL,
    reg_date    TEXT NOT NULL,      -- YYYY-MM-DD
    city_level  TEXT NOT NULL,
    device      TEXT NOT NULL,
    age_group   TEXT NOT NULL
);

DROP TABLE IF EXISTS dim_product;
CREATE TABLE dim_product (
    product_id    INTEGER PRIMARY KEY,
    product_name  TEXT NOT NULL,
    category      TEXT NOT NULL,
    sub_category  TEXT NOT NULL,
    price         REAL NOT NULL,
    cost          REAL NOT NULL,
    on_shelf_date TEXT NOT NULL
);

DROP TABLE IF EXISTS dwd_event;
CREATE TABLE dwd_event (
    event_id   INTEGER PRIMARY KEY,
    user_id    INTEGER NOT NULL,
    session_id TEXT NOT NULL,
    event_time TEXT NOT NULL,
    event_date TEXT NOT NULL,
    event_type TEXT NOT NULL,       -- pv / click / add_cart / pay
    category   TEXT NOT NULL,
    product_id INTEGER NOT NULL,
    price      REAL NOT NULL
);

DROP TABLE IF EXISTS dwd_order;
CREATE TABLE dwd_order (
    order_id   TEXT PRIMARY KEY,
    user_id    INTEGER NOT NULL,
    product_id INTEGER NOT NULL,
    category   TEXT NOT NULL,
    order_time TEXT NOT NULL,
    order_date TEXT NOT NULL,
    quantity   INTEGER NOT NULL,
    amount     REAL NOT NULL,
    status     TEXT NOT NULL        -- paid / refund / cancel
);

CREATE INDEX idx_user_reg ON dim_user(reg_date);
CREATE INDEX idx_user_ch ON dim_user(channel_id);
CREATE INDEX idx_ev_user ON dwd_event(user_id);
CREATE INDEX idx_ev_date ON dwd_event(event_date);
CREATE INDEX idx_ev_type ON dwd_event(event_type);
CREATE INDEX idx_ev_cat ON dwd_event(category);
CREATE INDEX idx_ord_user ON dwd_order(user_id);
CREATE INDEX idx_ord_date ON dwd_order(order_date);
CREATE INDEX idx_ord_status ON dwd_order(status);
CREATE INDEX idx_prod_cat ON dim_product(category);
"""


def main() -> None:
    t0 = time.time()
    os.makedirs(os.path.dirname(DB_PATH), exist_ok=True)
    if os.path.exists(DB_PATH):
        os.remove(DB_PATH)

    print("[1/5] 渠道 / 商品 / 用户维表 ...")
    ch = build_dim_channel()
    prod = build_dim_product()
    users = build_dim_user()
    print(f"      用户 {len(users):,} / 商品 {len(prod):,} / 渠道 {len(ch)}")

    print("[2/5] 生成用户活跃日（tenure 衰减）...")
    act = build_user_activity(users)
    act = act.merge(users[["user_id", "channel_id"]], on="user_id", how="left")
    print(f"      活跃记录 {len(act):,}（人均 {len(act) / len(users):.1f} 天）")

    print("[3/5] 生成会话与行为漏斗 ...")
    sess = build_sessions(act)
    events, orders = build_events(sess, prod)
    print(f"      会话 {len(sess):,} / 事件 {len(events):,} / 订单 {len(orders):,}")

    print("[4/5] 写入 SQLite ...")
    conn = sqlite3.connect(DB_PATH)
    conn.executescript(DDL)
    for name, df in [
        ("dim_channel", ch[["channel_id", "channel_name", "channel_type", "note"]]),
        ("dim_user", users),
        ("dim_product", prod),
        ("dwd_event", events),
        ("dwd_order", orders),
    ]:
        df.to_sql(name, conn, if_exists="append", index=False, chunksize=20000)
    conn.commit()

    print("[5/5] 校验 ...")
    cur = conn.cursor()
    for name in ["dim_channel", "dim_user", "dim_product", "dwd_event", "dwd_order"]:
        n = cur.execute(f"SELECT COUNT(*) FROM {name}").fetchone()[0]
        print(f"      {name:14s} {n:>9,} 行")

    q = """
    SELECT event_type, COUNT(*) n FROM dwd_event GROUP BY event_type
    ORDER BY n DESC
    """
    print("\n      漏斗总量：")
    for t, n in cur.execute(q).fetchall():
        print(f"        {t:9s} {n:>9,}")

    q2 = """
    SELECT status, COUNT(*) n, ROUND(SUM(amount), 2) gmv
    FROM dwd_order GROUP BY status ORDER BY n DESC
    """
    print("\n      订单状态分布：")
    for s, n, g in cur.execute(q2).fetchall():
        print(f"        {s:8s} {n:>8,} 单  GMV {g:>14,.2f}")

    q3 = """
    SELECT c.channel_name,
           COUNT(DISTINCT u.user_id) users,
           ROUND(AVG(o.amt), 2) arpu
    FROM dim_user u
    JOIN dim_channel c ON c.channel_id = u.channel_id
    LEFT JOIN (
        SELECT user_id, SUM(amount) amt FROM dwd_order
        WHERE status = 'paid' GROUP BY user_id
    ) o ON o.user_id = u.user_id
    GROUP BY c.channel_name ORDER BY users DESC
    """
    print("\n      渠道规模与 ARPU：")
    for name, u, a in cur.execute(q3).fetchall():
        print(f"        {name:14s} 用户 {u:>6,}  ARPU {a if a else 0:>8.2f}")

    conn.close()
    print(f"\n完成，耗时 {time.time() - t0:.1f}s -> {DB_PATH}")


if __name__ == "__main__":
    main()
