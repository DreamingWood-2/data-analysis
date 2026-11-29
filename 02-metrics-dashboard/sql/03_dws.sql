-- =====================================================================
-- 03_dws.sql ｜ DWS 汇总层（Data Warehouse Summary）
-- =====================================================================
-- 职责：按**分析主题**做轻度汇总，粒度比 DWD 粗一层，但仍然是"可复算"的。
--       一个 DWS 表 = 一个主题域 × 一个统计周期 × 一组维度。
--       ADS 层只做拼装和取数，不再做任何 GROUP BY 重算 —— 
--       这是"指标口径唯一"的技术保证：同一个指标只有一处定义。
--
-- 主题划分（对应分析视角）：
--   流量主题  dws_traffic_1d_channel   日 × 渠道：曝光/点击/加购/支付 的量与人
--   交易主题  dws_trade_1d_channel     日 × 渠道：GMV/有效GMV/订单/买家/毛利
--   用户主题  dws_user_retention       cohort（注册日 × 渠道）：次留 / 7 留
--            dws_user_repurchase       cohort（首单日 × 渠道）：7 日复购
--   商品主题  dws_category_1d          日 × 品类：销量/销售额/动销 SKU/毛利
--            dws_product_1d           日 × 商品：销量/销售额（供滞销与动销率）
--
-- 命名约定：
--   _1d_    日粒度（daily）
--   _1h_    小时粒度（本项目未用）
--   cohort  按自然入组日期分组（不是统计日，不能按 date_key 过滤）
-- =====================================================================

-- ---------------------------------------------------------------------
-- 1. 流量主题：日 × 渠道
--    同时保留「量」（次数）和「人」（去重用户），因为：
--      · CTR / 加购率 按**次数**算更稳定（不受一人多看影响）
--      · 支付转化率 按**人**算才符合业务口径（有多少人最终下单）
--    这两个口径混用是面试最常见的陷阱，所以一次存全。
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS dws_traffic_1d_channel;
CREATE TABLE dws_traffic_1d_channel AS
SELECT
    e.event_date                                              AS date_key,
    e.channel_id,
    e.channel_name,
    e.channel_type,
    COUNT(DISTINCT e.user_id)                                 AS dau,
    SUM(CASE WHEN e.event_type = 'pv'       THEN 1 ELSE 0 END) AS pv_cnt,
    SUM(CASE WHEN e.event_type = 'click'    THEN 1 ELSE 0 END) AS click_cnt,
    SUM(CASE WHEN e.event_type = 'add_cart' THEN 1 ELSE 0 END) AS cart_cnt,
    SUM(CASE WHEN e.event_type = 'pay'      THEN 1 ELSE 0 END) AS pay_cnt,
    COUNT(DISTINCT CASE WHEN e.event_type = 'pv'       THEN e.user_id END) AS pv_users,
    COUNT(DISTINCT CASE WHEN e.event_type = 'click'    THEN e.user_id END) AS click_users,
    COUNT(DISTINCT CASE WHEN e.event_type = 'add_cart' THEN e.user_id END) AS cart_users,
    COUNT(DISTINCT CASE WHEN e.event_type = 'pay'      THEN e.user_id END) AS pay_users,
    COUNT(DISTINCT e.session_id)                              AS sessions
FROM dwd_event e
GROUP BY e.event_date, e.channel_id, e.channel_name, e.channel_type;

CREATE UNIQUE INDEX pk_dws_traffic ON dws_traffic_1d_channel(date_key, channel_id);
CREATE INDEX        idx_dws_traffic_date ON dws_traffic_1d_channel(date_key);

