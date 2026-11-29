-- =====================================================================
-- 02_dwd.sql ｜ DWD 明细层（Data Warehouse Detail）
-- =====================================================================
-- 职责：把 ODS 的原始数据洗成"可信、可关联、口径统一"的明细。
--       DWD 的每一行仍然对应一次事件/一笔订单（不聚合），
--       但保证：类型正确、枚举收敛、维度齐备、脏数据有据可查。
--
-- 本层做的 5 件事（面试可直接讲）：
--   ① 类型标准化   TEXT '2026-09-01 08:31:00' → datetime，日期→date
--   ② 枚举收敛     event_type 只允许 pv/click/add_cart/pay，其余归 other 并记账
--   ③ 脏数据隔离   时间无法解析 / 数量金额非正 的行不进明细，但写进 dwd_reject_log，
--                  保证「ODS 行数 = DWD 行数 + 剔除行数」可对账
--   ④ 维度退化     宽表化：事件直接带上 channel / 品类 / 日期属性，减少下游 JOIN
--   ⑤ 派生指标     is_valid_order（有效单）、gross_profit（毛利）、price_band（价格带）
--
-- 表清单：
--   dwd_dim_date      日期维（2026 全年，含节假日周末标记）
--   dwd_channel       渠道维（清洗后）
--   dwd_user          用户维（关联渠道属性）
--   dwd_product       商品维（含价格带、毛利率）
--   dwd_event         埋点事件明细（已退化渠道/日期属性）
--   dwd_order         订单明细（含有效单标记与毛利）
--   dwd_reject_log    数据质量剔除记录（可对账）
-- =====================================================================

-- ---------------------------------------------------------------------
-- 1. 日期维
--    为什么单独建：所有按日汇总的表都靠它补全"零成交的日子"，
--    否则大盘折线会在无单日断裂，误判成数据缺失。
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS dwd_dim_date;
CREATE TABLE dwd_dim_date (
    date_key      TEXT PRIMARY KEY,   -- YYYY-MM-DD
    year          INTEGER NOT NULL,
    month         TEXT    NOT NULL,   -- YYYY-MM
    day_of_month  INTEGER NOT NULL,
    week_of_year  INTEGER NOT NULL,
    day_of_week   INTEGER NOT NULL,   -- 1=周一 ... 7=周日（ISO）
    dow_name      TEXT    NOT NULL,
    is_weekend    INTEGER NOT NULL,   -- 1/0
    is_holiday    INTEGER NOT NULL    -- 1/0（demo：按国庆/中秋简化标记）
);

INSERT INTO dwd_dim_date
WITH RECURSIVE cal(d) AS (
    SELECT date('2026-01-01')
    UNION ALL
    SELECT date(d, '+1 day') FROM cal WHERE d < '2026-12-31'
)
SELECT
    d                                                   AS date_key,
    CAST(strftime('%Y', d) AS INTEGER)                  AS year,
    strftime('%Y-%m', d)                                AS month,
    CAST(strftime('%d', d) AS INTEGER)                  AS day_of_month,
    CAST(strftime('%W', d) AS INTEGER) + 1              AS week_of_year,
    -- SQLite %w: 0=周日；转成 ISO 1=周一..7=周日
    CASE CAST(strftime('%w', d) AS INTEGER)
         WHEN 0 THEN 7 ELSE CAST(strftime('%w', d) AS INTEGER) END AS day_of_week,
    CASE CAST(strftime('%w', d) AS INTEGER)
         WHEN 1 THEN '周一' WHEN 2 THEN '周二' WHEN 3 THEN '周三'
         WHEN 4 THEN '周四' WHEN 5 THEN '周五' WHEN 6 THEN '周六'
         ELSE '周日' END                                 AS dow_name,
    CASE WHEN CAST(strftime('%w', d) AS INTEGER) IN (0, 6) THEN 1 ELSE 0 END AS is_weekend,
    -- 2026 国庆 10-01~10-07（demo 口径，生产应接节假日字典表）
    CASE WHEN d BETWEEN '2026-10-01' AND '2026-10-07' THEN 1 ELSE 0 END AS is_holiday
FROM cal;

-- ---------------------------------------------------------------------
-- 2. 渠道维（清洗）
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS dwd_channel;
CREATE TABLE dwd_channel AS
SELECT
    channel_id,
    TRIM(channel_name) AS channel_name,
    TRIM(channel_type) AS channel_type,   -- 自然流量 / 付费流量 / 线下流量
    note
FROM ods_channel
WHERE channel_id IS NOT NULL;

