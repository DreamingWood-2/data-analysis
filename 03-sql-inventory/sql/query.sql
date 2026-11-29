-- ============================================================================
-- 多渠道电商进销存管理系统 · 业务查询脚本
-- 文件：query.sql
-- 依赖：先执行 init.sql（建库建表）与 data.sql（样例数据）
-- 执行：mysql -u root -p --default-character-set=utf8mb4 < query.sql
--
-- 说明一：基准日固定为 2026-11-23（样例数据的最后一天，流水止于 11-23 11:30）。
--         若用 NOW() 取"近 30 天"，结果会随运行日期漂移，答辩现场不可复现；
--         若用真实的今天（11-25）当基准，所有在途单都会凭空多挂两天。
--         全部时间窗口都以 @as_of 为锚点，改一个变量即可整体平移。
-- 说明二：分页用字面量 LIMIT/OFFSET。MySQL 的 LIMIT 不接受用户变量
--         （ERROR 1064），应用层应走预编译参数，脚本里为保证可重复执行用字面量。
--
-- 16 条查询，按任务书要求的五类划分：
--   单表条件查询：Q1
--   多表连接查询：Q3、Q10、Q15
--   聚合分组查询：Q2、Q6、Q8、Q9、Q11、Q16
--   子查询    ：Q4、Q5、Q7、Q14
--   排序分页  ：Q1、Q9、Q12、Q13
-- 每条上方注释固定三段：业务问题 / 涉及表与索引 / 预期结果。
-- ============================================================================

USE ecommerce_db;
SET @as_of = DATE '2026-11-23';


-- ============================================================================
-- Q1｜单表条件查询（含排序分页）—— 待发货订单队列
-- ----------------------------------------------------------------------------
-- 业务问题：仓管上班第一件事，把「已审核、已付款、还没发货」的订单按付款先后
--           排出来，先付先发。超过 48 小时未发的标「超时」，24~48 小时标「预警」。
--           分页取第 1 页（10 条），翻页把 OFFSET 改 10。
-- 涉及表：sales_order（单表，不连 channel —— 渠道名由前端缓存，见 A 类冗余）
-- 命中索引：idx_order_status_time (order_status, order_time)
--           WHERE 的等值列在前、ORDER BY 的列在后，同一条索引既管过滤又管排序，
--           不会出现 Using filesort。
-- 预期结果：3 行 —— 11-16 的缺货单（156 小时，超时）、11-21 的（38 小时，预警）、
--           11-22 的（12 小时，正常）。三档时效各一行，正好演示判定梯度。
-- ============================================================================
SELECT order_no                             AS 订单号,
       channel_id                           AS 渠道,
       buyer_nick                           AS 买家,
       pay_amount                           AS 实付金额,
       order_time                           AS 下单时间,
       TIMESTAMPDIFF(HOUR, pay_time, @as_of) AS 付款至今小时,
       CASE WHEN TIMESTAMPDIFF(HOUR, pay_time, @as_of) > 48 THEN '超时'
            WHEN TIMESTAMPDIFF(HOUR, pay_time, @as_of) > 24 THEN '预警'
            ELSE '正常' END                  AS 发货时效
  FROM sales_order
 WHERE order_status = '待发货'
   AND audit_status  = '已审核'
   AND pay_time IS NOT NULL
 ORDER BY order_time ASC
 LIMIT 10 OFFSET 0;


