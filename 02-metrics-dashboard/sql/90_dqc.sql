-- =====================================================================
-- 90_dqc.sql ｜ 数据质量校验（Data Quality Check）
-- =====================================================================
-- 目的：数仓跑完不代表跑对。这一层用**对账**的方式证明数据没有在加工中丢失/放大。
--       任何一条 failed=1，都说明某一层的口径写错了，必须先修再往下用。
--
-- 校验思路分三类：
--   ① 守恒   上下游行数/金额必须能对上（丢了什么、为什么丢）
--   ② 一致   同一指标在不同表里算出来必须相等（口径唯一性的技术证明）
--   ③ 合理   比率在取值范围内、漏斗单调、时间序列不断裂
-- =====================================================================

DROP TABLE IF EXISTS dqc_result;
CREATE TABLE dqc_result (
    seq        INTEGER PRIMARY KEY,
    check_name TEXT NOT NULL,
    expect     TEXT,
    actual     TEXT,
    passed     INTEGER NOT NULL   -- 1 通过 / 0 失败
);

INSERT INTO dqc_result (seq, check_name, expect, actual, passed)
-- ---------- ① 守恒 ----------
SELECT 1, '事件行数：DWD 不超过 ODS',
       (SELECT COUNT(*) FROM ods_event), (SELECT COUNT(*) FROM dwd_event),
       CASE WHEN (SELECT COUNT(*) FROM dwd_event) <= (SELECT COUNT(*) FROM ods_event) THEN 1 ELSE 0 END
UNION ALL
SELECT 2, '订单行数：DWD 不超过 ODS',
       (SELECT COUNT(*) FROM ods_order), (SELECT COUNT(*) FROM dwd_order),
       CASE WHEN (SELECT COUNT(*) FROM dwd_order) <= (SELECT COUNT(*) FROM ods_order) THEN 1 ELSE 0 END
UNION ALL
SELECT 3, '剔除登记：缺 event_time 的事件全部被登记',
       (SELECT COUNT(*) FROM ods_event WHERE datetime(event_time) IS NULL),
       (SELECT reject_rows FROM dwd_reject_log
         WHERE reason LIKE 'event_time 无法解析%' AND src_table = 'ods_event'),
       CASE WHEN (SELECT COUNT(*) FROM ods_event WHERE datetime(event_time) IS NULL)
               = COALESCE((SELECT reject_rows FROM dwd_reject_log
                            WHERE reason LIKE 'event_time 无法解析%' AND src_table = 'ods_event'), 0)
            THEN 1 ELSE 0 END
-- ---------- ② 一致（同指标跨表对账） ----------
UNION ALL
SELECT 4, '有效GMV：DWD 明细 = ADS 大盘',
       (SELECT ROUND(SUM(amount), 2) FROM dwd_order WHERE is_valid_order = 1),
       (SELECT ROUND(SUM(net_gmv), 2) FROM ads_overview_daily),
       CASE WHEN ABS(COALESCE((SELECT SUM(amount) FROM dwd_order WHERE is_valid_order = 1), 0)
                     - COALESCE((SELECT SUM(net_gmv) FROM ads_overview_daily), 0)) < 0.01
            THEN 1 ELSE 0 END
UNION ALL
SELECT 5, '有效GMV：ADS 大盘 = ADS 渠道合计',
       (SELECT ROUND(SUM(net_gmv), 2) FROM ads_overview_daily),
       (SELECT ROUND(SUM(net_gmv), 2) FROM ads_channel_daily),
       CASE WHEN ABS(COALESCE((SELECT SUM(net_gmv) FROM ads_overview_daily), 0)
                     - COALESCE((SELECT SUM(net_gmv) FROM ads_channel_daily), 0)) < 0.01
            THEN 1 ELSE 0 END