CREATE UNIQUE INDEX pk_dwd_channel ON dwd_channel(channel_id);

-- ---------------------------------------------------------------------
-- 3. 用户维（关联渠道属性，避免下游反复 JOIN）
--    关联不上的渠道统一挂 "未知"，不丢用户（丢用户会让 DAU 少）
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS dwd_user;
CREATE TABLE dwd_user AS
SELECT
    u.user_id,
    u.channel_id,
    COALESCE(c.channel_name, '未知渠道') AS channel_name,
    COALESCE(c.channel_type, '未知')     AS channel_type,
    date(u.reg_date)                     AS reg_date,
    strftime('%Y-%m', date(u.reg_date))  AS reg_month,   -- cohort 用
    u.city_level,
    u.device,
    u.age_group
FROM ods_user u
LEFT JOIN dwd_channel c ON c.channel_id = u.channel_id
WHERE u.user_id IS NOT NULL
  AND date(u.reg_date) IS NOT NULL;

CREATE UNIQUE INDEX pk_dwd_user      ON dwd_user(user_id);
CREATE INDEX        idx_dwd_user_reg ON dwd_user(reg_date);
CREATE INDEX        idx_dwd_user_ch  ON dwd_user(channel_id);

-- ---------------------------------------------------------------------
-- 4. 商品维（含价格带、毛利率）
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS dwd_product;
CREATE TABLE dwd_product AS
SELECT
    p.product_id,
    p.product_name,
    p.category,
    p.sub_category,
    p.price,
    p.cost,
    date(p.on_shelf_date)                                   AS on_shelf_date,
    -- 毛利率（标价口径，与订单实收口径区分：前者用于商品定价，后者用于实际盈利）
    ROUND((p.price - p.cost) / NULLIF(p.price, 0), 6)       AS gross_margin_rate,
    CASE
        WHEN p.price <  50   THEN '1_低价(0-50)'
        WHEN p.price <  200  THEN '2_中低(50-200)'
        WHEN p.price <  800  THEN '3_中高(200-800)'
        WHEN p.price <  2000 THEN '4_高价(800-2000)'
        ELSE                      '5_超高价(2000+)'
    END                                                     AS price_band
FROM ods_product p
WHERE p.product_id IS NOT NULL
  AND p.price > 0;

CREATE UNIQUE INDEX pk_dwd_product   ON dwd_product(product_id);
CREATE INDEX        idx_dwd_prod_cat ON dwd_product(category);
CREATE INDEX        idx_dwd_prod_band ON dwd_product(price_band);

-- ---------------------------------------------------------------------
-- 5. 埋点事件明细
--    清洗规则：
--      · event_time 必须能被 datetime() 解析
--      · user_id 非空
--      · 事件类型收敛到 4 类，非法值改判 'other'（不删，保留可观测性）
--      · 退化：channel_id / channel_type / 日期属性
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS dwd_event;
CREATE TABLE dwd_event AS
SELECT
    e.event_id,
    e.user_id,
    e.session_id,
    datetime(e.event_time)                    AS event_time,
    date(e.event_date)                        AS event_date,
    strftime('%Y-%m', date(e.event_date))     AS event_month,
    CASE WHEN LOWER(TRIM(e.event_type)) IN ('pv','click','add_cart','pay')
         THEN LOWER(TRIM(e.event_type)) ELSE 'other' END AS event_type,
    e.category,
    e.product_id,
    e.price,
    COALESCE(u.channel_id, -1)                AS channel_id,
    COALESCE(u.channel_name, '未知渠道')      AS channel_name,
    COALESCE(u.channel_type, '未知')          AS channel_type,
    u.reg_date                                AS user_reg_date,
    CAST(julianday(date(e.event_date)) - julianday(u.reg_date) AS INTEGER) AS tenure_days
FROM ods_event e
LEFT JOIN dwd_user u ON u.user_id = e.user_id
WHERE e.event_id IS NOT NULL
  AND datetime(e.event_time) IS NOT NULL
  AND e.user_id IS NOT NULL;

CREATE UNIQUE INDEX pk_dwd_event       ON dwd_event(event_id);
CREATE INDEX        idx_dwd_ev_date    ON dwd_event(event_date);
CREATE INDEX        idx_dwd_ev_type    ON dwd_event(event_type);
CREATE INDEX        idx_dwd_ev_user    ON dwd_event(user_id);
CREATE INDEX        idx_dwd_ev_ch      ON dwd_event(channel_id);
CREATE INDEX        idx_dwd_ev_cat     ON dwd_event(category);
CREATE INDEX        idx_dwd_ev_sess    ON dwd_event(session_id);
-- 复合索引：DWS 层最高频的访问路径是「某天 × 某事件类型」
CREATE INDEX        idx_dwd_ev_date_type ON dwd_event(event_date, event_type);