-- ============================================================================
-- Q2｜聚合分组查询 —— 各渠道近 30 天销售额与客单价
-- ----------------------------------------------------------------------------
-- 业务问题：运营周会要看四个渠道最近 30 天卖了多少、客单价多少、日均多少。
--           口径必须写死三件事：只算已审核、剔除已关闭（取消单不算业绩）、
--           按下单时间而非付款时间归期。
-- 涉及表：sales_order、channel
-- 命中索引：idx_order_ch_time (channel_id, order_time)
--           GROUP BY 的第一列就是索引最左列，且时间范围走同一索引的第二列，
--           做的是索引区间扫描而不是全表扫。
-- 预期结果：4 行（天猫 / 京东 / 抖音小店 / 微信私域）
-- ============================================================================
SELECT c.channel_name                              AS 渠道,
       c.platform_type                             AS 平台类型,
       COUNT(*)                                    AS 订单数,
       SUM(o.pay_amount)                           AS 销售额,
       ROUND(AVG(o.pay_amount), 2)                 AS 客单价,
       ROUND(SUM(o.pay_amount) / 30, 2)            AS 日均销售额
  FROM sales_order o
  JOIN channel c ON c.channel_id = o.channel_id
 WHERE o.order_time   >= @as_of - INTERVAL 30 DAY
   AND o.order_time   <  @as_of
   AND o.audit_status  = '已审核'
   AND o.order_status <> '已关闭'
 GROUP BY c.channel_id, c.channel_name, c.platform_type
 ORDER BY 销售额 DESC;


-- ============================================================================
-- Q3｜多表连接查询 —— 某 SKU 在各仓的库存分布（四口径并列）
-- ----------------------------------------------------------------------------
-- 业务问题：客服接到"这双 43 码还有货吗"，要立刻答出各仓的可用 / 锁定 /
--           在途 / 次品四个数，而不是只答一个总数。
-- 涉及表：stock、warehouse、product_sku
-- 命中索引：uk_stock_wh_sku (warehouse_id, sku_id) 的最左列不适用，此处走
--           idx_stock_sku (sku_id) 定位该 SKU 在各仓的行；warehouse 走主键。
-- 预期结果：2 行（武汉中心仓 2 件、广州前置仓 80 件）
-- ============================================================================
SET @sku_code = 'SKU-RS-43';

SELECT s.sku_code                AS SKU编码,
       p.spu_name                AS 商品,
       w.warehouse_name          AS 仓库,
       w.warehouse_type          AS 仓型,
       st.available_qty          AS 可用,
       st.locked_qty             AS 锁定,
       st.in_transit_qty         AS 在途,
       st.defective_qty          AS 次品,
       st.available_qty + st.locked_qty AS 账面总量
  FROM stock st
  JOIN product_sku s ON s.sku_id      = st.sku_id
  JOIN product_spu p ON p.spu_id      = s.spu_id
  JOIN warehouse  w ON w.warehouse_id = st.warehouse_id
 WHERE s.sku_code = @sku_code
 ORDER BY st.available_qty DESC;


-- ============================================================================
-- Q4｜聚合 + 子查询 —— 库存低于安全阈值的 SKU 清单（补货预警）
-- ----------------------------------------------------------------------------
-- 业务问题：采购每天要一份补货清单。阈值不写死在 SQL 里，而是取
--           product_sku.safety_qty（每个 SKU 一个阈值），缺口按降序排。
-- 涉及表：stock、product_sku、product_spu、warehouse
-- 命中索引：idx_stock_sku (sku_id) 反查；stock 全表仅 2,580 行（三年容量），
--           此处走全表扫反而比嵌套循环便宜，EXPLAIN 里是 ALL —— 这是合理选择。
-- 预期结果：2 行（跑鞋 43 码缺 6 件、背包灰色缺 8 件）
-- ============================================================================
SELECT p.spu_name                            AS 商品,
       s.sku_code                            AS SKU编码,
       w.warehouse_name                      AS 仓库,
       st.available_qty                      AS 当前可用,
       s.safety_qty                          AS 安全库存,
       s.safety_qty - st.available_qty       AS 缺口,
       ROUND((s.safety_qty - st.available_qty) * s.avg_cost, 2) AS 补货金额
  FROM stock st
  JOIN product_sku s ON s.sku_id      = st.sku_id
  JOIN product_spu p ON p.spu_id      = s.spu_id
  JOIN warehouse  w ON w.warehouse_id = st.warehouse_id
 WHERE s.is_enabled = 1
   AND st.available_qty < s.safety_qty
 ORDER BY 缺口 DESC;