-- ---------------------------------------------------------------------
-- 2. 交易主题：日 × 渠道
--    核心设计：退款单、取消单**留在同一张表**，只做标记不做过滤。
--    这样 GMV（含退款）/ 有效GMV（净成交）/ 退款率 三个指标同源，
--    永远不会出现"两个看板 GMV 不一致"的问题。
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS dws_trade_1d_channel;
CREATE TABLE dws_trade_1d_channel AS
SELECT
    o.order_date                                              AS date_key,
    o.channel_id,
    o.channel_name,
    o.channel_type,
    -- 结果指标
    ROUND(SUM(o.amount), 2)                                   AS gmv,           -- 含退款/取消
    ROUND(SUM(CASE WHEN o.is_valid_order = 1 THEN o.amount ELSE 0 END), 2) AS net_gmv,  -- 有效GMV
    COUNT(*)                                                  AS orders,        -- 全部下单
    SUM(o.is_valid_order)                                     AS valid_orders,  -- 有效单
    COUNT(DISTINCT CASE WHEN o.is_valid_order = 1 THEN o.user_id END) AS buyers,       -- 支付买家数
    SUM(o.quantity)                                           AS units,
    SUM(CASE WHEN o.is_valid_order = 1 THEN o.quantity ELSE 0 END) AS valid_units,
    ROUND(SUM(CASE WHEN o.is_valid_order = 1 THEN o.gross_profit ELSE 0 END), 2) AS gross_profit,
    -- 逆向指标（口径可解释）
    ROUND(SUM(CASE WHEN o.status = 'refund' THEN o.amount ELSE 0 END), 2) AS refund_amount,
    SUM(CASE WHEN o.status = 'refund' THEN 1 ELSE 0 END)      AS refund_orders,
    ROUND(SUM(CASE WHEN o.status = 'cancel' THEN o.amount ELSE 0 END), 2) AS cancel_amount,
    SUM(CASE WHEN o.status = 'cancel' THEN 1 ELSE 0 END)      AS cancel_orders
FROM dwd_order o
GROUP BY o.order_date, o.channel_id, o.channel_name, o.channel_type;

CREATE UNIQUE INDEX pk_dws_trade ON dws_trade_1d_channel(date_key, channel_id);
CREATE INDEX        idx_dws_trade_date ON dws_trade_1d_channel(date_key);

-- ---------------------------------------------------------------------
-- 3. 用户主题 A：留存（cohort 口径）
--    分母 = 注册日当天的注册用户数（这批人入组）
--    分子 = 这批人里第 N 天仍有任意行为事件的去重用户数
--
--    ⚠️ 观察窗：注册日 + N 天 必须 ≤ 数据最大日期，否则这一格是"还没到观察期"，
--       不是"留存为 0"。所以额外输出 is_obs_d1 / is_obs_d7，
--       下游必须用这两个标记过滤，否则曲线末段会假性暴跌。
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS dws_user_retention;
CREATE TABLE dws_user_retention AS
WITH cohort AS (
    SELECT reg_date, channel_id, COUNT(*) AS cohort_users
    FROM dwd_user
    GROUP BY reg_date, channel_id
),
act AS (
    SELECT u.reg_date, u.channel_id, e.tenure_days, COUNT(DISTINCT e.user_id) AS users
    FROM dwd_event e
    JOIN dwd_user  u ON u.user_id = e.user_id
    WHERE e.tenure_days IN (1, 7)
    GROUP BY u.reg_date, u.channel_id, e.tenure_days
),
mx AS (
    -- 用标量子查询取数据边界，避免 FROM 两张大表造成笛卡尔积
    SELECT (SELECT MAX(event_date) FROM dwd_event) AS max_date,
           (SELECT MAX(order_date) FROM dwd_order) AS max_order_date
)
SELECT
    c.reg_date,
    c.channel_id,
    ch.channel_name,
    c.cohort_users,
    COALESCE(MAX(CASE WHEN a.tenure_days = 1 THEN a.users END), 0) AS d1_users,
    COALESCE(MAX(CASE WHEN a.tenure_days = 7 THEN a.users END), 0) AS d7_users,
    ROUND(1.0 * COALESCE(MAX(CASE WHEN a.tenure_days = 1 THEN a.users END), 0)
          / NULLIF(c.cohort_users, 0), 6)                          AS d1_rate,
    ROUND(1.0 * COALESCE(MAX(CASE WHEN a.tenure_days = 7 THEN a.users END), 0)
          / NULLIF(c.cohort_users, 0), 6)                          AS d7_rate,
    CASE WHEN julianday((SELECT max_date FROM mx)) - julianday(c.reg_date) >= 1
         THEN 1 ELSE 0 END                                          AS is_obs_d1,
    CASE WHEN julianday((SELECT max_date FROM mx)) - julianday(c.reg_date) >= 7
         THEN 1 ELSE 0 END                                          AS is_obs_d7