-- ---------------------------------------------------------------------
-- 6. 订单明细
--    有效单口径：status = 'paid'
--    refund / cancel 保留在同一张表，用 is_valid_order 标记，
--    这样「GMV（含退款）」与「有效GMV（净成交）」可以用同一份明细算出，
--    不会出现两套数据对不上的经典问题。
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS dwd_order;
CREATE TABLE dwd_order AS
SELECT
    o.order_id,
    o.user_id,
    o.product_id,
    o.category,
    datetime(o.order_time)                    AS order_time,
    date(o.order_date)                        AS order_date,
    strftime('%Y-%m', date(o.order_date))     AS order_month,
    o.quantity,
    o.amount,
    o.status,
    CASE WHEN o.status = 'paid' THEN 1 ELSE 0 END AS is_valid_order,
    COALESCE(u.channel_id, -1)                AS channel_id,
    COALESCE(u.channel_name, '未知渠道')      AS channel_name,
    COALESCE(u.channel_type, '未知')          AS channel_type,
    p.cost,
    ROUND(o.amount - p.cost * o.quantity, 2)  AS gross_profit
FROM ods_order o
LEFT JOIN dwd_user    u ON u.user_id    = o.user_id
LEFT JOIN dwd_product p ON p.product_id = o.product_id
WHERE o.order_id IS NOT NULL
  AND datetime(o.order_time) IS NOT NULL
  AND o.quantity > 0
  AND o.amount   > 0
  AND o.status IN ('paid','refund','cancel');

CREATE UNIQUE INDEX pk_dwd_order        ON dwd_order(order_id);
CREATE INDEX        idx_dwd_ord_date    ON dwd_order(order_date);
CREATE INDEX        idx_dwd_ord_user    ON dwd_order(user_id);
CREATE INDEX        idx_dwd_ord_ch      ON dwd_order(channel_id);
CREATE INDEX        idx_dwd_ord_cat     ON dwd_order(category);
CREATE INDEX        idx_dwd_ord_valid   ON dwd_order(is_valid_order);
-- 复合索引：品类 × 日期（ADS 品类看板的主路径）
CREATE INDEX        idx_dwd_ord_cat_date ON dwd_order(category, order_date);

-- ---------------------------------------------------------------------
-- 7. 剔除登记表（可对账）
--    规则：ODS 行数 = DWD 行数 + reject 行数。
--    意义：数据量对不上时，能一句话回答"少的 312 行是什么"。
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS dwd_reject_log;
CREATE TABLE dwd_reject_log (
    layer       TEXT NOT NULL,   -- 产出该剔除的层
    src_table   TEXT NOT NULL,
    reason      TEXT NOT NULL,   -- 剔除规则
    reject_rows INTEGER NOT NULL
);

INSERT INTO dwd_reject_log (layer, src_table, reason, reject_rows)
SELECT 'DWD', 'ods_event', 'event_time 无法解析为 datetime', COUNT(*)
FROM ods_event WHERE datetime(event_time) IS NULL
UNION ALL
SELECT 'DWD', 'ods_event', 'user_id 为空', COUNT(*)
FROM ods_event WHERE user_id IS NULL
UNION ALL
SELECT 'DWD', 'ods_event', 'event_type 非法（已改判 other，未剔除）', COUNT(*)
FROM ods_event
WHERE LOWER(TRIM(event_type)) NOT IN ('pv','click','add_cart','pay')
UNION ALL
SELECT 'DWD', 'ods_order', 'order_time 无法解析为 datetime', COUNT(*)
FROM ods_order WHERE datetime(order_time) IS NULL
UNION ALL
SELECT 'DWD', 'ods_order', 'quantity <= 0', COUNT(*)
FROM ods_order WHERE quantity <= 0
UNION ALL
SELECT 'DWD', 'ods_order', 'amount <= 0', COUNT(*)
FROM ods_order WHERE amount <= 0
UNION ALL
SELECT 'DWD', 'ods_order', 'status 不在 paid/refund/cancel 枚举内', COUNT(*)
FROM ods_order WHERE status NOT IN ('paid','refund','cancel')
UNION ALL
SELECT 'DWD', 'ods_user', 'reg_date 无法解析', COUNT(*)
FROM ods_user WHERE user_id IS NOT NULL AND date(reg_date) IS NULL;