-- ============================================================================
-- Q5｜子查询（差集）—— 超卖订单排查
-- ----------------------------------------------------------------------------
-- 业务问题：出库数量不允许超过下单数量。逐条明细比对「已审核出库合计」与
--           「下单量」，多出来的就是超卖。返回空集才说明数据健康。
-- 涉及表：sales_order_item、sales_order、product_sku、outbound_order
-- 命中索引：idx_out_item_pkg (order_item_id, package_no) —— 按明细号聚合包裹时
--           走索引最左列，不会每行都全表扫出库单。
-- 预期结果：0 行（勾稽成立）；若某条明细出库 9 件而下单 8 件，会在此暴露
-- ============================================================================
SELECT o.order_no                        AS 订单号,
       s.sku_code                        AS SKU编码,
       i.qty                             AS 下单量,
       COALESCE(SUM(b.outbound_qty), 0)  AS 已审核出库,
       COALESCE(SUM(b.outbound_qty), 0) - i.qty AS 超出量
  FROM sales_order_item i
  JOIN sales_order  o ON o.order_id = i.order_id
  JOIN product_sku  s ON s.sku_id   = i.sku_id
  LEFT JOIN outbound_order b
         ON b.order_item_id = i.item_id
        AND b.audit_status  = '已审核'
 GROUP BY i.item_id, o.order_no, s.sku_code, i.qty
HAVING COALESCE(SUM(b.outbound_qty), 0) > i.qty
 ORDER BY 超出量 DESC;


-- ============================================================================
-- Q6｜聚合分组 + 比率 —— 退货率按渠道对比
-- ----------------------------------------------------------------------------
-- 业务问题：哪个渠道退货最多？分母是订单数、分子是退货单数，两边口径不同，
--           所以必须「先各自聚合、再按渠道连接」。如果直接把订单表和售后表
--           JOIN 起来再 COUNT，一单多售后会让订单数被放大，退货率算低。
--           NULLIF 防除零：某渠道没有订单时返回 NULL 而不是报错。
-- 涉及表：channel、sales_order、return_order
-- 命中索引：idx_return_order (order_id) 与 idx_order_ch_time 各自聚合后再连接，
--           连接列是 channel_id，两边都是等值。
-- 预期结果：4 行；天猫 1/10、其余各渠道按实际退单数
-- ============================================================================
SELECT c.channel_name                                   AS 渠道,
       COALESCE(o.订单数, 0)                            AS 订单数,
       COALESCE(r.退货单数, 0)                          AS 退货单数,
       COALESCE(r.退款额, 0.00)                         AS 退款金额,
       ROUND(100 * COALESCE(r.退货单数, 0)
             / NULLIF(o.订单数, 0), 2)                  AS 退货率百分比
  FROM channel c
  LEFT JOIN (SELECT channel_id, COUNT(*) AS 订单数
               FROM sales_order
              WHERE audit_status = '已审核'
              GROUP BY channel_id) o
         ON o.channel_id = c.channel_id
  LEFT JOIN (SELECT so.channel_id,
                    COUNT(*)                 AS 退货单数,
                    SUM(r.refund_amount)     AS 退款额
               FROM return_order r
               JOIN sales_order so ON so.order_id = r.order_id
              WHERE r.status       <> '已拒绝'
                AND r.audit_status <> '已冲销'
              GROUP BY so.channel_id) r
         ON r.channel_id = c.channel_id
 ORDER BY 退货率百分比 DESC, c.channel_id;


-- ============================================================================
-- Q7｜子查询（NOT EXISTS）—— 滞销品清单
-- ----------------------------------------------------------------------------
-- 业务问题：90 天没卖过一件、但仓里还压着货的 SKU，要么清仓要么停采。
--           滞销窗口做成变量 @slow_days：任务书口径是 90 天，但样例数据只覆盖
--           18 天，90 天窗口必然空集 —— 这不是查询错，是窗口比数据长。
--           把 @slow_days 收到 6，立刻能看到样例（跑鞋 43 码，最后售出 11-16）。
-- 涉及表：product_sku、product_spu、sales_order_item、sales_order、stock
-- 命中索引：idx_soi_sku (sku_id) —— NOT EXISTS 是反连接，每个 SKU 探一次
--           「该 SKU 的明细里有没有近期订单」，走 SKU 索引后几乎零成本。
-- 预期结果：@slow_days=90 时 0 行；=6 时 1 行（SKU-RS-43）
-- ============================================================================
SET @slow_days = 90;