FROM cohort c
LEFT JOIN act          a  ON a.reg_date = c.reg_date AND a.channel_id = c.channel_id
LEFT JOIN dwd_channel  ch ON ch.channel_id = c.channel_id
GROUP BY c.reg_date, c.channel_id, ch.channel_name, c.cohort_users;

CREATE UNIQUE INDEX pk_dws_ret ON dws_user_retention(reg_date, channel_id);
CREATE INDEX        idx_dws_ret_reg ON dws_user_retention(reg_date);

-- ---------------------------------------------------------------------
-- 4. 用户主题 B：复购（首单 cohort）
--    口径：首单日期（仅有效单）→ 之后 7 个自然日内是否再有有效单
--    窗口选 7 天而非 30 天，因为本项目数据只覆盖 88 天，
--    30 日复购的末段 cohort 观察不足，会低估 —— 宁可缩短窗口也要保证口径干净。
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS dws_user_repurchase;
CREATE TABLE dws_user_repurchase AS
WITH first_order AS (
    SELECT user_id, MIN(order_date) AS first_date
    FROM dwd_order
    WHERE is_valid_order = 1
    GROUP BY user_id
),
again AS (
    SELECT f.user_id, f.first_date, MIN(o.order_date) AS second_date
    FROM first_order f
    JOIN dwd_order o
      ON o.user_id = f.user_id
     AND o.is_valid_order = 1
     AND o.order_date > f.first_date
     AND julianday(o.order_date) - julianday(f.first_date) <= 7
    GROUP BY f.user_id, f.first_date
),
mx AS (SELECT MAX(order_date) AS max_order_date FROM dwd_order)
SELECT
    f.first_date,
    u.channel_id,
    ch.channel_name,
    COUNT(*)                                                      AS cohort_users,
    COUNT(a.user_id)                                              AS repurchase_users,
    ROUND(1.0 * COUNT(a.user_id) / NULLIF(COUNT(*), 0), 6)         AS repurchase_rate_7d,
    CASE WHEN julianday((SELECT max_order_date FROM mx)) - julianday(f.first_date) >= 7
         THEN 1 ELSE 0 END                                        AS is_obs_d7
FROM first_order f
JOIN dwd_user u ON u.user_id = f.user_id
LEFT JOIN again a ON a.user_id = f.user_id AND a.first_date = f.first_date
LEFT JOIN dwd_channel ch ON ch.channel_id = u.channel_id
GROUP BY f.first_date, u.channel_id, ch.channel_name;

CREATE UNIQUE INDEX pk_dws_rep ON dws_user_repurchase(first_date, channel_id);

-- ---------------------------------------------------------------------
-- 5. 商品主题 A：日 × 品类
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS dws_category_1d;
CREATE TABLE dws_category_1d AS
SELECT
    o.order_date                                              AS date_key,
    o.category,
    ROUND(SUM(o.amount), 2)                                   AS net_gmv,
    SUM(o.quantity)                                           AS units,
    COUNT(*)                                                  AS valid_orders,
    COUNT(DISTINCT o.product_id)                              AS sku_active,   -- 当日动销 SKU 数
    COUNT(DISTINCT o.user_id)                                 AS buyers,
    ROUND(SUM(o.gross_profit), 2)                             AS gross_profit
FROM dwd_order o
WHERE o.is_valid_order = 1
GROUP BY o.order_date, o.category;

CREATE UNIQUE INDEX pk_dws_cat ON dws_category_1d(date_key, category);
CREATE INDEX        idx_dws_cat_date ON dws_category_1d(date_key);

-- ---------------------------------------------------------------------
-- 6. 商品主题 B：日 × 商品
--    这张表本身不直接上报表，是为「周期动销率 / 滞销 SKU」提供底表。
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS dws_product_1d;
CREATE TABLE dws_product_1d AS
SELECT
    o.order_date                                              AS date_key,
    o.product_id,
    o.category,
    SUM(o.quantity)                                           AS units,
    ROUND(SUM(o.amount), 2)                                   AS net_gmv,
    COUNT(*)                                                  AS valid_orders,
    ROUND(SUM(o.gross_profit), 2)                             AS gross_profit
FROM dwd_order o
WHERE o.is_valid_order = 1
GROUP BY o.order_date, o.product_id, o.category;

CREATE UNIQUE INDEX pk_dws_prod ON dws_product_1d(date_key, product_id);
CREATE INDEX        idx_dws_prod_pid ON dws_product_1d(product_id);
