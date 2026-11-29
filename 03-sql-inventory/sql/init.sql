-- =====================================================================
-- init.sql —— 多渠道电商进销存管理系统（ecommerce_db）建库脚本
-- 环境：MySQL 8.0+ / InnoDB / utf8mb4_0900_ai_ci
-- 用法：mysql -u root -p < init.sql     （在干净库上应一次执行到底、零报错）
--
-- 七个块：
--   1 建库与会话参数          2 26 张表（含生成列与 CHECK）
--   3 50 个普通索引 + 32 个唯一索引   4 50 个外键
--   5 触发器（21 个）          6 视图与角色授权
--   7 基础数据
--
-- 由 tools/gen_sql.py 从 07_物理设计.md 生成，不要手改本文件。
-- 改了设计请改 07，再跑 python3 tools/gen_sql.py。
-- =====================================================================

-- ============ 块 1：建库与会话参数 ============
CREATE DATABASE IF NOT EXISTS ecommerce_db
  DEFAULT CHARACTER SET utf8mb4
  DEFAULT COLLATE utf8mb4_0900_ai_ci;
USE ecommerce_db;

SET NAMES utf8mb4;
SET SESSION sql_mode = 'ONLY_FULL_GROUP_BY,STRICT_TRANS_TABLES,NO_ZERO_IN_DATE,'
                     'NO_ZERO_DATE,ERROR_FOR_DIVISION_BY_ZERO,NO_ENGINE_SUBSTITUTION';
SET SESSION innodb_strict_mode = ON;
SET SESSION foreign_key_checks = 0;

-- 可重跑：按依赖倒序删表（不删库，避免误伤同库其它对象）
DROP TABLE IF EXISTS audit_log, sys_user_role, sys_role, sys_user,
  settlement, return_order_item, return_order, backorder, outbound_order,
  sales_order_item, sales_order, customer, inbound_order, purchase_order_item,
  purchase_order, supplier, cost_change_log, stock_flow, stock, warehouse,
  channel_stock_alloc, shop, channel, product_sku, product_spu, category;

-- ============ 块 2：26 张表 ============