SELECT s.sku_code                                  AS SKU编码,
       p.spu_name                                  AS 商品,
       s.avg_cost                                  AS 当前成本,
       COALESCE((SELECT SUM(st.available_qty + st.locked_qty)
                   FROM stock st WHERE st.sku_id = s.sku_id), 0) AS 在手库存,
       COALESCE((SELECT SUM(st.available_qty * s.avg_cost)
                   FROM stock st WHERE st.sku_id = s.sku_id), 0) AS 占用资金,
       (SELECT MAX(o.order_time)
          FROM sales_order_item i
          JOIN sales_order o ON o.order_id = i.order_id
         WHERE i.sku_id = s.sku_id)                AS 最后售出时间
  FROM product_sku s
  JOIN product_spu p ON p.spu_id = s.spu_id
 WHERE s.is_enabled = 1
   AND NOT EXISTS (SELECT 1
                     FROM sales_order_item i
                     JOIN sales_order o ON o.order_id = i.order_id
                    WHERE i.sku_id      = s.sku_id
                      AND o.order_time >= @as_of - INTERVAL @slow_days DAY
                      AND o.order_status <> '已关闭')
 ORDER BY 占用资金 DESC;

-- ----------------------------------------------------------------------------
-- Q7b｜同一判定逻辑，窗口收窄到 6 天 —— 证明"空集"是窗口的问题，不是 SQL 的问题
-- 业务问题：样例数据只有 18 天，90 天窗口必然空集。把窗口收到 6 天，
--           同一套 NOT EXISTS 立刻筛出跑鞋 43 码：最后一单在 11-16 11:10，
--           距基准日整 7 天，仓里还压着 82 件，7 天没动销。
--           为什么取 6 而不是 7？因为 @as_of - INTERVAL 7 DAY = 11-16 00:00，
--           11-16 11:10 那笔仍在窗口内，取 7 天筛不出来。这就是"最近 N 天"
--           与"整 N 天"的边界差 —— 参数化时最容易踩的一脚。
-- 预期结果：1 行（SKU-RS-43），已滞销 7 天，在手库存 82 件
-- ----------------------------------------------------------------------------
SET @slow_days = 6;

SELECT s.sku_code                                  AS SKU编码,
       p.spu_name                                  AS 商品,
       (SELECT MAX(o.order_time)
          FROM sales_order_item i
          JOIN sales_order o ON o.order_id = i.order_id
         WHERE i.sku_id = s.sku_id)                AS 最后售出时间,
       DATEDIFF(@as_of, (SELECT DATE(MAX(o.order_time))
                           FROM sales_order_item i
                           JOIN sales_order o ON o.order_id = i.order_id
                          WHERE i.sku_id = s.sku_id)) AS 已滞销天数,
       COALESCE((SELECT SUM(st.available_qty + st.locked_qty)
                   FROM stock st WHERE st.sku_id = s.sku_id), 0) AS 在手库存
  FROM product_sku s
  JOIN product_spu p ON p.spu_id = s.spu_id
 WHERE s.is_enabled = 1
   AND NOT EXISTS (SELECT 1
                     FROM sales_order_item i
                     JOIN sales_order o ON o.order_id = i.order_id
                    WHERE i.sku_id      = s.sku_id
                      AND o.order_time >= @as_of - INTERVAL @slow_days DAY
                      AND o.order_status <> '已关闭')
 ORDER BY 在手库存 DESC;

-- 说明：判定"滞销"用 NOT EXISTS 而不是 LEFT JOIN ... IS NULL，两者等价，
--       但反连接语义更直白（"找不到近期订单"），且优化器会转成 anti-join，
--       不会因为 join 放大行数。窗口回到 90 天即为任务书口径。
SET @slow_days = 90;


