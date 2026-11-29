-- =====================================================================
-- 01_ods.sql ｜ ODS 贴源层（Operational Data Store）
-- =====================================================================
-- 职责：把业务库的表原样搬进来，**不做任何清洗**。
--       唯一允许的加工是加 ETL 元数据（etl_time / src_table），
--       目的是出问题时能回答"这条脏数据是几点从哪张表来的"。
--
-- 为什么 ODS 必须保留脏数据：
--   如果在这里就 WHERE status='paid' 把退款单滤掉，
--   下游算"退款率"时就没有分母了，且永远无法回溯原始口径。
--   ODS 的价值是"可回溯"，DWD 的价值才是"可用"。
--
-- 加载方式：全量覆盖（demo 数据量小）。
--   生产环境应按分区做增量（dt=yyyy-MM-dd），并在 ODS 表上加 dt 分区字段。
--
-- 前置：main 库 = warehouse.db（新建），src 库 = shop.db（只读 ATTACH）
-- =====================================================================

-- ---------------------------------------------------------------------
-- 1. 用户维（贴源）
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS ods_user;
CREATE TABLE ods_user AS
SELECT
    user_id,
    channel_id,
    reg_date,          -- 保持 TEXT 'YYYY-MM-DD'，不在 ODS 转类型
    city_level,
    device,
    age_group,
    'dim_user'      AS src_table,
    datetime('now','localtime') AS etl_time
FROM src.dim_user;

-- ---------------------------------------------------------------------
-- 2. 商品维（贴源）
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS ods_product;
CREATE TABLE ods_product AS
SELECT
    product_id,
    product_name,
    category,
    sub_category,
    price,
    cost,
    on_shelf_date,
    'dim_product'   AS src_table,
    datetime('now','localtime') AS etl_time
FROM src.dim_product;

-- ---------------------------------------------------------------------
-- 3. 渠道维（贴源）
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS ods_channel;
CREATE TABLE ods_channel AS
SELECT
    channel_id,
    channel_name,
    channel_type,
    note,
    'dim_channel'   AS src_table,
    datetime('now','localtime') AS etl_time
FROM src.dim_channel;

-- ---------------------------------------------------------------------
-- 4. 埋点事件流水（贴源）
--    粒度：一行 = 一次事件（pv / click / add_cart / pay）
--    注意：ODS 层的 event_time 仍是 TEXT 且格式未校验，
--          下游 DWD 才做 datetime() 标准化 + 非法值标记。
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS ods_event;
CREATE TABLE ods_event AS
SELECT
    event_id,
    user_id,
    session_id,
    event_time,
    event_date,
    event_type,
    category,
    product_id,
    price,
    'dwd_event'     AS src_table,
    datetime('now','localtime') AS etl_time
FROM src.dwd_event;

-- ---------------------------------------------------------------------
-- 5. 订单流水（贴源）
--    注意：status 含 paid / refund / cancel 三种状态，
--          在 ODS 层**一条都不能删**，否则退款率、取消率的口径就断了。
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS ods_order;
CREATE TABLE ods_order AS
SELECT
    order_id,
    user_id,
    product_id,
    category,
    order_time,
    order_date,
    quantity,
    amount,
    status,
    'dwd_order'     AS src_table,
    datetime('now','localtime') AS etl_time
FROM src.dwd_order;

-- ---------------------------------------------------------------------
-- 6. ODS 层索引（只加主键类索引，为下游 JOIN 服务）
-- ---------------------------------------------------------------------
CREATE UNIQUE INDEX pk_ods_user    ON ods_user(user_id);
CREATE UNIQUE INDEX pk_ods_product ON ods_product(product_id);
CREATE UNIQUE INDEX pk_ods_channel ON ods_channel(channel_id);
CREATE UNIQUE INDEX pk_ods_event   ON ods_event(event_id);
CREATE UNIQUE INDEX pk_ods_order   ON ods_order(order_id);
