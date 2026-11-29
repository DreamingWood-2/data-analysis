-- =====================================================================
-- 04_ads.sql ｜ ADS 应用层（Application Data Service）
-- =====================================================================
-- 职责：面向**具体看板/报表**拼装宽表，把 DWS 的多个主题 JOIN 到一起，
--       并把比率类指标算好。上层（Streamlit）只做 SELECT + 画图，不写业务逻辑。
--
-- 为什么比率放在 ADS 而不是 DWS：
--   比率是「指标的派生」，同一批基础度量（GMV / DAU / 订单）会被不同看板
--   用不同分母组合。放在最上层改口径的成本最低，也避免了"改一个比率要重跑全仓"。
--
-- 输出 5 张表：
--   ads_overview_daily     大盘日报（4 视图之「大盘」）
--   ads_channel_daily      渠道日报（4 视图之「渠道」）
--   ads_category_daily     品类日报（4 视图之「品类」）
--   ads_product_health     商品健康度（替代「库存健康」，本数据集无库存表）
--   ads_metric_summary     12 项指标全周期汇总（长表，供指标字典取基线）
-- =====================================================================

-- ---------------------------------------------------------------------
-- 0. 公共日历：只取有数据的区间，且用日期维补全无单日
--    这样折线不会因为某天零成交而断裂（断裂会被误读成数据缺失）
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS tmp_cal;
CREATE TABLE tmp_cal AS
SELECT date_key, dow_name, is_weekend
FROM dwd_dim_date
WHERE date_key BETWEEN (SELECT MIN(event_date) FROM dwd_event)
                   AND (SELECT MAX(event_date) FROM dwd_event);

-- ---------------------------------------------------------------------
-- 1. 大盘日报
--    ⚠️ 关键口径：DAU / 买家数 必须从明细去重，不能把各渠道的 dau 相加。
--       原因：一个用户可能在不同渠道各活跃一次（跨端/跨活动归因），
--       直接 SUM 会重复计数，导致大盘 DAU 虚高、ARPU 虚低。
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS ads_overview_daily;
CREATE TABLE ads_overview_daily AS
WITH ev AS (
    SELECT event_date AS date_key,
           COUNT(DISTINCT user_id)                                     AS dau,
           SUM(CASE WHEN event_type = 'pv'       THEN 1 ELSE 0 END)    AS pv_cnt,
           SUM(CASE WHEN event_type = 'click'    THEN 1 ELSE 0 END)    AS click_cnt,
           SUM(CASE WHEN event_type = 'add_cart' THEN 1 ELSE 0 END)    AS cart_cnt,
           SUM(CASE WHEN event_type = 'pay'      THEN 1 ELSE 0 END)    AS pay_cnt
    FROM dwd_event
    GROUP BY event_date
),
nu AS (
    SELECT reg_date AS date_key, COUNT(*) AS new_users
    FROM dwd_user GROUP BY reg_date
),
od AS (
    SELECT date_key,
           SUM(gmv)           AS gmv,
           SUM(net_gmv)       AS net_gmv,
           SUM(orders)        AS orders,
           SUM(valid_orders)  AS valid_orders,
           SUM(valid_units)   AS units,
           SUM(gross_profit)  AS gross_profit,
           SUM(refund_orders) AS refund_orders,
           SUM(refund_amount) AS refund_amount
    FROM dws_trade_1d_channel GROUP BY date_key
),
byr AS (
    SELECT order_date AS date_key, COUNT(DISTINCT user_id) AS buyers
    FROM dwd_order WHERE is_valid_order = 1 GROUP BY order_date
)
SELECT
    c.date_key,
    c.dow_name,
    c.is_weekend,
    COALESCE(ev.dau, 0)          AS dau,
    COALESCE(nu.new_users, 0)    AS new_users,
    COALESCE(ev.pv_cnt, 0)       AS pv,
    COALESCE(ev.click_cnt, 0)    AS clicks,
    COALESCE(ev.cart_cnt, 0)     AS add_carts,
    COALESCE(od.gmv, 0)          AS gmv,
    COALESCE(od.net_gmv, 0)      AS net_gmv,
    COALESCE(od.orders, 0)       AS orders,
    COALESCE(od.valid_orders, 0) AS valid_orders,
    COALESCE(od.units, 0)        AS units,
    COALESCE(byr.buyers, 0)      AS buyers,
    COALESCE(od.gross_profit, 0) AS gross_profit,
    COALESCE(od.refund_orders, 0) AS refund_orders,
    COALESCE(od.refund_amount, 0) AS refund_amount,
    -- ===== 派生比率（口径见 docs/指标字典.md）=====
    ROUND(1.0 * COALESCE(ev.click_cnt, 0) / NULLIF(ev.pv_cnt, 0), 6)      AS ctr,
    ROUND(1.0 * COALESCE(ev.cart_cnt, 0) / NULLIF(ev.click_cnt, 0), 6)    AS cart_rate,
    ROUND(1.0 * COALESCE(byr.buyers, 0) / NULLIF(ev.dau, 0), 6)           AS pay_conv_rate,
    ROUND(1.0 * COALESCE(od.net_gmv, 0) / NULLIF(od.valid_orders, 0), 2)  AS aov,
    ROUND(1.0 * COALESCE(od.net_gmv, 0) / NULLIF(ev.dau, 0), 2)           AS arpu,
    ROUND(1.0 * COALESCE(od.net_gmv, 0) / NULLIF(byr.buyers, 0), 2)       AS arppu,
    ROUND(1.0 * COALESCE(od.gross_profit, 0) / NULLIF(od.net_gmv, 0), 6)  AS gross_margin_rate,
    ROUND(1.0 * COALESCE(od.refund_orders, 0) / NULLIF(od.orders, 0), 6)  AS refund_rate