UNION ALL
SELECT 6, '有效GMV：ADS 渠道合计 = ADS 品类合计',
       (SELECT ROUND(SUM(net_gmv), 2) FROM ads_channel_daily),
       (SELECT ROUND(SUM(net_gmv), 2) FROM ads_category_daily),
       CASE WHEN ABS(COALESCE((SELECT SUM(net_gmv) FROM ads_channel_daily), 0)
                     - COALESCE((SELECT SUM(net_gmv) FROM ads_category_daily), 0)) < 0.01
            THEN 1 ELSE 0 END
UNION ALL
SELECT 7, '有效订单量：DWD 明细 = 指标汇总',
       (SELECT COUNT(*) FROM dwd_order WHERE is_valid_order = 1),
       (SELECT CAST(metric_value AS INTEGER) FROM ads_metric_summary WHERE metric_code = 'VALID_ORDERS'),
       CASE WHEN (SELECT COUNT(*) FROM dwd_order WHERE is_valid_order = 1)
               = (SELECT CAST(metric_value AS INTEGER) FROM ads_metric_summary WHERE metric_code = 'VALID_ORDERS')
            THEN 1 ELSE 0 END
UNION ALL
SELECT 8, '支付事件与订单一一对应（pay 事件数 = 订单数）',
       (SELECT COUNT(*) FROM dwd_event WHERE event_type = 'pay'),
       (SELECT COUNT(*) FROM dwd_order),
       CASE WHEN (SELECT COUNT(*) FROM dwd_event WHERE event_type = 'pay')
               = (SELECT COUNT(*) FROM dwd_order)
            THEN 1 ELSE 0 END
UNION ALL
SELECT 9, '支付买家数不超过有支付行为的用户数（退款单会让人数变多，不是相等）',
       (SELECT COUNT(DISTINCT user_id) FROM dwd_event WHERE event_type = 'pay'),
       (SELECT COUNT(DISTINCT user_id) FROM dwd_order WHERE is_valid_order = 1),
       CASE WHEN (SELECT COUNT(DISTINCT user_id) FROM dwd_order WHERE is_valid_order = 1)
               <= (SELECT COUNT(DISTINCT user_id) FROM dwd_event WHERE event_type = 'pay')
            THEN 1 ELSE 0 END
-- ---------- ③ 合理 ----------
UNION ALL
SELECT 10, '漏斗单调：pv ≥ click ≥ add_cart ≥ pay',
       'pv>=click>=add_cart>=pay',
       (SELECT printf('%d/%d/%d/%d',
                      SUM(CASE WHEN event_type='pv'       THEN 1 ELSE 0 END),
                      SUM(CASE WHEN event_type='click'    THEN 1 ELSE 0 END),
                      SUM(CASE WHEN event_type='add_cart' THEN 1 ELSE 0 END),
                      SUM(CASE WHEN event_type='pay'      THEN 1 ELSE 0 END))
        FROM dwd_event),
       CASE WHEN (SELECT SUM(CASE WHEN event_type='pv' THEN 1 ELSE 0 END) FROM dwd_event)
               >= (SELECT SUM(CASE WHEN event_type='click' THEN 1 ELSE 0 END) FROM dwd_event)
             AND (SELECT SUM(CASE WHEN event_type='click' THEN 1 ELSE 0 END) FROM dwd_event)
               >= (SELECT SUM(CASE WHEN event_type='add_cart' THEN 1 ELSE 0 END) FROM dwd_event)
             AND (SELECT SUM(CASE WHEN event_type='add_cart' THEN 1 ELSE 0 END) FROM dwd_event)
               >= (SELECT SUM(CASE WHEN event_type='pay' THEN 1 ELSE 0 END) FROM dwd_event)
            THEN 1 ELSE 0 END
UNION ALL
SELECT 11, '大盘日历无断裂（行数 = 数据跨度天数）',
       CAST(julianday((SELECT MAX(event_date) FROM dwd_event))
            - julianday((SELECT MIN(event_date) FROM dwd_event)) AS INTEGER) + 1,
       (SELECT COUNT(*) FROM ads_overview_daily),
       CASE WHEN (SELECT COUNT(*) FROM ads_overview_daily)
               = CAST(julianday((SELECT MAX(event_date) FROM dwd_event))
                      - julianday((SELECT MIN(event_date) FROM dwd_event)) AS INTEGER) + 1
            THEN 1 ELSE 0 END