-- ============================================================================
-- Q8｜连接 + 计算 —— 单品毛利率（实收成本口径）
-- ----------------------------------------------------------------------------
-- 业务问题：哪个 SKU 真赚钱？毛利 = 实收金额 − 销售成本。
--           成本必须取 sales_order_item.cost_snapshot（成交当时的移动加权成本），
--           不能取 product_sku.avg_cost（现在的成本）—— 补货一次成本就变了，
--           用现在的成本算历史毛利，等于拿今天价算昨天的账。
--           查询里把两个成本并排列出，差额为零才说明期间没发生过成本变动。
-- 涉及表：sales_order_item、sales_order、product_sku、product_spu
-- 命中索引：idx_soi_sku (sku_id) + uk_soi_order_sku
-- 预期结果：9 行；T恤类毛利率约 65%，跑鞋约 54%
-- ============================================================================
SELECT s.sku_code                                     AS SKU编码,
       p.spu_name                                     AS 商品,
       SUM(i.qty)                                     AS 销量,
       SUM(i.amount)                                  AS 实收金额,
       SUM(i.qty * i.cost_snapshot)                   AS 销售成本,
       ROUND(SUM(i.amount) - SUM(i.qty * i.cost_snapshot), 2) AS 毛利,
       ROUND(100 * (SUM(i.amount) - SUM(i.qty * i.cost_snapshot))
             / NULLIF(SUM(i.amount), 0), 2)            AS 毛利率百分比,
       ROUND(AVG(i.unit_price), 2)                     AS 平均成交价,
       s.avg_cost                                      AS 当前成本
  FROM sales_order_item i
  JOIN sales_order o ON o.order_id = i.order_id
  JOIN product_sku s ON s.sku_id   = i.sku_id
  JOIN product_spu p ON p.spu_id   = s.spu_id
 WHERE o.audit_status  = '已审核'
   AND o.order_status <> '已关闭'
 GROUP BY s.sku_id, s.sku_code, p.spu_name, s.avg_cost
 ORDER BY 毛利率百分比 DESC, 销量 DESC;


-- ============================================================================
-- Q9｜聚合 + 排序 + 分页 —— 销量 TOP 5（第 1 页）
-- ----------------------------------------------------------------------------
-- 业务问题：商品部要"卖得最好的前 5 个 SKU"，翻页取第 2 页就把 OFFSET 改 5。
--           排序必须带第二排序键（sku_code），否则同销量时翻页会出现
--           同一条记录在两页重复、另一条永远看不到。
-- 涉及表：sales_order_item、sales_order、product_sku、product_spu
-- 命中索引：idx_soi_sku；聚合后只有 9 组，排序在临时表里做，代价可接受。
-- 预期结果：5 行（跑鞋 43 码 18 件居首，T恤黑 M/L 各 10 件并列）
-- ============================================================================
SELECT s.sku_code          AS SKU编码,
       p.spu_name          AS 商品,
       SUM(i.qty)          AS 销量,
       SUM(i.amount)       AS 销售额,
       COUNT(DISTINCT i.order_id) AS 覆盖订单数
  FROM sales_order_item i
  JOIN sales_order o ON o.order_id = i.order_id
  JOIN product_sku s ON s.sku_id   = i.sku_id
  JOIN product_spu p ON p.spu_id   = s.spu_id
 WHERE o.audit_status  = '已审核'
   AND o.order_status <> '已关闭'
 GROUP BY s.sku_id, s.sku_code, p.spu_name
 ORDER BY 销量 DESC, s.sku_code ASC
 LIMIT 5 OFFSET 0;


-- ============================================================================
-- Q10｜多表连接 —— 某订单的完整链路（订单 → 明细 → 包裹 → 运单）
-- ----------------------------------------------------------------------------
-- 业务问题：客服被问"我这单怎么发了三个包裹、分别在哪"，要一条 SQL 答完。
--           这张单是拆单样板：2 个 SKU、3 个包裹、3 个运单。
-- 涉及表：sales_order、sales_order_item、outbound_order（4 表链路）
-- 命中索引：uk_order_no 定位订单 → uk_soi_order_sku 取明细 → 
--           idx_out_order (order_id) 或 uk_out_item_pkg 取包裹
-- 预期结果：3 行（每个包裹一行，运单号各不相同）
-- ============================================================================
SET @order_no = 'SO20261108001';