FROM tmp_cal c
LEFT JOIN ev  ON ev.date_key  = c.date_key
LEFT JOIN nu  ON nu.date_key  = c.date_key
LEFT JOIN od  ON od.date_key  = c.date_key
LEFT JOIN byr ON byr.date_key = c.date_key;

CREATE UNIQUE INDEX pk_ads_overview ON ads_overview_daily(date_key);

-- ---------------------------------------------------------------------
-- 2. 渠道日报
--    渠道视角关心的是「同样一块流量，哪个渠道更值钱」，
--    所以除规模指标外必须带 ARPU / AOV / 支付转化率 / 退款率 四个效率指标。
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS ads_channel_daily;
CREATE TABLE ads_channel_daily AS
SELECT
    t.date_key,
    t.channel_id,
    t.channel_name,
    t.channel_type,
    COALESCE(f.dau, 0)            AS dau,
    COALESCE(f.pv_cnt, 0)         AS pv,
    COALESCE(f.click_cnt, 0)      AS clicks,
    COALESCE(f.cart_cnt, 0)       AS add_carts,
    COALESCE(f.sessions, 0)       AS sessions,
    COALESCE(t.orders, 0)         AS orders,
    COALESCE(t.valid_orders, 0)   AS valid_orders,
    COALESCE(t.buyers, 0)         AS buyers,
    COALESCE(t.gmv, 0)            AS gmv,
    COALESCE(t.net_gmv, 0)        AS net_gmv,
    COALESCE(t.gross_profit, 0)   AS gross_profit,
    COALESCE(t.refund_orders, 0)  AS refund_orders,
    ROUND(1.0 * COALESCE(f.click_cnt, 0) / NULLIF(f.pv_cnt, 0), 6)     AS ctr,
    ROUND(1.0 * COALESCE(f.cart_cnt, 0) / NULLIF(f.click_cnt, 0), 6)   AS cart_rate,
    ROUND(1.0 * COALESCE(t.buyers, 0) / NULLIF(f.dau, 0), 6)           AS pay_conv_rate,
    ROUND(1.0 * COALESCE(t.net_gmv, 0) / NULLIF(t.valid_orders, 0), 2) AS aov,
    ROUND(1.0 * COALESCE(t.net_gmv, 0) / NULLIF(f.dau, 0), 2)          AS arpu,
    ROUND(1.0 * COALESCE(t.net_gmv, 0) / NULLIF(t.buyers, 0), 2)       AS arppu,
    ROUND(1.0 * COALESCE(t.gross_profit, 0) / NULLIF(t.net_gmv, 0), 6) AS gross_margin_rate,
    ROUND(1.0 * COALESCE(t.refund_orders, 0) / NULLIF(t.orders, 0), 6) AS refund_rate