UNION ALL
SELECT 12, '大盘 DAU 不大于各渠道 DAU 之和（去重不应超过累加）',
       (SELECT SUM(dau) FROM dws_traffic_1d_channel),
       (SELECT SUM(dau) FROM ads_overview_daily),
       CASE WHEN (SELECT SUM(dau) FROM ads_overview_daily)
               <= (SELECT SUM(dau) FROM dws_traffic_1d_channel) THEN 1 ELSE 0 END
UNION ALL
SELECT 13, '留存率取值在 [0,1] 且观察窗标记可用',
       '0<=rate<=1, obs 标记存在',
       (SELECT printf('d1_max=%.4f d7_max=%.4f obs=%d',
                      COALESCE(MAX(d1_rate), 0), COALESCE(MAX(d7_rate), 0),
                      SUM(is_obs_d7)) FROM dws_user_retention),
       CASE WHEN COALESCE((SELECT MAX(d1_rate) FROM dws_user_retention), 0) <= 1
             AND COALESCE((SELECT MIN(d1_rate) FROM dws_user_retention), 0) >= 0
             AND COALESCE((SELECT MAX(d7_rate) FROM dws_user_retention), 0) <= 1
             AND (SELECT COUNT(*) FROM dws_user_retention WHERE is_obs_d7 = 1) > 0
            THEN 1 ELSE 0 END
UNION ALL
SELECT 14, '指标字典 12 项齐全且无空值',
       '12 项',
       (SELECT COUNT(*) || ' 项 / 空值 ' || SUM(CASE WHEN metric_value IS NULL THEN 1 ELSE 0 END)
        FROM ads_metric_summary),
       CASE WHEN (SELECT COUNT(*) FROM ads_metric_summary) = 12
             AND (SELECT COUNT(*) FROM ads_metric_summary WHERE metric_value IS NULL) = 0
            THEN 1 ELSE 0 END
UNION ALL
SELECT 15, '商品健康度覆盖全部在架 SKU',
       (SELECT COUNT(*) FROM dwd_product),
       (SELECT COUNT(*) FROM ads_product_health),
       CASE WHEN (SELECT COUNT(*) FROM ads_product_health) = (SELECT COUNT(*) FROM dwd_product)
            THEN 1 ELSE 0 END
UNION ALL
SELECT 16, '无时间穿越：事件日期不早于注册日期',
       '0 行异常',
       (SELECT COUNT(*) FROM dwd_event WHERE tenure_days < 0),
       CASE WHEN (SELECT COUNT(*) FROM dwd_event WHERE tenure_days < 0) = 0 THEN 1 ELSE 0 END
UNION ALL
-- 下面两条是本次排查中补上的不变量。
-- 它们最初就是**失败**的：订单金额与商品主数据价格完全不一致
-- （13.3 万单无一笔对得上，38% 订单毛利为负）。追查到数据生成脚本
-- 重复抽样了商品维，修掉之后才通过。留着这两条，防止以后再犯。
SELECT 17, '订单单价 = 商品主数据价格（允许 0.01 元误差）',
       '0 笔不一致',
       (SELECT COUNT(*) FROM dwd_order o JOIN dwd_product p ON p.product_id = o.product_id
         WHERE ABS(o.amount / o.quantity - p.price) >= 0.01),
       CASE WHEN (SELECT COUNT(*) FROM dwd_order o JOIN dwd_product p ON p.product_id = o.product_id
                   WHERE ABS(o.amount / o.quantity - p.price) >= 0.01) = 0
            THEN 1 ELSE 0 END
UNION ALL
SELECT 18, '订单毛利非负（目录成本恒低于售价）',
       '0 行负毛利',
       (SELECT COUNT(*) FROM dwd_order WHERE gross_profit < 0),
       CASE WHEN (SELECT COUNT(*) FROM dwd_order WHERE gross_profit < 0) = 0 THEN 1 ELSE 0 END;