-- 表 1/26　`category` 商品类目（8 列）
CREATE TABLE `category` (
  `category_id` INT NOT NULL AUTO_INCREMENT COMMENT '类目内部编号',
  `parent_id` INT COMMENT '上级类目编号',
  `category_name` VARCHAR(50) NOT NULL COMMENT '类目名称',
  `level_no` TINYINT NOT NULL COMMENT '层级',
  `sort_no` INT NOT NULL DEFAULT 0 COMMENT '同级排序号',
  `is_enabled` TINYINT(1) NOT NULL DEFAULT 1 COMMENT '启用标记',
  `created_at` DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP COMMENT '创建/更新时间',
  `updated_at` DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP COMMENT '创建/更新时间',
  PRIMARY KEY (`category_id`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci COMMENT='商品类目';

-- 表 2/26　`product_spu` 商品（SPU）（11 列）
CREATE TABLE `product_spu` (
  `spu_id` INT NOT NULL AUTO_INCREMENT COMMENT '商品内部编号',
  `spu_code` VARCHAR(32) NOT NULL COMMENT '商品编码',
  `spu_name` VARCHAR(100) NOT NULL COMMENT '商品名称',
  `category_id` INT NOT NULL COMMENT '所属类目',
  `brand_name` VARCHAR(50) COMMENT '品牌名称',
  `main_image_url` VARCHAR(255) COMMENT '主图地址',
  `unit_name` VARCHAR(10) NOT NULL COMMENT '计量单位',
  `description` VARCHAR(500) COMMENT '商品描述',
  `is_enabled` TINYINT(1) NOT NULL DEFAULT 1 COMMENT '启用标记',
  `created_at` DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP COMMENT '创建/更新时间',
  `updated_at` DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP COMMENT '创建/更新时间',
  PRIMARY KEY (`spu_id`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci COMMENT='商品（SPU）';

-- 表 3/26　`product_sku` 商品规格（SKU）（18 列）
CREATE TABLE `product_sku` (
  `sku_id` INT NOT NULL AUTO_INCREMENT COMMENT 'SKU 内部编号',
  `sku_code` VARCHAR(32) NOT NULL COMMENT '内部 SKU 编码',
  `spu_id` INT NOT NULL COMMENT '所属商品',
  `spec_attrs` JSON NOT NULL COMMENT '规格组合',
  `spec_key` VARCHAR(100) GENERATED ALWAYS AS (JSON_UNQUOTE(JSON_EXTRACT(spec_attrs, '$'))) STORED NOT NULL COMMENT '规格组合规范化串（物理层生成列）',
  `barcode` VARCHAR(32) COMMENT '条码',
  `platform_goods_no` JSON COMMENT '平台商品编号',
  `retail_price` DECIMAL(12,2) NOT NULL COMMENT '零售价',
  `preset_cost` DECIMAL(12,2) COMMENT '预设供货成本',
  `avg_cost` DECIMAL(12,2) NOT NULL DEFAULT 0 COMMENT '当前移动加权成本',
  `weight_g` INT COMMENT '重量（克）',
  `volume_cm3` INT COMMENT '体积（立方厘米）',
  `safety_qty` INT NOT NULL DEFAULT 10 COMMENT '库存预警下限',
  `allow_oversell` TINYINT(1) NOT NULL DEFAULT 0 COMMENT '是否允许超卖',
  `expiry_mgmt` TINYINT(1) NOT NULL DEFAULT 0 COMMENT '是否启用效期管控',
  `is_enabled` TINYINT(1) NOT NULL DEFAULT 1 COMMENT '启用标记',
  `created_at` DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP COMMENT '创建/更新时间',
  `updated_at` DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP COMMENT '创建/更新时间',
  PRIMARY KEY (`sku_id`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci COMMENT='商品规格（SKU）';

-- 表 4/26　`channel` 销售渠道（9 列）
CREATE TABLE `channel` (
  `channel_id` INT NOT NULL AUTO_INCREMENT COMMENT '渠道编号',
  `channel_code` VARCHAR(16) NOT NULL COMMENT '渠道代码',
  `channel_name` VARCHAR(30) NOT NULL COMMENT '渠道名称',
  `platform_type` VARCHAR(20) NOT NULL COMMENT '平台类型',
  `commission_rate` DECIMAL(5,4) NOT NULL DEFAULT 0 COMMENT '平台扣点率',
  `settle_cycle_days` INT NOT NULL DEFAULT 15 COMMENT '结算周期（天）',
  `is_enabled` TINYINT(1) NOT NULL DEFAULT 1 COMMENT '启用标记',
  `created_at` DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP COMMENT '创建/更新时间',
  `updated_at` DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP COMMENT '创建/更新时间',
  PRIMARY KEY (`channel_id`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci COMMENT='销售渠道';

-- 表 5/26　`shop` 店铺（9 列）
CREATE TABLE `shop` (
  `shop_id` INT NOT NULL AUTO_INCREMENT COMMENT '店铺编号',
  `channel_id` INT NOT NULL COMMENT '所属渠道',
  `shop_code` VARCHAR(32) NOT NULL COMMENT '店铺代码',
  `shop_name` VARCHAR(60) NOT NULL COMMENT '店铺名称',
  `shop_type` VARCHAR(20) NOT NULL COMMENT '店铺类型',
  `is_authorized` TINYINT(1) NOT NULL DEFAULT 0 COMMENT '平台授权状态',
  `is_enabled` TINYINT(1) NOT NULL DEFAULT 1 COMMENT '启用标记',
  `created_at` DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP COMMENT '创建/更新时间',
  `updated_at` DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP COMMENT '创建/更新时间',
  PRIMARY KEY (`shop_id`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci COMMENT='店铺';

-- 表 6/26　`channel_stock_alloc` 渠道库存配额（8 列）
CREATE TABLE `channel_stock_alloc` (
  `alloc_id` INT NOT NULL AUTO_INCREMENT COMMENT '配额记录编号',
  `channel_id` INT NOT NULL COMMENT '渠道',
  `warehouse_id` INT NOT NULL COMMENT '仓库',
  `sku_id` INT NOT NULL COMMENT 'SKU',
  `alloc_qty` INT NOT NULL COMMENT '配额总量',
  `used_qty` INT NOT NULL DEFAULT 0 COMMENT '已占用数量',
  `created_at` DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP COMMENT '创建/更新时间',
  `updated_at` DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP COMMENT '创建/更新时间',
  PRIMARY KEY (`alloc_id`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci COMMENT='渠道库存配额';

-- 表 7/26　`warehouse` 仓库（9 列）
CREATE TABLE `warehouse` (
  `warehouse_id` INT NOT NULL AUTO_INCREMENT COMMENT '仓库编号',
  `warehouse_code` VARCHAR(16) NOT NULL COMMENT '仓库代码',
  `warehouse_name` VARCHAR(50) NOT NULL COMMENT '仓库名称',
  `warehouse_type` VARCHAR(20) NOT NULL COMMENT '仓库类型',
  `address` VARCHAR(200) COMMENT '仓库地址',
  `manager_name` VARCHAR(30) COMMENT '负责人',
  `is_enabled` TINYINT(1) NOT NULL DEFAULT 1 COMMENT '启用标记',
  `created_at` DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP COMMENT '创建/更新时间',
  `updated_at` DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP COMMENT '创建/更新时间',
  PRIMARY KEY (`warehouse_id`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci COMMENT='仓库';

-- 表 8/26　`stock` 库存台账（10 列）
CREATE TABLE `stock` (
  `stock_id` INT NOT NULL AUTO_INCREMENT COMMENT '台账记录编号',
  `warehouse_id` INT NOT NULL COMMENT '仓库',
  `sku_id` INT NOT NULL COMMENT 'SKU',
  `available_qty` INT NOT NULL COMMENT '可用库存',
  `locked_qty` INT NOT NULL COMMENT '锁定库存',
  `in_transit_qty` INT NOT NULL COMMENT '在途库存',
  `defective_qty` INT NOT NULL COMMENT '次品库存',
  `version_no` INT NOT NULL DEFAULT 0 COMMENT '版本号',
  `created_at` DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP COMMENT '创建/更新时间',
  `updated_at` DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP COMMENT '创建/更新时间',
  PRIMARY KEY (`stock_id`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci COMMENT='库存台账';

-- 表 9/26　`stock_flow` 库存流水（22 列）
CREATE TABLE `stock_flow` (
  `flow_id` BIGINT NOT NULL AUTO_INCREMENT COMMENT '流水编号',
  `flow_no` VARCHAR(32) NOT NULL COMMENT '流水单号',
  `warehouse_id` INT NOT NULL COMMENT '仓库',
  `sku_id` INT NOT NULL COMMENT 'SKU',
  `channel_id` INT COMMENT '渠道',
  `biz_type` VARCHAR(20) NOT NULL COMMENT '业务类型',
  `doc_type` VARCHAR(20) NOT NULL COMMENT '来源单据类型',
  `doc_no` VARCHAR(32) NOT NULL COMMENT '来源单据编号',
  `change_available` INT NOT NULL DEFAULT 0 COMMENT '可用库存变动量',
  `change_locked` INT NOT NULL DEFAULT 0 COMMENT '锁定库存变动量',
  `change_in_transit` INT NOT NULL DEFAULT 0 COMMENT '在途库存变动量',
  `change_defective` INT NOT NULL DEFAULT 0 COMMENT '次品库存变动量',
  `available_after` INT NOT NULL COMMENT '变动后可用结存',
  `locked_after` INT NOT NULL COMMENT '变动后锁定结存',
  `in_transit_after` INT NOT NULL COMMENT '变动后在途结存',
  `defective_after` INT NOT NULL COMMENT '变动后次品结存',
  `unit_cost` DECIMAL(12,2) NOT NULL COMMENT '单位成本（变动时点）',
  `operator_id` INT NOT NULL COMMENT '操作人',
  `occurred_at` DATETIME NOT NULL COMMENT '变动时间',
  `remark` VARCHAR(200) COMMENT '备注',
  `created_at` DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP COMMENT '创建时间',
  `updated_at` DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP COMMENT '更新时间',
  PRIMARY KEY (`flow_id`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci COMMENT='库存流水';

-- 表 10/26　`cost_change_log` 成本变更记录（13 列）
CREATE TABLE `cost_change_log` (
  `log_id` INT NOT NULL AUTO_INCREMENT COMMENT '记录编号',
  `sku_id` INT NOT NULL COMMENT 'SKU',
  `doc_no` VARCHAR(32) NOT NULL COMMENT '触发单据编号',
  `cost_before` DECIMAL(12,2) NOT NULL COMMENT '变更前单位成本',
  `cost_after` DECIMAL(12,2) NOT NULL COMMENT '变更后单位成本',
  `qty_in` INT NOT NULL COMMENT '本次入库数量',
  `amount_in` DECIMAL(12,2) NOT NULL COMMENT '本次入库金额',
  `balance_qty` INT NOT NULL COMMENT '变更后结存数量',
  `balance_amount` DECIMAL(12,2) NOT NULL COMMENT '变更后结存金额',
  `operator_id` INT NOT NULL COMMENT '操作人',
  `changed_at` DATETIME NOT NULL COMMENT '变更时间',
  `created_at` DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP COMMENT '创建时间',
  `updated_at` DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP COMMENT '更新时间',
  PRIMARY KEY (`log_id`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci COMMENT='成本变更记录';

-- 表 11/26　`supplier` 供应商（12 列）
CREATE TABLE `supplier` (
  `supplier_id` INT NOT NULL AUTO_INCREMENT COMMENT '供应商编号',
  `supplier_code` VARCHAR(32) NOT NULL COMMENT '供应商代码',
  `supplier_name` VARCHAR(100) NOT NULL COMMENT '供应商名称',
  `credit_code` VARCHAR(18) COMMENT '统一社会信用代码',
  `contact_name` VARCHAR(30) COMMENT '联系人',
  `contact_phone` VARCHAR(20) COMMENT '联系电话',
  `settle_type` VARCHAR(20) NOT NULL COMMENT '结算方式',
  `settle_days` INT NOT NULL DEFAULT 30 COMMENT '约定账期（天）',
  `bank_info` VARCHAR(200) COMMENT '开户信息',
  `is_enabled` TINYINT(1) NOT NULL DEFAULT 1 COMMENT '启用标记',
  `created_at` DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP COMMENT '创建/更新时间',
  `updated_at` DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP COMMENT '创建/更新时间',
  PRIMARY KEY (`supplier_id`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci COMMENT='供应商';

-- 表 12/26　`purchase_order` 采购订单（16 列）
CREATE TABLE `purchase_order` (
  `po_id` INT NOT NULL AUTO_INCREMENT COMMENT '采购单内部编号',
  `po_no` VARCHAR(32) NOT NULL COMMENT '采购单号',
  `supplier_id` INT NOT NULL COMMENT '供应商',
  `supplier_name_snapshot` VARCHAR(100) NOT NULL COMMENT '供应商名称〔快照〕',
  `order_date` DATETIME NOT NULL COMMENT '下单日期',
  `expect_date` DATETIME COMMENT '预计交货日期',
  `total_amount` DECIMAL(12,2) NOT NULL COMMENT '订单总金额',
  `settle_type` VARCHAR(20) NOT NULL COMMENT '结算方式',
  `biz_status` VARCHAR(20) NOT NULL COMMENT '业务状态',
  `audit_status` VARCHAR(10) NOT NULL COMMENT '审核状态',
  `auditor_id` INT COMMENT '审核人',
  `audit_time` DATETIME COMMENT '审核时间',
  `reverse_doc_no` VARCHAR(32) COMMENT '冲销单号',
  `created_by` INT NOT NULL COMMENT '制单人',
  `created_at` DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP COMMENT '创建/更新时间',
  `updated_at` DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP COMMENT '创建/更新时间',
  PRIMARY KEY (`po_id`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci COMMENT='采购订单';

-- 表 13/26　`purchase_order_item` 采购订单明细（9 列）
CREATE TABLE `purchase_order_item` (
  `po_item_id` INT NOT NULL AUTO_INCREMENT COMMENT '明细编号',
  `po_id` INT NOT NULL COMMENT '所属采购单',
  `sku_id` INT NOT NULL COMMENT 'SKU',
  `order_qty` INT NOT NULL COMMENT '订购数量',
  `unit_price` DECIMAL(12,2) NOT NULL COMMENT '约定单价',
  `amount` DECIMAL(12,2) GENERATED ALWAYS AS (order_qty * unit_price) STORED NOT NULL COMMENT '行金额',
  `in_qty` INT NOT NULL DEFAULT 0 COMMENT '累计已入库数量',
  `created_at` DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP COMMENT '创建/更新时间',
  `updated_at` DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP COMMENT '创建/更新时间',
  PRIMARY KEY (`po_item_id`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci COMMENT='采购订单明细';

-- 表 14/26　`inbound_order` 采购入库单（21 列）
CREATE TABLE `inbound_order` (
  `inbound_id` INT NOT NULL AUTO_INCREMENT COMMENT '入库单编号',
  `inbound_no` VARCHAR(32) NOT NULL COMMENT '入库单号',
  `inbound_batch_no` VARCHAR(32) NOT NULL COMMENT '到货批次号',
  `po_id` INT NOT NULL COMMENT '关联采购单',
  `po_item_id` INT NOT NULL COMMENT '关联采购明细',
  `supplier_id` INT NOT NULL COMMENT '供应商',
  `supplier_name_snapshot` VARCHAR(100) NOT NULL COMMENT '供应商名称〔快照〕',
  `warehouse_id` INT NOT NULL COMMENT '收货仓库',
  `sku_id` INT NOT NULL COMMENT '收货 SKU',
  `doc_direction` VARCHAR(10) NOT NULL COMMENT '单据方向',
  `inbound_qty` INT NOT NULL COMMENT '实际收货数量',
  `unit_cost` DECIMAL(12,2) NOT NULL COMMENT '入库单价',
  `amount` DECIMAL(12,2) GENERATED ALWAYS AS (inbound_qty * unit_cost) STORED NOT NULL COMMENT '入库金额',
  `is_over_receive` TINYINT(1) NOT NULL DEFAULT 0 COMMENT '是否超收',
  `over_receive_reason` VARCHAR(200) COMMENT '超收原因',
  `audit_status` VARCHAR(10) NOT NULL COMMENT '审核状态',
  `auditor_id` INT COMMENT '审核人',
  `audit_time` DATETIME COMMENT '审核时间',
  `reverse_doc_no` VARCHAR(32) COMMENT '冲销单号',
  `created_at` DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP COMMENT '创建/更新时间',
  `updated_at` DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP COMMENT '创建/更新时间',
  PRIMARY KEY (`inbound_id`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci COMMENT='采购入库单';

-- 表 15/26　`customer` 客户档案（9 列）
CREATE TABLE `customer` (
  `customer_id` INT NOT NULL AUTO_INCREMENT COMMENT '客户编号',
  `channel_id` INT NOT NULL COMMENT '来源渠道',
  `buyer_nick` VARCHAR(50) NOT NULL COMMENT '买家昵称',
  `phone` VARCHAR(20) NOT NULL COMMENT '手机号',
  `default_address` VARCHAR(200) COMMENT '默认收货地址',
  `order_count` INT NOT NULL DEFAULT 0 COMMENT '累计订单数',
  `last_order_at` DATETIME COMMENT '最近下单时间',
  `created_at` DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP COMMENT '创建/更新时间',
  `updated_at` DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP COMMENT '创建/更新时间',
  PRIMARY KEY (`customer_id`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci COMMENT='客户档案';

-- 表 16/26　`sales_order` 销售订单（27 列）
CREATE TABLE `sales_order` (
  `order_id` INT NOT NULL AUTO_INCREMENT COMMENT '订单内部编号',
  `order_no` VARCHAR(32) NOT NULL COMMENT '系统内部单号',
  `platform_order_no` VARCHAR(64) COMMENT '平台订单号',
  `channel_id` INT NOT NULL COMMENT '渠道',
  `shop_id` INT NOT NULL COMMENT '店铺',
  `customer_id` INT COMMENT '客户',
  `buyer_nick` VARCHAR(50) NOT NULL COMMENT '买家昵称〔快照〕',
  `buyer_phone` VARCHAR(20) NOT NULL COMMENT '买家手机号〔快照〕',
  `receiver_name` VARCHAR(30) NOT NULL COMMENT '收货人〔快照〕',
  `receiver_phone` VARCHAR(20) NOT NULL COMMENT '收货电话〔快照〕',
  `receiver_address` VARCHAR(200) NOT NULL COMMENT '收货地址〔快照〕',
  `order_source` VARCHAR(10) NOT NULL COMMENT '订单来源',
  `order_status` VARCHAR(10) NOT NULL COMMENT '订单状态',
  `total_amount` DECIMAL(12,2) NOT NULL COMMENT '商品金额',
  `freight_amount` DECIMAL(12,2) NOT NULL DEFAULT 0 COMMENT '运费',
  `discount_amount` DECIMAL(12,2) NOT NULL DEFAULT 0 COMMENT '优惠金额',
  `commission_amount` DECIMAL(12,2) NOT NULL DEFAULT 0 COMMENT '平台扣点',
  `pay_amount` DECIMAL(12,2) GENERATED ALWAYS AS (total_amount + freight_amount - discount_amount) STORED NOT NULL COMMENT '实付金额',
  `order_time` DATETIME NOT NULL COMMENT '下单时间',
  `pay_time` DATETIME COMMENT '付款时间',
  `audit_status` VARCHAR(10) NOT NULL COMMENT '审核状态',
  `auditor_id` INT COMMENT '审核人',
  `audit_time` DATETIME COMMENT '审核时间',
  `reverse_doc_no` VARCHAR(32) COMMENT '冲销单号',
  `remark` VARCHAR(200) COMMENT '备注',
  `created_at` DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP COMMENT '创建/更新时间',
  `updated_at` DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP COMMENT '创建/更新时间',
  PRIMARY KEY (`order_id`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci COMMENT='销售订单';

-- 表 17/26　`sales_order_item` 订单明细（12 列）
CREATE TABLE `sales_order_item` (
  `item_id` INT NOT NULL AUTO_INCREMENT COMMENT '明细编号',
  `order_id` INT NOT NULL COMMENT '所属订单',
  `sku_id` INT NOT NULL COMMENT 'SKU',
  `sku_code_snapshot` VARCHAR(32) NOT NULL COMMENT 'SKU 编码〔快照〕',
  `sku_name_snapshot` VARCHAR(150) NOT NULL COMMENT '商品规格名称〔快照〕',
  `qty` INT NOT NULL COMMENT '购买数量',
  `unit_price` DECIMAL(12,2) NOT NULL COMMENT '成交单价',
  `discount_amount` DECIMAL(12,2) NOT NULL DEFAULT 0 COMMENT '行优惠金额',
  `amount` DECIMAL(12,2) GENERATED ALWAYS AS (qty * unit_price - discount_amount) STORED NOT NULL COMMENT '行金额',
  `cost_snapshot` DECIMAL(12,2) NOT NULL COMMENT '出库时点单位成本〔快照〕',
  `created_at` DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP COMMENT '创建/更新时间',
  `updated_at` DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP COMMENT '创建/更新时间',
  PRIMARY KEY (`item_id`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci COMMENT='订单明细';

-- 表 18/26　`outbound_order` 销售出库单（18 列）
CREATE TABLE `outbound_order` (
  `outbound_id` INT NOT NULL AUTO_INCREMENT COMMENT '出库单编号',
  `outbound_no` VARCHAR(32) NOT NULL COMMENT '出库单号',
  `order_id` INT NOT NULL COMMENT '关联销售订单',
  `order_item_id` INT NOT NULL COMMENT '关联订单明细',
  `warehouse_id` INT NOT NULL COMMENT '出库仓库',
  `sku_id` INT NOT NULL COMMENT '出库 SKU',
  `outbound_qty` INT NOT NULL COMMENT '实拣数量',
  `diff_reason` VARCHAR(20) COMMENT '差异原因',
  `package_no` VARCHAR(32) NOT NULL COMMENT '包裹号',
  `carrier` VARCHAR(20) NOT NULL COMMENT '物流公司',
  `waybill_no` VARCHAR(64) NOT NULL COMMENT '运单号',
  `outbound_time` DATETIME NOT NULL COMMENT '出库时间',
  `audit_status` VARCHAR(10) NOT NULL COMMENT '审核状态',
  `auditor_id` INT COMMENT '审核人',
  `audit_time` DATETIME COMMENT '审核时间',
  `reverse_doc_no` VARCHAR(32) COMMENT '冲销单号',
  `created_at` DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP COMMENT '创建/更新时间',
  `updated_at` DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP COMMENT '创建/更新时间',
  PRIMARY KEY (`outbound_id`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci COMMENT='销售出库单';

-- 表 19/26　`backorder` 欠货单（10 列）
CREATE TABLE `backorder` (
  `backorder_id` INT NOT NULL AUTO_INCREMENT COMMENT '欠货单编号',
  `backorder_no` VARCHAR(32) NOT NULL COMMENT '欠货单号',
  `order_id` INT NOT NULL COMMENT '关联销售订单',
  `order_item_id` INT NOT NULL COMMENT '关联订单明细',
  `sku_id` INT NOT NULL COMMENT '欠货 SKU',
  `shortage_qty` INT NOT NULL COMMENT '缺口数量',
  `fulfilled_qty` INT NOT NULL DEFAULT 0 COMMENT '已补发数量',
  `status` VARCHAR(10) NOT NULL COMMENT '欠货状态',
  `created_at` DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP COMMENT '创建/更新时间',
  `updated_at` DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP COMMENT '创建/更新时间',
  PRIMARY KEY (`backorder_id`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci COMMENT='欠货单';

-- 表 20/26　`return_order` 售后单（17 列）
CREATE TABLE `return_order` (
  `return_id` INT NOT NULL AUTO_INCREMENT COMMENT '售后单编号',
  `return_no` VARCHAR(32) NOT NULL COMMENT '售后单号',
  `order_id` INT NOT NULL COMMENT '原销售订单',
  `customer_id` INT COMMENT '客户',
  `return_type` VARCHAR(10) NOT NULL COMMENT '售后类型',
  `return_reason` VARCHAR(20) NOT NULL COMMENT '退货原因',
  `refund_amount` DECIMAL(12,2) NOT NULL COMMENT '退款金额',
  `return_logistics_no` VARCHAR(64) COMMENT '退回物流单号',
  `receive_time` DATETIME COMMENT '退回件签收时间',
  `qc_result` VARCHAR(10) COMMENT '质检结论',
  `status` VARCHAR(10) NOT NULL COMMENT '处理状态',
  `audit_status` VARCHAR(10) NOT NULL COMMENT '审核状态',
  `auditor_id` INT COMMENT '审核人',
  `audit_time` DATETIME COMMENT '审核时间',
  `reverse_doc_no` VARCHAR(32) COMMENT '冲销单号',
  `created_at` DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP COMMENT '创建/更新 时间',
  `updated_at` DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP COMMENT '创建/更新 时间',
  PRIMARY KEY (`return_id`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci COMMENT='售后单';

-- 表 21/26　`return_order_item` 售后明细（10 列）
CREATE TABLE `return_order_item` (
  `return_item_id` INT NOT NULL AUTO_INCREMENT COMMENT '明细编号',
  `return_id` INT NOT NULL COMMENT '所属售后单',
  `order_item_id` INT NOT NULL COMMENT '原订单明细',
  `sku_id` INT NOT NULL COMMENT 'SKU',
  `return_qty` INT NOT NULL COMMENT '退回数量',
  `inbound_qty` INT NOT NULL DEFAULT 0 COMMENT '实际入库数量',
  `unit_price` DECIMAL(12,2) NOT NULL COMMENT '原成交单价〔快照〕',
  `refund_amount` DECIMAL(12,2) GENERATED ALWAYS AS (return_qty * unit_price) STORED NOT NULL COMMENT '行退款金额',
  `created_at` DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP COMMENT '创建/更新时间',
  `updated_at` DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP COMMENT '创建/更新时间',
  PRIMARY KEY (`return_item_id`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci COMMENT='售后明细';

-- 表 22/26　`settlement` 渠道结算单（14 列）
CREATE TABLE `settlement` (
  `settlement_id` INT NOT NULL AUTO_INCREMENT COMMENT '结算单编号',
  `settlement_no` VARCHAR(32) NOT NULL COMMENT '结算单号',
  `channel_id` INT NOT NULL COMMENT '结算渠道',
  `period_start` DATE NOT NULL COMMENT '账期开始日',
  `period_end` DATE NOT NULL COMMENT '账期结束日',
  `order_count` INT NOT NULL COMMENT '期内在单量',
  `settle_amount` DECIMAL(12,2) NOT NULL COMMENT '应结金额',
  `commission_amount` DECIMAL(12,2) NOT NULL COMMENT '平台扣点合计',
  `refund_amount` DECIMAL(12,2) NOT NULL COMMENT '退款冲减',
  `actual_amount` DECIMAL(12,2) GENERATED ALWAYS AS (settle_amount - commission_amount - refund_amount) STORED NOT NULL COMMENT '实结金额',
  `settle_status` VARCHAR(10) NOT NULL COMMENT '结算状态',
  `settle_time` DATETIME COMMENT '结算时间',
  `created_at` DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP COMMENT '创建/更新时间',
  `updated_at` DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP COMMENT '创建/更新时间',
  PRIMARY KEY (`settlement_id`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci COMMENT='渠道结算单';

-- 表 23/26　`sys_user` 系统用户（10 列）
CREATE TABLE `sys_user` (
  `user_id` INT NOT NULL AUTO_INCREMENT COMMENT '用户编号',
  `user_code` VARCHAR(32) NOT NULL COMMENT '登录账号',
  `user_name` VARCHAR(30) NOT NULL COMMENT '姓名',
  `password_hash` VARCHAR(128) NOT NULL COMMENT '密码哈希',
  `phone` VARCHAR(20) COMMENT '联系电话',
  `dept_name` VARCHAR(10) NOT NULL COMMENT '所属部门',
  `is_enabled` TINYINT(1) NOT NULL DEFAULT 1 COMMENT '启用标记',
  `last_login_at` DATETIME COMMENT '最近登录时间',
  `created_at` DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP COMMENT '创建/更新时间',
  `updated_at` DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP COMMENT '创建/更新时间',
  PRIMARY KEY (`user_id`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci COMMENT='系统用户';

-- 表 24/26　`sys_role` 角色（8 列）
CREATE TABLE `sys_role` (
  `role_id` INT NOT NULL AUTO_INCREMENT COMMENT '角色编号',
  `role_code` VARCHAR(32) NOT NULL COMMENT '角色代码',
  `role_name` VARCHAR(30) NOT NULL COMMENT '角色名称',
  `data_scope` VARCHAR(10) NOT NULL COMMENT '数据范围',
  `menu_perms` JSON COMMENT '菜单权限',
  `is_enabled` TINYINT(1) NOT NULL DEFAULT 1 COMMENT '启用标记',
  `created_at` DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP COMMENT '创建/更新时间',
  `updated_at` DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP COMMENT '创建/更新时间',
  PRIMARY KEY (`role_id`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci COMMENT='角色';

-- 表 25/26　`sys_user_role` 用户角色（3 列）
CREATE TABLE `sys_user_role` (
  `user_id` INT NOT NULL COMMENT '用户',
  `role_id` INT NOT NULL COMMENT '角色',
  `granted_at` DATETIME NOT NULL COMMENT '授权时间',
  PRIMARY KEY (`user_id`, `role_id`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci COMMENT='用户角色';

-- 表 26/26　`audit_log` 审计日志（12 列）
CREATE TABLE `audit_log` (
  `log_id` BIGINT NOT NULL AUTO_INCREMENT COMMENT '日志编号',
  `operator_id` INT NOT NULL COMMENT '操作人编号',
  `operator_name` VARCHAR(30) NOT NULL COMMENT '操作人姓名',
  `op_type` VARCHAR(10) NOT NULL COMMENT '操作类型',
  `op_object` VARCHAR(100) NOT NULL COMMENT '操作对象',
  `biz_doc_no` VARCHAR(32) COMMENT '关联单据编号',
  `value_before` JSON COMMENT '变更前值',
  `value_after` JSON COMMENT '变更后值',
  `terminal_ip` VARCHAR(45) COMMENT '操作终端',
  `op_result` VARCHAR(10) NOT NULL COMMENT '操作结果',
  `occurred_at` DATETIME NOT NULL COMMENT '操作时间',
  `updated_at` DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP COMMENT '更新时间',
  PRIMARY KEY (`log_id`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci COMMENT='审计日志';

-- 用户定义完整性（C6–C10）：43 条 CHECK。集中放在建表之后，一句话能数清全库有多少条业务规则
ALTER TABLE `stock` ADD CONSTRAINT `ck_stk_available` CHECK (available_qty  >= 0);
ALTER TABLE `stock` ADD CONSTRAINT `ck_stk_locked` CHECK (locked_qty     >= 0);
ALTER TABLE `stock` ADD CONSTRAINT `ck_stk_in_transit` CHECK (in_transit_qty >= 0);
ALTER TABLE `stock` ADD CONSTRAINT `ck_stk_defective` CHECK (defective_qty  >= 0);
ALTER TABLE `channel_stock_alloc` ADD CONSTRAINT `ck_alloc_used` CHECK (used_qty <= alloc_qty);
ALTER TABLE `backorder` ADD CONSTRAINT `ck_bo_fulfilled` CHECK (fulfilled_qty <= shortage_qty);
ALTER TABLE `product_sku` ADD CONSTRAINT `ck_sku_retail_price` CHECK (retail_price >= 0);
ALTER TABLE `product_sku` ADD CONSTRAINT `ck_sku_preset_cost` CHECK (preset_cost IS NULL OR preset_cost >= 0);
ALTER TABLE `product_sku` ADD CONSTRAINT `ck_sku_avg_cost` CHECK (avg_cost >= 0);
ALTER TABLE `inbound_order` ADD CONSTRAINT `ck_ib_amount` CHECK (amount <> 0);
ALTER TABLE `sales_order_item` ADD CONSTRAINT `ck_soi_qty` CHECK (qty > 0);
ALTER TABLE `purchase_order_item` ADD CONSTRAINT `ck_poi_qty` CHECK (order_qty > 0);
ALTER TABLE `outbound_order` ADD CONSTRAINT `ck_ob_qty` CHECK (outbound_qty > 0);
ALTER TABLE `sales_order` ADD CONSTRAINT `ck_so_status` CHECK (order_status IN ('待付款','待发货','已发货','已签收','退款中','已退款','已关闭'));
ALTER TABLE `sales_order` ADD CONSTRAINT `ck_so_audit_status` CHECK (audit_status IN ('草稿','已审核','已冲销'));
ALTER TABLE `purchase_order` ADD CONSTRAINT `ck_po_biz_status` CHECK (biz_status IN ('待到货','部分入库','全部入库','已取消'));
ALTER TABLE `purchase_order` ADD CONSTRAINT `ck_po_audit_status` CHECK (audit_status IN ('草稿','已审核','已冲销'));
ALTER TABLE `inbound_order` ADD CONSTRAINT `ck_ib_audit_status` CHECK (audit_status IN ('草稿','已审核','已冲销'));
ALTER TABLE `outbound_order` ADD CONSTRAINT `ck_ob_audit_status` CHECK (audit_status IN ('草稿','已审核','已冲销'));
ALTER TABLE `return_order` ADD CONSTRAINT `ck_ro_audit_status` CHECK (audit_status IN ('草稿','已审核','已冲销'));
ALTER TABLE `settlement` ADD CONSTRAINT `ck_st_status` CHECK (settle_status IN ('待结算','已结算','已封账','有差异'));
ALTER TABLE `return_order` ADD CONSTRAINT `ck_ro_type` CHECK (return_type IN ('退货入库','换货','仅退款'));
ALTER TABLE `return_order` ADD CONSTRAINT `ck_ro_status` CHECK (status IN ('待收货','已收货','质检中','已完成','已拒绝'));
ALTER TABLE `return_order` ADD CONSTRAINT `ck_ro_qc` CHECK (return_type = '仅退款' OR qc_result IS NOT NULL);
ALTER TABLE `return_order` ADD CONSTRAINT `ck_ro_qc_value` CHECK (qc_result IS NULL OR qc_result IN ('待检','合格','瑕疵','损坏'));
ALTER TABLE `backorder` ADD CONSTRAINT `ck_bo_status` CHECK (status IN ('待补货','已补发','已取消'));
ALTER TABLE `stock_flow` ADD CONSTRAINT `ck_flow_biz_type` CHECK (biz_type IN ('采购入库','采购退货','销售出库','售后退回','调拨出','调拨入','盘盈','盘亏','库存调整','欠货补发'));
ALTER TABLE `stock_flow` ADD CONSTRAINT `ck_flow_doc_type` CHECK (doc_type IN ('入库单','出库单','售后单','调拨单','盘点单','调整单','欠货单'));
ALTER TABLE `inbound_order` ADD CONSTRAINT `ck_ib_direction` CHECK ((doc_direction = '入库' AND inbound_qty > 0) OR (doc_direction = '退货' AND inbound_qty < 0));
ALTER TABLE `inbound_order` ADD CONSTRAINT `ck_ib_over_receive` CHECK (is_over_receive = 0 OR over_receive_reason IS NOT NULL);
ALTER TABLE `settlement` ADD CONSTRAINT `ck_st_time` CHECK (settle_status <> '已封账' OR settle_time IS NOT NULL);
ALTER TABLE `sales_order` ADD CONSTRAINT `ck_so_source` CHECK (order_source IN ('平台同步','手工录入'));
ALTER TABLE `audit_log` ADD CONSTRAINT `ck_al_op_result` CHECK (op_result IN ('成功','失败'));
ALTER TABLE `sales_order` ADD CONSTRAINT `ck_so_audit_fields` CHECK ((audit_status='草稿'   AND auditor_id IS NULL     AND audit_time IS NULL) OR (audit_status='已审核' AND auditor_id IS NOT NULL AND audit_time IS NOT NULL) OR (audit_status='已冲销' AND auditor_id IS NOT NULL AND reverse_doc_no IS NOT NULL));
ALTER TABLE `purchase_order` ADD CONSTRAINT `ck_po_audit_fields` CHECK ((audit_status='草稿'   AND auditor_id IS NULL     AND audit_time IS NULL) OR (audit_status='已审核' AND auditor_id IS NOT NULL AND audit_time IS NOT NULL) OR (audit_status='已冲销' AND auditor_id IS NOT NULL AND reverse_doc_no IS NOT NULL));
ALTER TABLE `inbound_order` ADD CONSTRAINT `ck_ib_audit_fields` CHECK ((audit_status='草稿'   AND auditor_id IS NULL     AND audit_time IS NULL) OR (audit_status='已审核' AND auditor_id IS NOT NULL AND audit_time IS NOT NULL) OR (audit_status='已冲销' AND auditor_id IS NOT NULL AND reverse_doc_no IS NOT NULL));
ALTER TABLE `outbound_order` ADD CONSTRAINT `ck_ob_audit_fields` CHECK ((audit_status='草稿'   AND auditor_id IS NULL     AND audit_time IS NULL) OR (audit_status='已审核' AND auditor_id IS NOT NULL AND audit_time IS NOT NULL) OR (audit_status='已冲销' AND auditor_id IS NOT NULL AND reverse_doc_no IS NOT NULL));
ALTER TABLE `return_order` ADD CONSTRAINT `ck_ro_audit_fields` CHECK ((audit_status='草稿'   AND auditor_id IS NULL     AND audit_time IS NULL) OR (audit_status='已审核' AND auditor_id IS NOT NULL AND audit_time IS NOT NULL) OR (audit_status='已冲销' AND auditor_id IS NOT NULL AND reverse_doc_no IS NOT NULL));
ALTER TABLE `stock_flow` ADD CONSTRAINT `ck_flow_not_all_zero` CHECK (change_available <> 0 OR change_locked <> 0 OR change_in_transit <> 0 OR change_defective <> 0);
ALTER TABLE `stock_flow` ADD CONSTRAINT `ck_flow_after_available` CHECK (available_after  >= 0);
ALTER TABLE `stock_flow` ADD CONSTRAINT `ck_flow_after_locked` CHECK (locked_after     >= 0);
ALTER TABLE `stock_flow` ADD CONSTRAINT `ck_flow_after_in_transit` CHECK (in_transit_after >= 0);
ALTER TABLE `stock_flow` ADD CONSTRAINT `ck_flow_after_defective` CHECK (defective_after  >= 0);

-- ============ 块 3：50 个普通索引 + 32 个唯一索引 ============
-- category 商品类目（1 个二级索引）
ALTER TABLE `category` ADD UNIQUE `uk_cat_parent_name` (`parent_id`, `category_name`);
-- product_spu 商品（SPU）（2 个二级索引）
ALTER TABLE `product_spu` ADD UNIQUE `uk_spu_code` (`spu_code`);
ALTER TABLE `product_spu` ADD KEY `idx_spu_category` (`category_id`);
-- product_sku 商品规格（SKU）（3 个二级索引）
ALTER TABLE `product_sku` ADD UNIQUE `uk_sku_code` (`sku_code`);
ALTER TABLE `product_sku` ADD UNIQUE `uk_sku_barcode` (`barcode`);
ALTER TABLE `product_sku` ADD UNIQUE `uk_sku_spu_spec` (`spu_id`, `spec_key`);
-- channel 销售渠道（1 个二级索引）
ALTER TABLE `channel` ADD UNIQUE `uk_channel_code` (`channel_code`);
-- shop 店铺（2 个二级索引）
ALTER TABLE `shop` ADD UNIQUE `uk_shop_code` (`shop_code`);
ALTER TABLE `shop` ADD KEY `idx_shop_channel` (`channel_id`);
-- channel_stock_alloc 渠道库存配额（3 个二级索引）
ALTER TABLE `channel_stock_alloc` ADD UNIQUE `uk_alloc_triple` (`channel_id`, `warehouse_id`, `sku_id`);
ALTER TABLE `channel_stock_alloc` ADD KEY `idx_alloc_wh_sku` (`warehouse_id`, `sku_id`);
ALTER TABLE `channel_stock_alloc` ADD KEY `idx_alloc_sku` (`sku_id`);
-- warehouse 仓库（1 个二级索引）
ALTER TABLE `warehouse` ADD UNIQUE `uk_warehouse_code` (`warehouse_code`);
-- stock 库存台账（2 个二级索引）
ALTER TABLE `stock` ADD UNIQUE `uk_stock_wh_sku` (`warehouse_id`, `sku_id`);
ALTER TABLE `stock` ADD KEY `idx_stock_sku` (`sku_id`);
-- stock_flow 库存流水（7 个二级索引）
ALTER TABLE `stock_flow` ADD UNIQUE `uk_flow_no` (`flow_no`);
ALTER TABLE `stock_flow` ADD KEY `idx_flow_sku_time` (`sku_id`, `occurred_at`);
ALTER TABLE `stock_flow` ADD KEY `idx_flow_wh_sku_time` (`warehouse_id`, `sku_id`, `occurred_at`);
ALTER TABLE `stock_flow` ADD KEY `idx_flow_channel_time` (`channel_id`, `occurred_at`);
ALTER TABLE `stock_flow` ADD KEY `idx_flow_doc` (`doc_no`, `biz_type`);
ALTER TABLE `stock_flow` ADD KEY `idx_flow_operator_time` (`operator_id`, `occurred_at`);
ALTER TABLE `stock_flow` ADD KEY `idx_flow_time` (`occurred_at`);
-- cost_change_log 成本变更记录（3 个二级索引）
ALTER TABLE `cost_change_log` ADD UNIQUE `uk_cost_doc_sku` (`doc_no`, `sku_id`);
ALTER TABLE `cost_change_log` ADD KEY `idx_cost_sku_time` (`sku_id`, `changed_at`);
ALTER TABLE `cost_change_log` ADD KEY `idx_cost_operator` (`operator_id`);
-- supplier 供应商（2 个二级索引）
ALTER TABLE `supplier` ADD UNIQUE `uk_supplier_code` (`supplier_code`);
ALTER TABLE `supplier` ADD UNIQUE `uk_supplier_credit` (`credit_code`);
-- purchase_order 采购订单（6 个二级索引）
ALTER TABLE `purchase_order` ADD UNIQUE `uk_po_no` (`po_no`);
ALTER TABLE `purchase_order` ADD KEY `idx_po_supplier_date` (`supplier_id`, `order_date`);
ALTER TABLE `purchase_order` ADD KEY `idx_po_biz_expect` (`biz_status`, `expect_date`);
ALTER TABLE `purchase_order` ADD KEY `idx_po_audit_created` (`audit_status`, `created_at`);
ALTER TABLE `purchase_order` ADD KEY `idx_po_creator` (`created_by`);
ALTER TABLE `purchase_order` ADD KEY `idx_po_auditor` (`auditor_id`);
-- purchase_order_item 采购订单明细（2 个二级索引）
ALTER TABLE `purchase_order_item` ADD UNIQUE `uk_poi_po_sku` (`po_id`, `sku_id`);
ALTER TABLE `purchase_order_item` ADD KEY `idx_poi_sku` (`sku_id`);
-- inbound_order 采购入库单（7 个二级索引）
ALTER TABLE `inbound_order` ADD UNIQUE `uk_inbound_no` (`inbound_no`);
ALTER TABLE `inbound_order` ADD UNIQUE `uk_inbound_batch` (`po_item_id`, `inbound_batch_no`, `doc_direction`);
ALTER TABLE `inbound_order` ADD KEY `idx_in_po` (`po_id`);
ALTER TABLE `inbound_order` ADD KEY `idx_in_supplier` (`supplier_id`);
ALTER TABLE `inbound_order` ADD KEY `idx_in_wh_time` (`warehouse_id`, `created_at`);
ALTER TABLE `inbound_order` ADD KEY `idx_in_sku_time` (`sku_id`, `created_at`);
ALTER TABLE `inbound_order` ADD KEY `idx_in_auditor` (`auditor_id`);
-- customer 客户档案（2 个二级索引）
ALTER TABLE `customer` ADD UNIQUE `uk_customer_ch_phone` (`channel_id`, `phone`);
ALTER TABLE `customer` ADD KEY `idx_customer_phone` (`phone`);
-- sales_order 销售订单（8 个二级索引）
ALTER TABLE `sales_order` ADD UNIQUE `uk_order_no` (`order_no`);
ALTER TABLE `sales_order` ADD UNIQUE `uk_order_ch_platform` (`channel_id`, `platform_order_no`);
ALTER TABLE `sales_order` ADD KEY `idx_order_ch_time` (`channel_id`, `order_time`);
ALTER TABLE `sales_order` ADD KEY `idx_order_status_time` (`order_status`, `order_time`);
ALTER TABLE `sales_order` ADD KEY `idx_order_created` (`created_at`);
ALTER TABLE `sales_order` ADD KEY `idx_order_customer_time` (`customer_id`, `order_time`);
ALTER TABLE `sales_order` ADD KEY `idx_order_shop` (`shop_id`);
ALTER TABLE `sales_order` ADD KEY `idx_order_auditor` (`auditor_id`);
-- sales_order_item 订单明细（2 个二级索引）
ALTER TABLE `sales_order_item` ADD UNIQUE `uk_soi_order_sku` (`order_id`, `sku_id`);
ALTER TABLE `sales_order_item` ADD KEY `idx_soi_sku` (`sku_id`);
-- outbound_order 销售出库单（7 个二级索引）
ALTER TABLE `outbound_order` ADD UNIQUE `uk_outbound_no` (`outbound_no`);
ALTER TABLE `outbound_order` ADD UNIQUE `uk_out_item_pkg` (`order_item_id`, `package_no`);
ALTER TABLE `outbound_order` ADD KEY `idx_out_order` (`order_id`);
ALTER TABLE `outbound_order` ADD KEY `idx_out_wh_time` (`warehouse_id`, `outbound_time`);
ALTER TABLE `outbound_order` ADD KEY `idx_out_sku` (`sku_id`);
ALTER TABLE `outbound_order` ADD KEY `idx_out_waybill` (`waybill_no`);
ALTER TABLE `outbound_order` ADD KEY `idx_out_auditor` (`auditor_id`);
-- backorder 欠货单（4 个二级索引）
ALTER TABLE `backorder` ADD UNIQUE `uk_backorder_no` (`backorder_no`);
ALTER TABLE `backorder` ADD UNIQUE `uk_back_item_status` (`order_item_id`, `status`);
ALTER TABLE `backorder` ADD KEY `idx_back_order` (`order_id`);
ALTER TABLE `backorder` ADD KEY `idx_back_sku_status` (`sku_id`, `status`);
-- return_order 售后单（5 个二级索引）
ALTER TABLE `return_order` ADD UNIQUE `uk_return_no` (`return_no`);
ALTER TABLE `return_order` ADD KEY `idx_return_order` (`order_id`);
ALTER TABLE `return_order` ADD KEY `idx_return_customer` (`customer_id`);
ALTER TABLE `return_order` ADD KEY `idx_return_status_time` (`status`, `created_at`);
ALTER TABLE `return_order` ADD KEY `idx_return_auditor` (`auditor_id`);
-- return_order_item 售后明细（3 个二级索引）
ALTER TABLE `return_order_item` ADD UNIQUE `uk_roi_return_item` (`return_id`, `order_item_id`);
ALTER TABLE `return_order_item` ADD KEY `idx_roi_order_item` (`order_item_id`);
ALTER TABLE `return_order_item` ADD KEY `idx_roi_sku` (`sku_id`);
-- settlement 渠道结算单（3 个二级索引）
ALTER TABLE `settlement` ADD UNIQUE `uk_settlement_no` (`settlement_no`);
ALTER TABLE `settlement` ADD UNIQUE `uk_settle_ch_period` (`channel_id`, `period_start`, `period_end`);
ALTER TABLE `settlement` ADD KEY `idx_settle_status_period` (`settle_status`, `period_end`);
-- sys_user 系统用户（1 个二级索引）
ALTER TABLE `sys_user` ADD UNIQUE `uk_user_code` (`user_code`);
-- sys_role 角色（1 个二级索引）
ALTER TABLE `sys_role` ADD UNIQUE `uk_role_code` (`role_code`);
-- sys_user_role 用户角色（1 个二级索引）
ALTER TABLE `sys_user_role` ADD KEY `idx_ur_role` (`role_id`);
-- audit_log 审计日志（3 个二级索引）
ALTER TABLE `audit_log` ADD KEY `idx_log_operator_time` (`operator_id`, `occurred_at`);
ALTER TABLE `audit_log` ADD KEY `idx_log_doc` (`biz_doc_no`, `occurred_at`);
ALTER TABLE `audit_log` ADD KEY `idx_log_time` (`occurred_at`);

-- ============ 块 4：50 个外键（46 RESTRICT + 4 CASCADE）============
ALTER TABLE `category` ADD CONSTRAINT `fk_category_parent_id` FOREIGN KEY (`parent_id`) REFERENCES `category` (`category_id`) ON DELETE RESTRICT ON UPDATE RESTRICT;
ALTER TABLE `product_spu` ADD CONSTRAINT `fk_product_spu_category_id` FOREIGN KEY (`category_id`) REFERENCES `category` (`category_id`) ON DELETE RESTRICT ON UPDATE RESTRICT;
ALTER TABLE `product_sku` ADD CONSTRAINT `fk_product_sku_spu_id` FOREIGN KEY (`spu_id`) REFERENCES `product_spu` (`spu_id`) ON DELETE RESTRICT ON UPDATE RESTRICT;
ALTER TABLE `shop` ADD CONSTRAINT `fk_shop_channel_id` FOREIGN KEY (`channel_id`) REFERENCES `channel` (`channel_id`) ON DELETE RESTRICT ON UPDATE RESTRICT;
ALTER TABLE `channel_stock_alloc` ADD CONSTRAINT `fk_channel_stock_alloc_channel_id` FOREIGN KEY (`channel_id`) REFERENCES `channel` (`channel_id`) ON DELETE RESTRICT ON UPDATE RESTRICT;
ALTER TABLE `channel_stock_alloc` ADD CONSTRAINT `fk_channel_stock_alloc_warehouse_id` FOREIGN KEY (`warehouse_id`) REFERENCES `warehouse` (`warehouse_id`) ON DELETE RESTRICT ON UPDATE RESTRICT;
ALTER TABLE `channel_stock_alloc` ADD CONSTRAINT `fk_channel_stock_alloc_sku_id` FOREIGN KEY (`sku_id`) REFERENCES `product_sku` (`sku_id`) ON DELETE RESTRICT ON UPDATE RESTRICT;
ALTER TABLE `stock` ADD CONSTRAINT `fk_stock_warehouse_id` FOREIGN KEY (`warehouse_id`) REFERENCES `warehouse` (`warehouse_id`) ON DELETE RESTRICT ON UPDATE RESTRICT;
ALTER TABLE `stock` ADD CONSTRAINT `fk_stock_sku_id` FOREIGN KEY (`sku_id`) REFERENCES `product_sku` (`sku_id`) ON DELETE RESTRICT ON UPDATE RESTRICT;
ALTER TABLE `stock_flow` ADD CONSTRAINT `fk_stock_flow_warehouse_id` FOREIGN KEY (`warehouse_id`) REFERENCES `warehouse` (`warehouse_id`) ON DELETE RESTRICT ON UPDATE RESTRICT;
ALTER TABLE `stock_flow` ADD CONSTRAINT `fk_stock_flow_sku_id` FOREIGN KEY (`sku_id`) REFERENCES `product_sku` (`sku_id`) ON DELETE RESTRICT ON UPDATE RESTRICT;
ALTER TABLE `stock_flow` ADD CONSTRAINT `fk_stock_flow_channel_id` FOREIGN KEY (`channel_id`) REFERENCES `channel` (`channel_id`) ON DELETE RESTRICT ON UPDATE RESTRICT;
ALTER TABLE `stock_flow` ADD CONSTRAINT `fk_stock_flow_operator_id` FOREIGN KEY (`operator_id`) REFERENCES `sys_user` (`user_id`) ON DELETE RESTRICT ON UPDATE RESTRICT;
ALTER TABLE `cost_change_log` ADD CONSTRAINT `fk_cost_change_log_sku_id` FOREIGN KEY (`sku_id`) REFERENCES `product_sku` (`sku_id`) ON DELETE RESTRICT ON UPDATE RESTRICT;
ALTER TABLE `cost_change_log` ADD CONSTRAINT `fk_cost_change_log_operator_id` FOREIGN KEY (`operator_id`) REFERENCES `sys_user` (`user_id`) ON DELETE RESTRICT ON UPDATE RESTRICT;
ALTER TABLE `purchase_order` ADD CONSTRAINT `fk_purchase_order_supplier_id` FOREIGN KEY (`supplier_id`) REFERENCES `supplier` (`supplier_id`) ON DELETE RESTRICT ON UPDATE RESTRICT;
ALTER TABLE `purchase_order` ADD CONSTRAINT `fk_purchase_order_auditor_id` FOREIGN KEY (`auditor_id`) REFERENCES `sys_user` (`user_id`) ON DELETE RESTRICT ON UPDATE RESTRICT;
ALTER TABLE `purchase_order` ADD CONSTRAINT `fk_purchase_order_created_by` FOREIGN KEY (`created_by`) REFERENCES `sys_user` (`user_id`) ON DELETE RESTRICT ON UPDATE RESTRICT;
ALTER TABLE `purchase_order_item` ADD CONSTRAINT `fk_purchase_order_item_po_id` FOREIGN KEY (`po_id`) REFERENCES `purchase_order` (`po_id`) ON DELETE RESTRICT ON UPDATE RESTRICT;
ALTER TABLE `purchase_order_item` ADD CONSTRAINT `fk_purchase_order_item_sku_id` FOREIGN KEY (`sku_id`) REFERENCES `product_sku` (`sku_id`) ON DELETE RESTRICT ON UPDATE RESTRICT;
ALTER TABLE `inbound_order` ADD CONSTRAINT `fk_inbound_order_po_id` FOREIGN KEY (`po_id`) REFERENCES `purchase_order` (`po_id`) ON DELETE RESTRICT ON UPDATE RESTRICT;
ALTER TABLE `inbound_order` ADD CONSTRAINT `fk_inbound_order_po_item_id` FOREIGN KEY (`po_item_id`) REFERENCES `purchase_order_item` (`po_item_id`) ON DELETE RESTRICT ON UPDATE RESTRICT;
ALTER TABLE `inbound_order` ADD CONSTRAINT `fk_inbound_order_supplier_id` FOREIGN KEY (`supplier_id`) REFERENCES `supplier` (`supplier_id`) ON DELETE RESTRICT ON UPDATE RESTRICT;
ALTER TABLE `inbound_order` ADD CONSTRAINT `fk_inbound_order_warehouse_id` FOREIGN KEY (`warehouse_id`) REFERENCES `warehouse` (`warehouse_id`) ON DELETE RESTRICT ON UPDATE RESTRICT;
ALTER TABLE `inbound_order` ADD CONSTRAINT `fk_inbound_order_sku_id` FOREIGN KEY (`sku_id`) REFERENCES `product_sku` (`sku_id`) ON DELETE RESTRICT ON UPDATE RESTRICT;
ALTER TABLE `inbound_order` ADD CONSTRAINT `fk_inbound_order_auditor_id` FOREIGN KEY (`auditor_id`) REFERENCES `sys_user` (`user_id`) ON DELETE RESTRICT ON UPDATE RESTRICT;
ALTER TABLE `customer` ADD CONSTRAINT `fk_customer_channel_id` FOREIGN KEY (`channel_id`) REFERENCES `channel` (`channel_id`) ON DELETE RESTRICT ON UPDATE RESTRICT;
ALTER TABLE `sales_order` ADD CONSTRAINT `fk_sales_order_channel_id` FOREIGN KEY (`channel_id`) REFERENCES `channel` (`channel_id`) ON DELETE RESTRICT ON UPDATE RESTRICT;
ALTER TABLE `sales_order` ADD CONSTRAINT `fk_sales_order_shop_id` FOREIGN KEY (`shop_id`) REFERENCES `shop` (`shop_id`) ON DELETE RESTRICT ON UPDATE RESTRICT;
ALTER TABLE `sales_order` ADD CONSTRAINT `fk_sales_order_customer_id` FOREIGN KEY (`customer_id`) REFERENCES `customer` (`customer_id`) ON DELETE RESTRICT ON UPDATE RESTRICT;
ALTER TABLE `sales_order` ADD CONSTRAINT `fk_sales_order_auditor_id` FOREIGN KEY (`auditor_id`) REFERENCES `sys_user` (`user_id`) ON DELETE RESTRICT ON UPDATE RESTRICT;
ALTER TABLE `sales_order_item` ADD CONSTRAINT `fk_sales_order_item_order_id` FOREIGN KEY (`order_id`) REFERENCES `sales_order` (`order_id`) ON DELETE CASCADE ON UPDATE RESTRICT;
ALTER TABLE `sales_order_item` ADD CONSTRAINT `fk_sales_order_item_sku_id` FOREIGN KEY (`sku_id`) REFERENCES `product_sku` (`sku_id`) ON DELETE RESTRICT ON UPDATE RESTRICT;
ALTER TABLE `outbound_order` ADD CONSTRAINT `fk_outbound_order_order_id` FOREIGN KEY (`order_id`) REFERENCES `sales_order` (`order_id`) ON DELETE RESTRICT ON UPDATE RESTRICT;
ALTER TABLE `outbound_order` ADD CONSTRAINT `fk_outbound_order_order_item_id` FOREIGN KEY (`order_item_id`) REFERENCES `sales_order_item` (`item_id`) ON DELETE RESTRICT ON UPDATE RESTRICT;
ALTER TABLE `outbound_order` ADD CONSTRAINT `fk_outbound_order_warehouse_id` FOREIGN KEY (`warehouse_id`) REFERENCES `warehouse` (`warehouse_id`) ON DELETE RESTRICT ON UPDATE RESTRICT;
ALTER TABLE `outbound_order` ADD CONSTRAINT `fk_outbound_order_sku_id` FOREIGN KEY (`sku_id`) REFERENCES `product_sku` (`sku_id`) ON DELETE RESTRICT ON UPDATE RESTRICT;
ALTER TABLE `outbound_order` ADD CONSTRAINT `fk_outbound_order_auditor_id` FOREIGN KEY (`auditor_id`) REFERENCES `sys_user` (`user_id`) ON DELETE RESTRICT ON UPDATE RESTRICT;
ALTER TABLE `backorder` ADD CONSTRAINT `fk_backorder_order_id` FOREIGN KEY (`order_id`) REFERENCES `sales_order` (`order_id`) ON DELETE RESTRICT ON UPDATE RESTRICT;
ALTER TABLE `backorder` ADD CONSTRAINT `fk_backorder_order_item_id` FOREIGN KEY (`order_item_id`) REFERENCES `sales_order_item` (`item_id`) ON DELETE RESTRICT ON UPDATE RESTRICT;
ALTER TABLE `backorder` ADD CONSTRAINT `fk_backorder_sku_id` FOREIGN KEY (`sku_id`) REFERENCES `product_sku` (`sku_id`) ON DELETE RESTRICT ON UPDATE RESTRICT;
ALTER TABLE `return_order` ADD CONSTRAINT `fk_return_order_order_id` FOREIGN KEY (`order_id`) REFERENCES `sales_order` (`order_id`) ON DELETE RESTRICT ON UPDATE RESTRICT;
ALTER TABLE `return_order` ADD CONSTRAINT `fk_return_order_customer_id` FOREIGN KEY (`customer_id`) REFERENCES `customer` (`customer_id`) ON DELETE RESTRICT ON UPDATE RESTRICT;
ALTER TABLE `return_order` ADD CONSTRAINT `fk_return_order_auditor_id` FOREIGN KEY (`auditor_id`) REFERENCES `sys_user` (`user_id`) ON DELETE RESTRICT ON UPDATE RESTRICT;
ALTER TABLE `return_order_item` ADD CONSTRAINT `fk_return_order_item_return_id` FOREIGN KEY (`return_id`) REFERENCES `return_order` (`return_id`) ON DELETE CASCADE ON UPDATE RESTRICT;
ALTER TABLE `return_order_item` ADD CONSTRAINT `fk_return_order_item_order_item_id` FOREIGN KEY (`order_item_id`) REFERENCES `sales_order_item` (`item_id`) ON DELETE RESTRICT ON UPDATE RESTRICT;
ALTER TABLE `return_order_item` ADD CONSTRAINT `fk_return_order_item_sku_id` FOREIGN KEY (`sku_id`) REFERENCES `product_sku` (`sku_id`) ON DELETE RESTRICT ON UPDATE RESTRICT;
ALTER TABLE `settlement` ADD CONSTRAINT `fk_settlement_channel_id` FOREIGN KEY (`channel_id`) REFERENCES `channel` (`channel_id`) ON DELETE RESTRICT ON UPDATE RESTRICT;
ALTER TABLE `sys_user_role` ADD CONSTRAINT `fk_sys_user_role_user_id` FOREIGN KEY (`user_id`) REFERENCES `sys_user` (`user_id`) ON DELETE CASCADE ON UPDATE RESTRICT;
ALTER TABLE `sys_user_role` ADD CONSTRAINT `fk_sys_user_role_role_id` FOREIGN KEY (`role_id`) REFERENCES `sys_role` (`role_id`) ON DELETE CASCADE ON UPDATE RESTRICT;
SET SESSION foreign_key_checks = 1;

-- ============ 块 5：触发器 ============
-- 分工：CHECK 管单行，触发器管跨行/跨表/历史不可改。
-- 06 的判定表说清了哪 4 类必须上触发器，这里逐条落地。

DELIMITER $$

-- 5.1 C5 主数据只停用不删除（7 张表）
CREATE TRIGGER `trg_product_spu_no_delete` BEFORE DELETE ON `product_spu`
FOR EACH ROW
BEGIN
  SIGNAL SQLSTATE '45000'
    SET MESSAGE_TEXT = '主数据只停用不删除：请置 is_enabled = 0';
END$$
CREATE TRIGGER `trg_product_sku_no_delete` BEFORE DELETE ON `product_sku`
FOR EACH ROW
BEGIN
  SIGNAL SQLSTATE '45000'
    SET MESSAGE_TEXT = '主数据只停用不删除：请置 is_enabled = 0';
END$$
CREATE TRIGGER `trg_supplier_no_delete` BEFORE DELETE ON `supplier`
FOR EACH ROW
BEGIN
  SIGNAL SQLSTATE '45000'
    SET MESSAGE_TEXT = '主数据只停用不删除：请置 is_enabled = 0';
END$$
CREATE TRIGGER `trg_customer_no_delete` BEFORE DELETE ON `customer`
FOR EACH ROW
BEGIN
  SIGNAL SQLSTATE '45000'
    SET MESSAGE_TEXT = '主数据只停用不删除：请置 is_enabled = 0';
END$$
CREATE TRIGGER `trg_warehouse_no_delete` BEFORE DELETE ON `warehouse`
FOR EACH ROW
BEGIN
  SIGNAL SQLSTATE '45000'
    SET MESSAGE_TEXT = '主数据只停用不删除：请置 is_enabled = 0';
END$$
CREATE TRIGGER `trg_channel_no_delete` BEFORE DELETE ON `channel`
FOR EACH ROW
BEGIN
  SIGNAL SQLSTATE '45000'
    SET MESSAGE_TEXT = '主数据只停用不删除：请置 is_enabled = 0';
END$$
CREATE TRIGGER `trg_shop_no_delete` BEFORE DELETE ON `shop`
FOR EACH ROW
BEGIN
  SIGNAL SQLSTATE '45000'
    SET MESSAGE_TEXT = '主数据只停用不删除：请置 is_enabled = 0';
END$$

-- 5.2 C8 退货数量 ≤ 原订单数量 − 已退数量
-- 为什么要 FOR UPDATE：不加锁，两个并发退货会各自读到旧的和，双双通过校验
CREATE TRIGGER `trg_roi_qty_check` BEFORE INSERT ON `return_order_item`
FOR EACH ROW
BEGIN
  DECLARE v_ordered  INT DEFAULT 0;
  DECLARE v_returned INT DEFAULT 0;

  IF NEW.return_qty <= 0 THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = '退货数量必须大于 0';
  END IF;

  SELECT qty INTO v_ordered
    FROM sales_order_item WHERE item_id = NEW.order_item_id FOR UPDATE;

  SELECT COALESCE(SUM(i.return_qty), 0) INTO v_returned
    FROM return_order_item i
    JOIN return_order r ON r.return_id = i.return_id
   WHERE i.order_item_id = NEW.order_item_id
     AND r.status <> '已拒绝'
     AND r.audit_status <> '已冲销';

  IF v_returned + NEW.return_qty > v_ordered THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = '退货数量超过原订单可退数量';
  END IF;
END$$

-- 5.3 A7/A8 移动加权成本（cost_change_log 是唯一靠触发器算的两列）
-- 公式：新成本 =（原结存金额 + 本次入库金额）/（原数量 + 本次数量）
-- 原数量 = NEW.balance_qty − NEW.qty_in，所以两个派生列都能从入参推出来
CREATE TRIGGER `trg_ccl_cost_calc` BEFORE INSERT ON `cost_change_log`
FOR EACH ROW
BEGIN
  DECLARE v_unit_cost DECIMAL(12,2) DEFAULT 0;
  DECLARE v_old_qty   INT DEFAULT 0;

  SELECT unit_cost INTO v_unit_cost
    FROM inbound_order
   WHERE inbound_no = NEW.doc_no AND sku_id = NEW.sku_id
   LIMIT 1;

  SET v_old_qty = NEW.balance_qty - NEW.qty_in;
  IF v_old_qty < 0 THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = '结存数量不能小于本次入库数量';
  END IF;

  SET NEW.amount_in      = NEW.qty_in * v_unit_cost;                    -- A8
  SET NEW.balance_amount = NEW.cost_before * v_old_qty + NEW.amount_in;
  SET NEW.cost_after     = IF(NEW.balance_qty = 0, NEW.cost_before,     -- A7
                              ROUND(NEW.balance_amount / NEW.balance_qty, 2));
END$$

-- 5.3b 成本记录落库后同步主数据当前成本：avg_cost 的「唯一写入者」就是这个触发器，
--       所以 product_sku.avg_cost 永远不会与 cost_change_log 的最后一笔对不上
CREATE TRIGGER `trg_ccl_sync_avg_cost` AFTER INSERT ON `cost_change_log`
FOR EACH ROW
BEGIN
  UPDATE product_sku SET avg_cost = NEW.cost_after WHERE sku_id = NEW.sku_id;
END$$

-- 5.4 append-only：流水、成本记录、审计日志禁止改（只能冲销后重开）
-- 这三张表的 updated_at 只为满足"每表有更新时间"，业务上永不更新

CREATE TRIGGER `trg_stock_flow_no_update` BEFORE UPDATE ON `stock_flow`
FOR EACH ROW
BEGIN
  SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = '库存流水不可修改：错账请冲销原单并重开';
END$$
CREATE TRIGGER `trg_cost_change_log_no_update` BEFORE UPDATE ON `cost_change_log`
FOR EACH ROW
BEGIN
  SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = '成本变更记录不可修改：请追加新的成本记录';
END$$
CREATE TRIGGER `trg_audit_log_no_update` BEFORE UPDATE ON `audit_log`
FOR EACH ROW
BEGIN
  SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = '审计日志不可修改：日志被改等于没有日志';
END$$

-- 5.5 快照锁：价格、成本、名称快照是历史事实，改了就不可审计
CREATE TRIGGER `trg_sales_order_item_snapshot_lock` BEFORE UPDATE ON `sales_order_item`
FOR EACH ROW
BEGIN
  IF NEW.`unit_price` <> OLD.`unit_price` OR NEW.`cost_snapshot` <> OLD.`cost_snapshot` OR NEW.`sku_code_snapshot` <> OLD.`sku_code_snapshot` OR NEW.`sku_name_snapshot` <> OLD.`sku_name_snapshot` THEN
    SIGNAL SQLSTATE '45000'
      SET MESSAGE_TEXT = '快照列为历史事实，不允许修改（请冲销原单重新开单）';
  END IF;
END$$
CREATE TRIGGER `trg_purchase_order_snapshot_lock` BEFORE UPDATE ON `purchase_order`
FOR EACH ROW
BEGIN
  IF NEW.`supplier_name_snapshot` <> OLD.`supplier_name_snapshot` THEN
    SIGNAL SQLSTATE '45000'
      SET MESSAGE_TEXT = '快照列为历史事实，不允许修改（请冲销原单重新开单）';
  END IF;
END$$
CREATE TRIGGER `trg_inbound_order_snapshot_lock` BEFORE UPDATE ON `inbound_order`
FOR EACH ROW
BEGIN
  IF NEW.`supplier_name_snapshot` <> OLD.`supplier_name_snapshot` THEN
    SIGNAL SQLSTATE '45000'
      SET MESSAGE_TEXT = '快照列为历史事实，不允许修改（请冲销原单重新开单）';
  END IF;
END$$

-- 5.6 账期封账后金额冻结（A6 + C4–C7 的守门人）
CREATE TRIGGER `trg_settlement_frozen` BEFORE UPDATE ON `settlement`
FOR EACH ROW
BEGIN
  IF OLD.settle_status = '已封账'
     AND (NEW.settle_amount      <> OLD.settle_amount
       OR NEW.commission_amount  <> OLD.commission_amount
       OR NEW.refund_amount      <> OLD.refund_amount
       OR NEW.actual_amount      <> OLD.actual_amount
       OR NEW.order_count        <> OLD.order_count) THEN
    SIGNAL SQLSTATE '45000'
      SET MESSAGE_TEXT = '账期已封账，结算金额不可变更（差异请开红冲结算单）';
  END IF;
END$$

-- 5.7 B 类冗余列的等值校验：防止手工造数造出「出库单的订单 ≠ 明细的订单」
CREATE TRIGGER `trg_outbound_order_order_equal` BEFORE INSERT ON `outbound_order`
FOR EACH ROW
BEGIN
  IF (SELECT `order_id` FROM `sales_order_item` WHERE `item_id` = NEW.`order_item_id`) <> NEW.`order_id`  OR  (SELECT `sku_id` FROM `sales_order_item` WHERE `item_id` = NEW.`order_item_id`) <> NEW.`sku_id` THEN
    SIGNAL SQLSTATE '45000'
      SET MESSAGE_TEXT = '冗余外键与明细不一致：order_item_id 指向的 order_id/sku_id 不符';
  END IF;
END$$
CREATE TRIGGER `trg_inbound_order_po_equal` BEFORE INSERT ON `inbound_order`
FOR EACH ROW
BEGIN
  IF (SELECT `sku_id` FROM `purchase_order_item` WHERE `po_item_id` = NEW.`po_item_id`) <> NEW.`sku_id` THEN
    SIGNAL SQLSTATE '45000'
      SET MESSAGE_TEXT = '冗余外键与明细不一致：po_item_id 指向的 sku_id 不符';
  END IF;
END$$
CREATE TRIGGER `trg_backorder_order_equal` BEFORE INSERT ON `backorder`
FOR EACH ROW
BEGIN
  IF (SELECT `order_id` FROM `sales_order_item` WHERE `item_id` = NEW.`order_item_id`) <> NEW.`order_id`  OR  (SELECT `sku_id` FROM `sales_order_item` WHERE `item_id` = NEW.`order_item_id`) <> NEW.`sku_id` THEN
    SIGNAL SQLSTATE '45000'
      SET MESSAGE_TEXT = '冗余外键与明细不一致：order_item_id 指向的 order_id/sku_id 不符';
  END IF;
END$$
CREATE TRIGGER `trg_return_order_item_order_equal` BEFORE INSERT ON `return_order_item`
FOR EACH ROW
BEGIN
  IF (SELECT `sku_id` FROM `sales_order_item` WHERE `item_id` = NEW.`order_item_id`) <> NEW.`sku_id` THEN
    SIGNAL SQLSTATE '45000'
      SET MESSAGE_TEXT = '冗余外键与明细不一致：order_item_id 指向的 sku_id 不符';
  END IF;
END$$

DELIMITER ;

-- ============ 块 6：视图与角色授权 ============
-- 四个视图是"访问层脱敏"的落地；基表不对业务角色开放。
-- 视图一律 SQL SECURITY DEFINER（默认）：以定义者权限读基表，
-- 角色只需视图的 SELECT，不需要基表权限——若写成 INVOKER，脱敏立刻破功。

CREATE OR REPLACE VIEW `v_order_masked` AS
SELECT s.order_id,
       s.order_no,
       s.channel_id,
       c.channel_name,
       s.shop_id,
       s.order_status,
       s.audit_status,
       CONCAT(LEFT(s.buyer_nick, 1), '***')                                   AS buyer_nick,
       CONCAT(LEFT(s.buyer_phone, 3), '****', RIGHT(s.buyer_phone, 4))         AS buyer_phone,
       CONCAT(LEFT(s.receiver_name, 1), '**')                                 AS receiver_name,
       CONCAT(LEFT(s.receiver_phone, 3), '****', RIGHT(s.receiver_phone, 4))    AS receiver_phone,
       CONCAT(LEFT(s.receiver_address, 6), '****')                            AS receiver_address,
       s.total_amount, s.freight_amount, s.discount_amount, s.pay_amount,
       s.order_time, s.pay_time
  FROM sales_order s
  JOIN channel c ON c.channel_id = s.channel_id;

CREATE OR REPLACE VIEW `v_order_shipping` AS
SELECT order_id, order_no, order_status,
       receiver_name, receiver_phone, receiver_address,
       freight_amount, order_time
  FROM sales_order
 WHERE order_status <> '待付款';

CREATE OR REPLACE VIEW `v_order_finance` AS
SELECT order_id, order_no, channel_id, shop_id, order_status,
       total_amount, freight_amount, discount_amount, commission_amount,
       pay_amount, order_time, pay_time, audit_status
  FROM sales_order;

CREATE OR REPLACE VIEW `v_customer_masked` AS
SELECT customer_id, channel_id,
       buyer_nick,
       CONCAT(LEFT(phone, 3), '****', RIGHT(phone, 4))  AS phone,
       CONCAT(LEFT(default_address, 6), '****')        AS default_address,
       order_count, last_order_at
  FROM customer;

-- 5 个角色：MySQL 8.0 起支持角色，角色是「权限的容器」，不是用户
DROP ROLE IF EXISTS r_ops, r_cs, r_wh, r_buy, r_fin;
CREATE ROLE r_ops, r_cs, r_wh, r_buy, r_fin;

GRANT SELECT ON ecommerce_db.v_order_masked    TO r_ops, r_cs, r_fin;
GRANT SELECT ON ecommerce_db.v_order_shipping  TO r_wh;
GRANT SELECT ON ecommerce_db.v_order_finance   TO r_fin;
GRANT SELECT ON ecommerce_db.v_customer_masked TO r_ops, r_cs;

GRANT SELECT, UPDATE ON ecommerce_db.stock      TO r_wh;
GRANT INSERT         ON ecommerce_db.stock_flow TO r_wh;
GRANT SELECT         ON ecommerce_db.stock      TO r_ops, r_cs, r_buy, r_fin;
GRANT SELECT         ON ecommerce_db.stock_flow TO r_ops, r_cs, r_wh, r_buy, r_fin;

-- 仓管与采购的作业面（按 07 的授权矩阵，其余基表一律不授）
GRANT SELECT, INSERT, UPDATE ON ecommerce_db.outbound_order TO r_wh;
GRANT SELECT, INSERT, UPDATE ON ecommerce_db.inbound_order  TO r_wh;
GRANT SELECT, INSERT, UPDATE ON ecommerce_db.purchase_order       TO r_buy;
GRANT SELECT, INSERT, UPDATE ON ecommerce_db.purchase_order_item  TO r_buy;
GRANT SELECT, INSERT, UPDATE ON ecommerce_db.supplier             TO r_buy;
GRANT SELECT, INSERT, UPDATE ON ecommerce_db.settlement           TO r_fin;
GRANT SELECT                 ON ecommerce_db.sales_order          TO r_fin;

-- ============ 块 7：基础数据 =============
-- 7.1 销售渠道（4 个，对应任务书的四个渠道）
INSERT INTO channel (channel_code, channel_name, platform_type, commission_rate, settle_cycle_days) VALUES
('TM', '天猫',     '货架电商', 0.0500, 15),
('JD', '京东',     '货架电商', 0.0450, 15),
('DY', '抖音小店', '内容电商', 0.0600, 7),
('WX', '微信私域', '私域商城', 0.0060, 30);

-- 7.2 店铺（每渠道 1–2 个）
INSERT INTO shop (channel_id, shop_code, shop_name, shop_type, is_authorized) VALUES
(1, 'TM_FLAGSHIP', '天猫旗舰店',   '旗舰店', 1),
(1, 'TM_FRANCHISE','天猫专营店',   '专营店', 1),
(2, 'JD_FLAGSHIP', '京东自营旗舰店','旗舰店', 1),
(3, 'DY_FLAGSHIP', '抖音旗舰店',   '旗舰店', 1),
(4, 'WX_PRIVATE',  '微信私域小店', '私域',   1);

-- 7.3 仓库（4 个，含次品仓与售后仓）
INSERT INTO warehouse (warehouse_code, warehouse_name, warehouse_type, address, manager_name) VALUES
('WH01', '武汉中心仓',   '主仓',   '湖北省武汉市江夏区金口大道 1 号', '王建国'),
('WH02', '广州前置仓',   '主仓',   '广东省广州市白云区太和镇物流园 A3', '陈立'),
('WH03', '武汉售后仓',   '售后仓', '湖北省武汉市江夏区金口大道 2 号', '刘敏'),
('WH04', '武汉次品仓',   '次品仓', '湖北省武汉市江夏区金口大道 3 号', '刘敏');

-- 7.4 角色（5 个，与 07 的授权矩阵一一对应）
INSERT INTO sys_role (role_code, role_name, data_scope, menu_perms) VALUES
('r_ops', '运营', '全部',   JSON_OBJECT('order', 'r', '商品', 'rw', '库存', 'r')),
('r_cs',  '客服', '本人',   JSON_OBJECT('order', 'r', '客户', 'r', '售后', 'rw')),
('r_wh',  '仓管', '本仓',   JSON_OBJECT('出库', 'rw', '入库', 'rw', '库存', 'rw')),
('r_buy', '采购', '本部门', JSON_OBJECT('采购', 'rw', '供应商', 'rw', '库存', 'r')),
('r_fin', '财务', '全部',   JSON_OBJECT('结算', 'rw', '订单', 'r', '报表', 'rw'));

-- 7.5 系统用户（5 个，密码为占位哈希；教学库不存明文）
INSERT INTO sys_user (user_code, user_name, password_hash, phone, dept_name) VALUES
('zhangsan', '张三', '$2b$12$PLACEHOLDERHASH000000000000000000000000000000000000', '13800000001', '运营部'),
('lisi',     '李四', '$2b$12$PLACEHOLDERHASH000000000000000000000000000000000000', '13800000002', '仓储部'),
('wangwu',   '王五', '$2b$12$PLACEHOLDERHASH000000000000000000000000000000000000', '13800000003', '采购部'),
('zhaoliu',  '赵六', '$2b$12$PLACEHOLDERHASH000000000000000000000000000000000000', '13800000004', '财务部'),
('sunqi',    '孙七', '$2b$12$PLACEHOLDERHASH000000000000000000000000000000000000', '13800000005', '客服部');

-- 7.6 用户角色（一人一角色，与 7.5 的部门一一对应）
INSERT INTO sys_user_role (user_id, role_id, granted_at) VALUES
(1, 1, NOW() - INTERVAL 60 DAY),
(2, 3, NOW() - INTERVAL 60 DAY),
(3, 4, NOW() - INTERVAL 60 DAY),
(4, 5, NOW() - INTERVAL 60 DAY),
(5, 2, NOW() - INTERVAL 60 DAY);

-- 7.7 商品类目（三级：1 个一级 + 4 个二级）
INSERT INTO category (parent_id, category_name, level_no, sort_no) VALUES
(NULL, '服饰鞋包', 1, 10),
(1, '男装', 2, 10),
(1, '女装', 2, 20),
(1, '鞋靴', 2, 30),
(1, '箱包', 2, 40);

-- 自检：块 7 之后这几张表的行数应等于注释里的数
-- SELECT 'channel', COUNT(*) FROM channel UNION ALL
-- SELECT 'warehouse', COUNT(*) FROM warehouse UNION ALL
-- SELECT 'sys_role', COUNT(*) FROM sys_role;