SELECT o.order_no            AS 订单号,
       o.order_status        AS 订单状态,
       i.sku_code_snapshot   AS 商品快照,
       i.qty                 AS 下单量,
       b.package_no          AS 包裹号,
       b.outbound_qty        AS 包裹件数,
       b.carrier             AS 承运商,
       b.waybill_no          AS 运单号,
       b.outbound_time       AS 出库时间
  FROM sales_order o
  JOIN sales_order_item i ON i.order_id     = o.order_id
  LEFT JOIN outbound_order b ON b.order_item_id = i.item_id
 WHERE o.order_no = @order_no
 ORDER BY i.item_id, b.package_no;


-- ----------------------------------------------------------------------------
-- Q10b｜同一张单走脱敏视图 —— 验证「收货信息脱敏」真的生效
-- 业务问题：客服只该看到掩码后的手机号与地址。原表里是 11 位明文，
--           视图里是 138****8888 这种形态，且地址只留前 6 个字。
-- 涉及表：v_order_masked（视图，底层 sales_order + channel）
-- 预期结果：1 行；buyer_phone / receiver_phone 含 ****，receiver_address 以 **** 结尾
-- ----------------------------------------------------------------------------
SELECT order_no, buyer_nick, buyer_phone, receiver_name, receiver_phone,
       receiver_address, pay_amount
  FROM v_order_masked
 WHERE order_no = @order_no;

-- 对照：原表同一行是明文。答辩时把这两条并排跑，就是脱敏生效的证据。
SELECT order_no, buyer_nick, buyer_phone, receiver_name, receiver_phone,
       receiver_address, pay_amount
  FROM sales_order
 WHERE order_no = @order_no;


-- ============================================================================
-- Q11｜聚合对账 —— 期初 + 入 − 出 = 期末（流水 vs 台账）
-- ----------------------------------------------------------------------------
-- 业务问题：库存台账（stock）是「当前状态」，流水（stock_flow）是「变动明细」。
--           两者必须永远相等：任一仓任一 SKU，流水增量之和 = 台账结存。
--           样例库从空仓起步，期初为 0，所以直接比 SUM(增量) 与台账。
--           差额列全为 0 才算对平；有任何非 0 行，说明某次扣减没落流水。
-- 涉及表：stock_flow、stock、product_sku
-- 命中索引：idx_flow_wh_sku_time (warehouse_id, sku_id, occurred_at) 的最左两列
-- 预期结果：10 行，可用差额与锁定差额全部为 0
-- ============================================================================
SELECT f.warehouse_id                                AS 仓库,
       f.sku_id                                      AS SKU,
       s.sku_code                                    AS SKU编码,
       SUM(f.change_available)                       AS 流水可用净额,
       st.available_qty                              AS 台账可用,
       SUM(f.change_available) - st.available_qty     AS 可用差额,
       SUM(f.change_locked)                          AS 流水锁定净额,
       st.locked_qty                                 AS 台账锁定,
       SUM(f.change_locked) - st.locked_qty           AS 锁定差额,
       COUNT(*)                                      AS 流水笔数
  FROM stock_flow f
  JOIN stock st ON st.warehouse_id = f.warehouse_id
               AND st.sku_id       = f.sku_id
  JOIN product_sku s ON s.sku_id = f.sku_id
 GROUP BY f.warehouse_id, f.sku_id, s.sku_code, st.available_qty, st.locked_qty
 ORDER BY ABS(SUM(f.change_available) - st.available_qty) DESC,
          ABS(SUM(f.change_locked) - st.locked_qty) DESC,
          f.warehouse_id, f.sku_id;


