-- =====================================================================
-- Multi-Channel E-Commerce Profitability & Fee Warehouse
-- SQL Server (T-SQL) schema: staging layer + star schema (dw)
-- Run in SSMS: New Query -> paste all -> Execute (F5).
-- Safe to re-run: it drops and recreates the objects.
-- =====================================================================

IF DB_ID('profit_dw') IS NULL CREATE DATABASE profit_dw;
GO
USE profit_dw;
GO

-- ---------------------------------------------------------------------
-- 0. Clean re-run (drop in dependency order)
-- ---------------------------------------------------------------------
DROP VIEW  IF EXISTS dw.vw_order_line_profit;
DROP TABLE IF EXISTS dw.fact_ad_spend;
DROP TABLE IF EXISTS dw.fact_refunds;
DROP TABLE IF EXISTS dw.fact_fees;
DROP TABLE IF EXISTS dw.fact_sales;
DROP TABLE IF EXISTS dw.etl_log;
DROP TABLE IF EXISTS dw.dim_campaign;
DROP TABLE IF EXISTS dw.dim_order_status;
DROP TABLE IF EXISTS dw.dim_fee_type;
DROP TABLE IF EXISTS dw.dim_customer;
DROP TABLE IF EXISTS dw.dim_product;
DROP TABLE IF EXISTS dw.dim_channel;
DROP TABLE IF EXISTS dw.dim_date;
DROP TABLE IF EXISTS stg.orders;
DROP TABLE IF EXISTS stg.products;
DROP TABLE IF EXISTS stg.fees;
DROP TABLE IF EXISTS stg.refunds;
DROP TABLE IF EXISTS stg.ads;
GO

IF SCHEMA_ID('stg') IS NULL EXEC('CREATE SCHEMA stg');
IF SCHEMA_ID('dw')  IS NULL EXEC('CREATE SCHEMA dw');
GO

-- =====================================================================
-- 1. STAGING (raw landing zone: loose text types, no constraints)
-- =====================================================================
CREATE TABLE stg.orders (
    order_id         VARCHAR(100),
    order_item_id    VARCHAR(100),
    channel          VARCHAR(100),
    order_date       VARCHAR(100),
    customer_id      VARCHAR(100),
    customer_city    VARCHAR(200),
    customer_state   VARCHAR(100),
    sku              VARCHAR(100),
    quantity         VARCHAR(100),
    unit_price       VARCHAR(100),
    discount         VARCHAR(100),
    shipping_charged VARCHAR(100),
    order_status     VARCHAR(100),
    loaded_at        DATETIME2 DEFAULT SYSDATETIME()
);

CREATE TABLE stg.products (
    sku            VARCHAR(100),
    product_name   VARCHAR(300),
    category       VARCHAR(200),
    unit_cost      VARCHAR(100),
    effective_date VARCHAR(100),
    loaded_at      DATETIME2 DEFAULT SYSDATETIME()
);

CREATE TABLE stg.fees (
    order_id      VARCHAR(100),
    order_item_id VARCHAR(100),
    channel       VARCHAR(100),
    fee_type      VARCHAR(100),
    amount        VARCHAR(100),
    loaded_at     DATETIME2 DEFAULT SYSDATETIME()
);

CREATE TABLE stg.refunds (
    order_id      VARCHAR(100),
    order_item_id VARCHAR(100),
    channel       VARCHAR(100),
    refund_amount VARCHAR(100),
    refund_reason VARCHAR(200),
    refund_date   VARCHAR(100),
    loaded_at     DATETIME2 DEFAULT SYSDATETIME()
);

CREATE TABLE stg.ads (
    ad_date       VARCHAR(100),
    channel       VARCHAR(100),
    campaign_name VARCHAR(200),
    spend         VARCHAR(100),
    clicks        VARCHAR(100),
    impressions   VARCHAR(100),
    ad_sales      VARCHAR(100),
    loaded_at     DATETIME2 DEFAULT SYSDATETIME()
);
GO

-- =====================================================================
-- 2. DIMENSIONS
-- =====================================================================

CREATE TABLE dw.dim_date (
    date_key      INT          NOT NULL PRIMARY KEY,   -- YYYYMMDD
    full_date     DATE         NOT NULL UNIQUE,
    day_of_month  TINYINT      NOT NULL,
    day_name      VARCHAR(10)  NOT NULL,
    week_of_year  TINYINT      NOT NULL,
    month_num     TINYINT      NOT NULL,
    month_name    VARCHAR(10)  NOT NULL,
    quarter_num   TINYINT      NOT NULL,
    year_num      SMALLINT     NOT NULL,
    is_weekend    BIT          NOT NULL
);

CREATE TABLE dw.dim_channel (
    channel_key      INT IDENTITY(1,1) PRIMARY KEY,
    channel_code     VARCHAR(20) NOT NULL UNIQUE,
    channel_name     VARCHAR(50) NOT NULL,
    channel_type     VARCHAR(30) NOT NULL,        -- Marketplace / Social commerce
    fulfilment_model VARCHAR(30)
);