FROM dws_trade_1d_channel t
LEFT JOIN dws_traffic_1d_channel f
       ON f.date_key = t.date_key AND f.channel_id = t.channel_id;

CREATE UNIQUE INDEX pk_ads_channel ON ads_channel_daily(date_key, channel_id);
CREATE INDEX        idx_ads_channel_date ON ads_channel_daily(date_key);

-- ---------------------------------------------------------------------
-- 3. 品类日报
--    加两个结构指标：
--      sku_on_shelf  当日在架 SKU 数（用 on_shelf_date <= date_key 判断）
--      sku_sell_rate 当日动销率 = 当日有成交 SKU / 在架 SKU
--      gmv_share     品类 GMV 占比（当日内）
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS ads_category_daily;
CREATE TABLE ads_category_daily AS
WITH sku AS (
    SELECT c.date_key, p.category, COUNT(*) AS sku_on_shelf
    FROM tmp_cal c
    JOIN dwd_product p ON p.on_shelf_date <= c.date_key
    GROUP BY c.date_key, p.category
),
day_total AS (
    SELECT date_key, SUM(net_gmv) AS day_gmv FROM dws_category_1d GROUP BY date_key
)
SELECT
    c.date_key,
    cat.category,
    COALESCE(s.sku_on_shelf, 0)                        AS sku_on_shelf,
    COALESCE(g.sku_active, 0)                          AS sku_active,
    COALESCE(g.valid_orders, 0)                        AS valid_orders,
    COALESCE(g.units, 0)                               AS units,
    COALESCE(g.net_gmv, 0)                             AS net_gmv,
    COALESCE(g.gross_profit, 0)                        AS gross_profit,
    ROUND(1.0 * COALESCE(g.sku_active, 0)
          / NULLIF(COALESCE(s.sku_on_shelf, 0), 0), 6) AS sku_sell_rate,
    ROUND(1.0 * COALESCE(g.net_gmv, 0)
          / NULLIF(d.day_gmv, 0), 6)                   AS gmv_share,
    ROUND(1.0 * COALESCE(g.net_gmv, 0)
          / NULLIF(g.valid_orders, 0), 2)              AS aov,
    ROUND(1.0 * COALESCE(g.gross_profit, 0)
          / NULLIF(g.net_gmv, 0), 6)                   AS gross_margin_rate
FROM tmp_cal c
CROSS JOIN (SELECT DISTINCT category FROM dwd_product) cat
LEFT JOIN sku       s ON s.date_key = c.date_key AND s.category = cat.category
LEFT JOIN dws_category_1d g ON g.date_key = c.date_key AND g.category = cat.category
LEFT JOIN day_total d ON d.date_key = c.date_key;

CREATE UNIQUE INDEX pk_ads_cat ON ads_category_daily(date_key, category);
CREATE INDEX        idx_ads_cat_date ON ads_category_daily(date_key);