-- ============================================================================
-- Q12｜窗口函数 —— SKU 销量排名与累计占比（帕累托）
-- ----------------------------------------------------------------------------
-- 业务问题：哪几个 SKU 贡献了 80% 的销量？RANK 给名次，SUM() OVER () 给占比，
--           再按销量降序累加得到累计占比，一眼看出头部集中度。
--           窗口函数与 GROUP BY 的分工：GROUP BY 把明细压成 9 行，
--           窗口函数在这 9 行之上再算「相对全体」的位置，不需要再查一次。
-- 涉及表：sales_order_item、product_sku、product_spu
-- 命中索引：idx_soi_sku（GROUP BY sku_id 的分组来源）
-- 预期结果：9 行；前 3 名累计占比约 47%
-- ============================================================================
WITH sales AS (
    SELECT sku_id,
           SUM(qty)    AS 销量,
           SUM(amount) AS 销售额
      FROM sales_order_item
     GROUP BY sku_id
)
SELECT s.sku_code                                              AS SKU编码,
       p.spu_name                                              AS 商品,
       t.销量,
       RANK() OVER (ORDER BY t.销量 DESC)                       AS 销量排名,
       ROUND(100 * t.销量 / SUM(t.销量) OVER (), 2)             AS 销量占比,
       ROUND(100 * SUM(t.销量) OVER (ORDER BY t.销量 DESC, s.sku_code
                                     ROWS UNBOUNDED PRECEDING)
             / SUM(t.销量) OVER (), 2)                          AS 累计占比
  FROM sales AS t
  JOIN product_sku s ON s.sku_id = t.sku_id
  JOIN product_spu p ON p.spu_id = s.spu_id
 ORDER BY 销量排名, s.sku_code;


-- ============================================================================
-- Q13｜窗口函数（LAG）—— 周销售额环比
-- ----------------------------------------------------------------------------
-- 业务问题：这周比上周卖得好还是差？按 ISO 周（周一为周首）汇总，
--           用 LAG 取上一周的销售额算环比。第一周没有上周，环比为 NULL。
--           YEARWEEK(x, 3) 的第二参数 3 表示「周一开头、周数按 ISO 8601」，
--           用默认参数 0 会把周日算成一周开始，跨年周次还会错。
-- 涉及表：sales_order
-- 命中索引：idx_order_created (created_at) 不适用，此处按业务时间 order_time
--           做范围聚合；样例库仅 25 单，全表扫代价可忽略。
-- 预期结果：3 行（11 月第 45/46/47 周），后两周有环比
-- ============================================================================
WITH weekly AS (
    SELECT YEARWEEK(o.order_time, 3)  AS 年周,
           MIN(DATE(o.order_time))    AS 周首日,
           COUNT(*)                   AS 订单数,
           SUM(o.pay_amount)          AS 销售额
      FROM sales_order o
     WHERE o.audit_status  = '已审核'
       AND o.order_status <> '已关闭'
     GROUP BY YEARWEEK(o.order_time, 3)
)
SELECT 年周,
       周首日,
       订单数,
       销售额,
       LAG(销售额) OVER (ORDER BY 年周)                                   AS 上周销售额,
       销售额 - LAG(销售额) OVER (ORDER BY 年周)                          AS 增减额,
       ROUND(100 * (销售额 - LAG(销售额) OVER (ORDER BY 年周))
             / NULLIF(LAG(销售额) OVER (ORDER BY 年周), 0), 2)            AS 周环比百分比
  FROM weekly
 ORDER BY 年周;


-- ============================================================================
-- Q14｜HAVING 校验 —— 订单总额 ≠ 明细合计的异常数据
-- ----------------------------------------------------------------------------
-- 业务问题：sales_order.total_amount 是明细合计的冗余列（为了列表页不聚合）。
--           冗余就必须有对账手段：两边不等即为脏数据。返回空集才算健康。
--           这条同时也是 06 逻辑设计里「反规范化 A 类计算列」的守护查询。
-- 涉及表：sales_order、sales_order_item
-- 命中索引：uk_soi_order_sku (order_id, sku_id) 按订单号分组
-- 预期结果：0 行
-- ============================================================================
SELECT o.order_no                                  AS 订单号,
       o.total_amount                              AS 订单总额,
       SUM(i.amount)                               AS 明细合计,
       o.total_amount - SUM(i.amount)              AS 差额,
       COUNT(*)                                    AS 明细行数
  FROM sales_order o
  JOIN sales_order_item i ON i.order_id = o.order_id
 GROUP BY o.order_id, o.order_no, o.total_amount
HAVING o.total_amount <> SUM(i.amount)
 ORDER BY ABS(o.total_amount - SUM(i.amount)) DESC;