-- Product dimension, SCD Type 2 (tracks unit_cost changes)
CREATE TABLE dw.dim_product (
    product_key  INT IDENTITY(1,1) PRIMARY KEY,   -- surrogate key
    sku          VARCHAR(50)   NOT NULL,          -- business key
    product_name VARCHAR(200),
    category     VARCHAR(100),
    unit_cost    DECIMAL(12,2) NOT NULL,
    valid_from   DATE          NOT NULL,
    valid_to     DATE          NOT NULL DEFAULT '9999-12-31',
    is_current   BIT           NOT NULL DEFAULT 1
);
CREATE INDEX idx_dim_product_sku ON dw.dim_product (sku, is_current);

-- Customer dimension (SCD Type 1: overwrite)
CREATE TABLE dw.dim_customer (
    customer_key INT IDENTITY(1,1) PRIMARY KEY,
    customer_id  VARCHAR(50) NOT NULL UNIQUE,
    city         VARCHAR(100),
    state        VARCHAR(50),
    country      VARCHAR(50) DEFAULT 'Brazil'
);

CREATE TABLE dw.dim_fee_type (
    fee_type_key  INT IDENTITY(1,1) PRIMARY KEY,
    fee_type_code VARCHAR(40)  NOT NULL UNIQUE,
    fee_type_name VARCHAR(100) NOT NULL,
    fee_category  VARCHAR(40)  NOT NULL           -- Commission / Fulfilment / Payment / Listing
);

CREATE TABLE dw.dim_campaign (
    campaign_key  INT IDENTITY(1,1) PRIMARY KEY,
    channel_key   INT NOT NULL REFERENCES dw.dim_channel(channel_key),
    campaign_name VARCHAR(150) NOT NULL,
    campaign_type VARCHAR(40),
    CONSTRAINT uq_campaign UNIQUE (channel_key, campaign_name)
);

CREATE TABLE dw.dim_order_status (
    order_status_key INT IDENTITY(1,1) PRIMARY KEY,
    order_status     VARCHAR(30) NOT NULL UNIQUE,
    is_completed     BIT NOT NULL
);
GO

-- =====================================================================
-- 3. FACT TABLES
-- =====================================================================

-- Grain: one row per order line
CREATE TABLE dw.fact_sales (
    sales_key        BIGINT IDENTITY(1,1) PRIMARY KEY,
    order_id         VARCHAR(50) NOT NULL,        -- degenerate dimension
    order_item_id    VARCHAR(50) NOT NULL,        -- degenerate dimension
    date_key         INT NOT NULL REFERENCES dw.dim_date(date_key),
    channel_key      INT NOT NULL REFERENCES dw.dim_channel(channel_key),
    product_key      INT NOT NULL REFERENCES dw.dim_product(product_key),
    customer_key     INT NOT NULL REFERENCES dw.dim_customer(customer_key),
    order_status_key INT NOT NULL REFERENCES dw.dim_order_status(order_status_key),
    quantity         INT NOT NULL CHECK (quantity > 0),
    gross_revenue    DECIMAL(14,2) NOT NULL,      -- qty * unit_price
    discount_amount  DECIMAL(14,2) NOT NULL DEFAULT 0,
    shipping_charged DECIMAL(14,2) NOT NULL DEFAULT 0,
    cogs_amount      DECIMAL(14,2) NOT NULL,      -- qty * unit_cost at order date
    CONSTRAINT uq_fact_sales UNIQUE (order_id, order_item_id, channel_key)
);
CREATE INDEX idx_fs_date     ON dw.fact_sales (date_key);
CREATE INDEX idx_fs_channel  ON dw.fact_sales (channel_key);
CREATE INDEX idx_fs_product  ON dw.fact_sales (product_key);
CREATE INDEX idx_fs_customer ON dw.fact_sales (customer_key);

-- Grain: one row per fee per order line
CREATE TABLE dw.fact_fees (
    fee_key      BIGINT IDENTITY(1,1) PRIMARY KEY,
    sales_key    BIGINT NOT NULL REFERENCES dw.fact_sales(sales_key),
    date_key     INT NOT NULL REFERENCES dw.dim_date(date_key),
    channel_key  INT NOT NULL REFERENCES dw.dim_channel(channel_key),
    fee_type_key INT NOT NULL REFERENCES dw.dim_fee_type(fee_type_key),
    fee_amount   DECIMAL(14,2) NOT NULL
);
CREATE INDEX idx_ff_sales   ON dw.fact_fees (sales_key);
CREATE INDEX idx_ff_channel ON dw.fact_fees (channel_key, fee_type_key);

-- Grain: one row per refund on an order line
CREATE TABLE dw.fact_refunds (
    refund_key    BIGINT IDENTITY(1,1) PRIMARY KEY,
    sales_key     BIGINT NOT NULL REFERENCES dw.fact_sales(sales_key),
    date_key      INT NOT NULL REFERENCES dw.dim_date(date_key),
    channel_key   INT NOT NULL REFERENCES dw.dim_channel(channel_key),
    refund_reason VARCHAR(100),
    refund_amount DECIMAL(14,2) NOT NULL
);
CREATE INDEX idx_fr_sales ON dw.fact_refunds (sales_key);