-- ---------------------------------------------------------------------
-- 4. 商品健康度（替代「库存健康」）
--    本数据集没有库存/入库表，无法算库存周转天数 —— 这一点必须如实说明，
--    不能编一个"周转天数"出来。可用的是「动销 / 滞销 / 毛利结构」，
--    对商品运营同样是最常用的健康度判断。
--
--    口径：滚动 30 天（相对数据最大日期，不是相对今天）
--      units_30d = 0        → 近 30 天无成交，判为滞销
--      days_since_last_sale → 距最近一次成交的天数（无成交则取数据总窗口长度）
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS ads_product_health;
CREATE TABLE ads_product_health AS
WITH b AS (SELECT MAX(order_date) AS d1 FROM dwd_order),
w AS (
    SELECT
        p.product_id,
        p.product_name,
        p.category,
        p.sub_category,
        p.price,
        p.cost,
        p.price_band,
        p.gross_margin_rate                                    AS margin_rate_price,  -- 标价口径
        COALESCE(SUM(s.units), 0)                              AS units_30d,
        ROUND(COALESCE(SUM(s.net_gmv), 0), 2)                  AS net_gmv_30d,
        ROUND(COALESCE(SUM(s.gross_profit), 0), 2)             AS gross_profit_30d,
        MAX(s.date_key)                                        AS last_sale_date
    FROM dwd_product p
    LEFT JOIN dws_product_1d s
           ON s.product_id = p.product_id
          AND s.date_key >  date((SELECT d1 FROM b), '-30 day')
          AND s.date_key <= (SELECT d1 FROM b)
    GROUP BY p.product_id, p.product_name, p.category, p.sub_category,
             p.price, p.cost, p.price_band, p.gross_margin_rate
)
SELECT
    w.*,
    COALESCE(
        CAST(julianday((SELECT d1 FROM b)) - julianday(w.last_sale_date) AS INTEGER),
        -- 窗口内从未成交：按整个数据窗口长度计，而不是 NULL（否则排序会把它甩到最后）
        CAST(julianday((SELECT d1 FROM b))
             - julianday((SELECT MIN(order_date) FROM dwd_order)) AS INTEGER) + 1
    )                                                              AS days_since_last_sale,
    CASE WHEN w.units_30d = 0 THEN '滞销' ELSE '动销' END          AS sale_status,
    ROUND(1.0 * w.gross_profit_30d / NULLIF(w.net_gmv_30d, 0), 6)   AS margin_rate_actual  -- 实收口径
FROM w;

CREATE UNIQUE INDEX pk_ads_prodhl ON ads_product_health(product_id);
CREATE INDEX        idx_ads_prodhl_cat ON ads_product_health(category, sale_status);

-- ---------------------------------------------------------------------
-- 5. 12 项指标全周期汇总（长表）
--    这张表是「指标字典」的数据侧落点：
--    字典里写的基线值，都能在这里复现，避免文档与数据脱节。
--    分层：结果 4 项 / 过程 4 项 / 用户 2 项 / 商品 2 项
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS ads_metric_summary;
CREATE TABLE ads_metric_summary (
    metric_code   TEXT PRIMARY KEY,
    metric_name   TEXT NOT NULL,
    metric_layer  TEXT NOT NULL,   -- 结果 / 过程 / 用户 / 商品
    metric_value  REAL,
    unit          TEXT,
    caliber_note  TEXT
);

INSERT INTO ads_metric_summary
    (metric_code, metric_name, metric_layer, metric_value, unit, caliber_note)