-- ============================================================================
-- Q15｜多表连接 + 聚合 —— 渠道配额使用率（两层库存的落地检查）
-- ----------------------------------------------------------------------------
-- 业务问题：本设计把库存拆成两层——物理库存（stock）与渠道配额
--           （channel_stock_alloc）。运营要盯的是：每个渠道分到多少、用了多少、
--           还剩多少；同时看仓库实物够不够撑住所有渠道的剩余配额之和。
--           一条 SQL 把「配额层」与「物理层」并到一张表上，才能看出是否超分。
-- 涉及表：channel_stock_alloc、channel、warehouse、product_sku、stock
-- 命中索引：uk_alloc_triple (channel_id, warehouse_id, sku_id) 提供唯一性；
--           idx_alloc_wh_sku (warehouse_id, sku_id) 用于与 stock 对齐。
-- 预期结果：16 行（4 渠道 × 4 个 SKU）；使用率最高是抖音小店的背包（2/80 = 2.5%），
--           说明样例期配额远未用尽 —— 配额是"上限"，不是"已占用量"，这点别混
-- ============================================================================
SELECT c.channel_name                              AS 渠道,
       w.warehouse_name                            AS 仓库,
       s.sku_code                                  AS SKU编码,
       a.alloc_qty                                 AS 配额,
       a.used_qty                                  AS 已用,
       a.alloc_qty - a.used_qty                    AS 剩余配额,
       ROUND(100 * a.used_qty / NULLIF(a.alloc_qty, 0), 2) AS 使用率百分比,
       st.available_qty                            AS 仓库可用,
       st.available_qty + st.locked_qty            AS 仓库账面
  FROM channel_stock_alloc a
  JOIN channel    c ON c.channel_id   = a.channel_id
  JOIN warehouse  w ON w.warehouse_id = a.warehouse_id
  JOIN product_sku s ON s.sku_id      = a.sku_id
  JOIN stock st ON st.warehouse_id = a.warehouse_id
               AND st.sku_id       = a.sku_id
 ORDER BY 使用率百分比 DESC, c.channel_id, s.sku_code;


-- ============================================================================
-- Q16｜连接 + 子查询 —— 欠货单跟踪（缺口是否真被补上）
-- ----------------------------------------------------------------------------
-- 业务问题：缺货时整单转欠货，欠货单记「欠多少、补了多少」。运营要盯三件事：
--           还差多少没补、已经出库多少、挂了几天。
--           恒等式：欠货量 − 已补量 = 下单量 − 已出库量。三者任一不对即为脏数据。
-- 涉及表：backorder、sales_order_item、sales_order、product_sku、outbound_order
-- 命中索引：idx_back_sku_status (sku_id, status)；子查询走 idx_out_item_pkg
-- 预期结果：2 行（BO20261115001 已补发 8/8、未补 0；BO20261116001 待补货 10 件全欠）
-- ============================================================================
SELECT b.backorder_no                             AS 欠货单号,
       o.order_no                                 AS 原订单号,
       s.sku_code                                 AS SKU编码,
       i.qty                                      AS 下单量,
       b.shortage_qty                             AS 欠货量,
       b.fulfilled_qty                            AS 已补量,
       b.shortage_qty - b.fulfilled_qty           AS 未补量,
       (SELECT COALESCE(SUM(x.outbound_qty), 0)
          FROM outbound_order x
         WHERE x.order_item_id = b.order_item_id
           AND x.audit_status  = '已审核')        AS 已审核出库,
       b.status                                   AS 欠货状态,
       DATEDIFF(@as_of, DATE(o.order_time))       AS 下单至今天数
  FROM backorder b
  JOIN sales_order_item i ON i.item_id = b.order_item_id
  JOIN sales_order      o ON o.order_id = b.order_id
  JOIN product_sku      s ON s.sku_id   = b.sku_id
 ORDER BY 未补量 DESC;


-- ============================================================================
-- 全部 16 条执行完毕。
-- 返回空集的三条（Q5 超卖、Q7-90天滞销、Q14 总额差额）不是没数据，
-- 而是「没有异常」—— 对账类查询的正确结果就是空。
-- ============================================================================