-- Grain: one row per campaign per day
CREATE TABLE dw.fact_ad_spend (
    ad_key       BIGINT IDENTITY(1,1) PRIMARY KEY,
    date_key     INT NOT NULL REFERENCES dw.dim_date(date_key),
    channel_key  INT NOT NULL REFERENCES dw.dim_channel(channel_key),
    campaign_key INT NOT NULL REFERENCES dw.dim_campaign(campaign_key),
    spend        DECIMAL(14,2) NOT NULL,
    clicks       INT NOT NULL DEFAULT 0,
    impressions  INT NOT NULL DEFAULT 0,
    ad_sales     DECIMAL(14,2) NOT NULL DEFAULT 0,
    CONSTRAINT uq_fact_ads UNIQUE (date_key, campaign_key)
);
CREATE INDEX idx_fa_channel ON dw.fact_ad_spend (channel_key, date_key);

-- =====================================================================
-- 4. ETL AUDIT LOG
-- =====================================================================
CREATE TABLE dw.etl_log (
    log_id        INT IDENTITY(1,1) PRIMARY KEY,
    run_ts        DATETIME2 NOT NULL DEFAULT SYSDATETIME(),
    step_name     VARCHAR(100) NOT NULL,
    rows_read     INT,
    rows_loaded   INT,
    rows_rejected INT,
    notes         VARCHAR(500)
);
GO

-- =====================================================================
-- 5. SEED DATA
-- =====================================================================
INSERT INTO dw.dim_channel (channel_code, channel_name, channel_type, fulfilment_model) VALUES
 ('AMZ', 'Amazon',      'Marketplace',     'FBA'),
 ('EBY', 'eBay',        'Marketplace',     'Self-fulfilled'),
 ('ETY', 'Etsy',        'Marketplace',     'Self-fulfilled'),
 ('WMT', 'Walmart',     'Marketplace',     'WFS'),
 ('TTS', 'TikTok Shop', 'Social commerce', 'Self-fulfilled');

INSERT INTO dw.dim_fee_type (fee_type_code, fee_type_name, fee_category) VALUES
 ('REFERRAL',     'Referral / Commission Fee', 'Commission'),
 ('FULFILMENT',   'Fulfilment Fee',            'Fulfilment'),
 ('PAYMENT',      'Payment Processing Fee',    'Payment'),
 ('LISTING',      'Listing Fee',               'Listing'),
 ('PER_ORDER',    'Per-Order Fixed Fee',       'Commission'),
 ('SHIPPING_LBL', 'Shipping Label Cost',       'Fulfilment');

INSERT INTO dw.dim_order_status (order_status, is_completed) VALUES
 ('delivered', 1), ('shipped', 0), ('canceled', 0),
 ('processing', 0), ('unavailable', 0);

-- Date dimension: 2016-01-01 to 2018-12-31 (covers Olist data)
WITH dates AS (
    SELECT CAST('2016-01-01' AS DATE) AS d
    UNION ALL
    SELECT DATEADD(DAY, 1, d) FROM dates WHERE d < '2018-12-31'
)
INSERT INTO dw.dim_date
    (date_key, full_date, day_of_month, day_name, week_of_year,
     month_num, month_name, quarter_num, year_num, is_weekend)
SELECT
    YEAR(d) * 10000 + MONTH(d) * 100 + DAY(d),
    d,
    DAY(d),
    DATENAME(WEEKDAY, d),
    DATEPART(ISO_WEEK, d),
    MONTH(d),
    DATENAME(MONTH, d),
    DATEPART(QUARTER, d),
    YEAR(d),
    CASE WHEN ((DATEPART(WEEKDAY, d) + @@DATEFIRST - 2) % 7) + 1 IN (6, 7)
         THEN 1 ELSE 0 END
FROM dates
OPTION (MAXRECURSION 0);
GO

-- =====================================================================
-- 6. REPORTING VIEW: net profit per order line (before ad spend)
-- =====================================================================
CREATE VIEW dw.vw_order_line_profit AS
SELECT
    s.sales_key,
    s.order_id,
    s.date_key,
    s.channel_key,
    s.product_key,
    s.gross_revenue,
    s.discount_amount,
    s.shipping_charged,
    s.cogs_amount,
    COALESCE(f.total_fees, 0)    AS total_fees,
    COALESCE(r.total_refunds, 0) AS total_refunds,
    (s.gross_revenue - s.discount_amount + s.shipping_charged
        - s.cogs_amount - COALESCE(f.total_fees, 0)
        - COALESCE(r.total_refunds, 0)) AS net_profit_before_ads
FROM dw.fact_sales s
LEFT JOIN (SELECT sales_key, SUM(fee_amount) AS total_fees
           FROM dw.fact_fees GROUP BY sales_key) f ON f.sales_key = s.sales_key
LEFT JOIN (SELECT sales_key, SUM(refund_amount) AS total_refunds
           FROM dw.fact_refunds GROUP BY sales_key) r ON r.sales_key = s.sales_key;
GO