WITH
t AS (   -- 全周期交易
    SELECT SUM(gmv) gmv, SUM(net_gmv) net_gmv, SUM(orders) orders,
           SUM(valid_orders) valid_orders, SUM(valid_units) units,
           SUM(gross_profit) gross_profit, SUM(refund_orders) refund_orders
    FROM dws_trade_1d_channel
),
f AS (   -- 全周期流量（次数口径）
    SELECT SUM(pv_cnt) pv, SUM(click_cnt) clicks, SUM(cart_cnt) carts,
           SUM(pay_cnt) pays
    FROM dws_traffic_1d_channel
),
d AS (   -- 大盘日均活跃
    SELECT AVG(dau) avg_dau FROM ads_overview_daily
),
au AS (  -- 全周期去重活跃用户（支付转化率的分母）
    SELECT COUNT(DISTINCT user_id) active_users FROM dwd_event
),
bd AS (  -- 全周期去重支付买家（不能 SUM 日买家，会重复计人）
    SELECT COUNT(DISTINCT user_id) buyers FROM dwd_order WHERE is_valid_order = 1
),
r AS (   -- 留存（只取观察期完整的 cohort，否则末段假性下跌）
    SELECT SUM(d1_users) * 1.0 / NULLIF(SUM(cohort_users), 0) d1_rate,
           SUM(d7_users) * 1.0 / NULLIF(SUM(cohort_users), 0) d7_rate
    FROM dws_user_retention WHERE is_obs_d7 = 1
),
rp AS (  -- 复购（只取观察期完整的 cohort）
    SELECT SUM(repurchase_users) * 1.0 / NULLIF(SUM(cohort_users), 0) rep_rate
    FROM dws_user_repurchase WHERE is_obs_d7 = 1
),
ph AS (  -- 商品健康
    SELECT
        (SELECT COUNT(*) FROM dwd_product) AS sku_total,
        -- 30 日累计动销率在本数据集恒为 100%（300 个 SKU、13 万订单，没有卖不动的），
        -- 指标退化成常数没有监控价值。改用「日动销 SKU 数的均值 ÷ 在架 SKU」，
        -- 它反映的是选品覆盖广度，且日间有波动（61%~94%），才看得出异常。
        COALESCE((SELECT AVG(c) FROM (
            SELECT date_key, COUNT(DISTINCT product_id) AS c
            FROM dws_product_1d GROUP BY date_key)), 0) AS avg_daily_sku_sold
)
SELECT 'GMV',          '成交总额',     '结果', ROUND(t.gmv, 2),       '元',    '含退款与取消的全部下单金额'                     FROM t
UNION ALL
SELECT 'NET_GMV',      '有效GMV',      '结果', ROUND(t.net_gmv, 2),   '元',    '仅 status=paid 的成交金额（净成交）'             FROM t
UNION ALL
SELECT 'VALID_ORDERS', '有效订单量',   '结果', t.valid_orders,        '单',    '仅 status=paid 的订单数'                        FROM t
UNION ALL
SELECT 'AOV',          '客单价',       '结果', ROUND(t.net_gmv / NULLIF(t.valid_orders, 0), 2), '元/单', '有效GMV ÷ 有效订单量'        FROM t
UNION ALL
SELECT 'DAU',          '日均活跃用户', '过程', ROUND(d.avg_dau, 0),   '人',    '按日去重活跃用户后取均值（非累计去重）'           FROM d
UNION ALL
SELECT 'CTR',          '曝光点击率',   '过程', ROUND(1.0 * f.clicks / NULLIF(f.pv, 0), 6),    '比率', '点击次数 ÷ 曝光次数（按次数，非按人）'   FROM f
UNION ALL
SELECT 'CART_RATE',    '加购率',       '过程', ROUND(1.0 * f.carts / NULLIF(f.clicks, 0), 6), '比率', '加购次数 ÷ 点击次数'                    FROM f
UNION ALL
SELECT 'PAY_CONV',     '支付转化率',   '过程', ROUND(1.0 * bd.buyers / NULLIF(au.active_users, 0), 6), '比率', '支付买家数 ÷ 活跃用户数（期间去重，非日活人次）' FROM bd, au
UNION ALL
SELECT 'D1_RET',       '次日留存率',   '用户', ROUND(r.d1_rate, 6),   '比率', '注册次日仍活跃 ÷ 当日注册（仅取观察完整 cohort）'   FROM r
UNION ALL
SELECT 'REP7',         '7日复购率',    '用户', ROUND(rp.rep_rate, 6), '比率', '首单后 7 日内再次有效下单 ÷ 首单用户'             FROM rp
UNION ALL
SELECT 'SKU_SELL',     '日均SKU动销率', '商品', ROUND(1.0 * ph.avg_daily_sku_sold / NULLIF(ph.sku_total, 0), 6), '比率', '日均有成交 SKU 数 ÷ 在架 SKU（30 日累计口径恒为 100%，见文档说明）' FROM ph
UNION ALL
SELECT 'GROSS_MARGIN', '毛利率',       '商品', ROUND(1.0 * t.gross_profit / NULLIF(t.net_gmv, 0), 6), '比率', '(有效GMV − 成本) ÷ 有效GMV（实收口径）' FROM t;
