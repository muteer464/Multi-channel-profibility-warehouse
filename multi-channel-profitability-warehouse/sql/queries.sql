-- =====================================================================
-- Multi-Channel E-Commerce Profitability & Fee Warehouse
-- Analysis queries (SQL Server / T-SQL)
-- Run ONE query at a time in SSMS: highlight it, press F5.
-- Currency: BRL.  Net profit = revenue after discounts + shipping charged
--   - COGS - marketplace fees - refunds - ad spend.
-- Ad spend exists per channel/day, so it is NOT allocated to products:
--   product and category queries show profit BEFORE ads.
-- =====================================================================
USE profit_dw;
GO

-- ---------------------------------------------------------------------
-- Q0. ETL validation: warehouse totals must match staging totals
-- ---------------------------------------------------------------------
SELECT 'fees: staging vs warehouse' AS check_name,
       (SELECT SUM(TRY_CAST(amount AS DECIMAL(14,2))) FROM stg.fees)    AS staging_total,
       (SELECT SUM(fee_amount) FROM dw.fact_fees)                       AS warehouse_total;

SELECT 'refunds: staging vs warehouse' AS check_name,
       (SELECT SUM(TRY_CAST(refund_amount AS DECIMAL(14,2))) FROM stg.refunds) AS staging_total,
       (SELECT SUM(refund_amount) FROM dw.fact_refunds)                 AS warehouse_total;

SELECT 'ad spend: staging vs warehouse' AS check_name,
       (SELECT SUM(TRY_CAST(spend AS DECIMAL(14,2))) FROM stg.ads)      AS staging_total,
       (SELECT SUM(spend) FROM dw.fact_ad_spend)                        AS warehouse_total;

SELECT step_name, rows_read, rows_loaded, rows_rejected, notes
FROM dw.etl_log ORDER BY log_id;

-- ---------------------------------------------------------------------
-- Q1. Which channel is really the most profitable? (profit waterfall)
-- ---------------------------------------------------------------------
WITH s AS (
    SELECT channel_key,
           SUM(gross_revenue)          AS gross_revenue,
           SUM(discount_amount)        AS discounts,
           SUM(shipping_charged)       AS shipping,
           SUM(cogs_amount)            AS cogs,
           SUM(total_fees)             AS fees,
           SUM(total_refunds)          AS refunds,
           SUM(net_profit_before_ads)  AS profit_before_ads
    FROM dw.vw_order_line_profit
    GROUP BY channel_key
), a AS (
    SELECT channel_key, SUM(spend) AS ad_spend
    FROM dw.fact_ad_spend GROUP BY channel_key
)
SELECT ch.channel_name,
       CAST(s.gross_revenue AS DECIMAL(14,0))  AS gross_revenue,
       CAST(s.discounts AS DECIMAL(14,0))      AS discounts,
       CAST(s.cogs AS DECIMAL(14,0))           AS cogs,
       CAST(s.fees AS DECIMAL(14,0))           AS fees,
       CAST(s.refunds AS DECIMAL(14,0))        AS refunds,
       CAST(a.ad_spend AS DECIMAL(14,0))       AS ad_spend,
       CAST(s.profit_before_ads - a.ad_spend AS DECIMAL(14,0)) AS net_profit,
       CAST(100.0 * (s.profit_before_ads - a.ad_spend)
            / NULLIF(s.gross_revenue - s.discounts, 0) AS DECIMAL(5,1)) AS net_margin_pct
FROM s
JOIN a  ON a.channel_key  = s.channel_key
JOIN dw.dim_channel ch ON ch.channel_key = s.channel_key
ORDER BY net_profit DESC;

-- ---------------------------------------------------------------------
-- Q2. Which fees eat the most profit on each channel?
-- ---------------------------------------------------------------------
SELECT ch.channel_name, ft.fee_category, ft.fee_type_name,
       CAST(SUM(f.fee_amount) AS DECIMAL(14,0)) AS total_fees,
       CAST(100.0 * SUM(f.fee_amount) / NULLIF(rev.net_rev, 0) AS DECIMAL(5,2)) AS pct_of_net_revenue
FROM dw.fact_fees f
JOIN dw.dim_channel  ch ON ch.channel_key  = f.channel_key
JOIN dw.dim_fee_type ft ON ft.fee_type_key = f.fee_type_key
JOIN (SELECT channel_key, SUM(gross_revenue - discount_amount) AS net_rev
      FROM dw.fact_sales GROUP BY channel_key) rev
  ON rev.channel_key = f.channel_key
GROUP BY ch.channel_name, ft.fee_category, ft.fee_type_name, rev.net_rev
ORDER BY ch.channel_name, total_fees DESC;

-- ---------------------------------------------------------------------
-- Q3. Monthly net profit by channel (after ads)
-- ---------------------------------------------------------------------
WITH p AS (
    SELECT d.year_num, d.month_num, v.channel_key,
           SUM(v.net_profit_before_ads) AS profit_before_ads
    FROM dw.vw_order_line_profit v
    JOIN dw.dim_date d ON d.date_key = v.date_key
    GROUP BY d.year_num, d.month_num, v.channel_key
), a AS (
    SELECT d.year_num, d.month_num, x.channel_key, SUM(x.spend) AS ad_spend
    FROM dw.fact_ad_spend x
    JOIN dw.dim_date d ON d.date_key = x.date_key
    GROUP BY d.year_num, d.month_num, x.channel_key
)
SELECT p.year_num, p.month_num, ch.channel_name,
       CAST(p.profit_before_ads AS DECIMAL(14,0)) AS profit_before_ads,
       CAST(ISNULL(a.ad_spend, 0) AS DECIMAL(14,0)) AS ad_spend,
       CAST(p.profit_before_ads - ISNULL(a.ad_spend, 0) AS DECIMAL(14,0)) AS net_profit
FROM p
LEFT JOIN a ON a.year_num = p.year_num AND a.month_num = p.month_num
           AND a.channel_key = p.channel_key
JOIN dw.dim_channel ch ON ch.channel_key = p.channel_key
ORDER BY p.year_num, p.month_num, ch.channel_name;

-- ---------------------------------------------------------------------
-- Q4a. Top 10 products by profit (before ads, at least 5 order lines)
-- ---------------------------------------------------------------------
SELECT TOP (10) p.sku, p.category, COUNT(*) AS order_lines,
       CAST(SUM(v.gross_revenue - v.discount_amount) AS DECIMAL(12,0)) AS net_revenue,
       CAST(SUM(v.net_profit_before_ads) AS DECIMAL(12,0)) AS profit_before_ads
FROM dw.vw_order_line_profit v
JOIN dw.dim_product p ON p.product_key = v.product_key
GROUP BY p.sku, p.category
HAVING COUNT(*) >= 5
ORDER BY SUM(v.net_profit_before_ads) DESC;

-- Q4b. Bottom 10 products (largest losses)
SELECT TOP (10) p.sku, p.category, COUNT(*) AS order_lines,
       CAST(SUM(v.gross_revenue - v.discount_amount) AS DECIMAL(12,0)) AS net_revenue,
       CAST(SUM(v.net_profit_before_ads) AS DECIMAL(12,0)) AS profit_before_ads
FROM dw.vw_order_line_profit v
JOIN dw.dim_product p ON p.product_key = v.product_key
GROUP BY p.sku, p.category
HAVING COUNT(*) >= 5
ORDER BY SUM(v.net_profit_before_ads) ASC;

-- ---------------------------------------------------------------------
-- Q5a. Category margin by channel (before ads): is a category good on one
--      channel and weak on another?  (cells with 30+ order lines only)
-- ---------------------------------------------------------------------
SELECT category,
       MAX(CASE WHEN channel_code = 'AMZ' THEN margin END) AS amazon_pct,
       MAX(CASE WHEN channel_code = 'EBY' THEN margin END) AS ebay_pct,
       MAX(CASE WHEN channel_code = 'ETY' THEN margin END) AS etsy_pct,
       MAX(CASE WHEN channel_code = 'WMT' THEN margin END) AS walmart_pct,
       MAX(CASE WHEN channel_code = 'TTS' THEN margin END) AS tiktok_pct
FROM (
    SELECT p.category, ch.channel_code,
           CAST(100.0 * SUM(v.net_profit_before_ads)
                / NULLIF(SUM(v.gross_revenue - v.discount_amount), 0) AS DECIMAL(6,1)) AS margin
    FROM dw.vw_order_line_profit v
    JOIN dw.dim_product p  ON p.product_key  = v.product_key
    JOIN dw.dim_channel ch ON ch.channel_key = v.channel_key
    GROUP BY p.category, ch.channel_code
    HAVING COUNT(*) >= 30
) x
GROUP BY category
ORDER BY category;

-- Q5b. Category/channel combinations that lose money
SELECT p.category, ch.channel_name, COUNT(*) AS order_lines,
       CAST(SUM(v.net_profit_before_ads) AS DECIMAL(12,0)) AS profit_before_ads
FROM dw.vw_order_line_profit v
JOIN dw.dim_product p  ON p.product_key  = v.product_key
JOIN dw.dim_channel ch ON ch.channel_key = v.channel_key
GROUP BY p.category, ch.channel_name
HAVING COUNT(*) >= 30 AND SUM(v.net_profit_before_ads) < 0
ORDER BY SUM(v.net_profit_before_ads);

-- ---------------------------------------------------------------------
-- Q6a. How much do refunds cost each channel?
-- ---------------------------------------------------------------------
WITH s AS (
    SELECT channel_key, COUNT(*) AS lines,
           SUM(gross_revenue - discount_amount) AS net_rev
    FROM dw.fact_sales GROUP BY channel_key
), r AS (
    SELECT channel_key, COUNT(DISTINCT sales_key) AS refunded_lines,
           SUM(refund_amount) AS refund_amount
    FROM dw.fact_refunds GROUP BY channel_key
)
SELECT ch.channel_name, s.lines, r.refunded_lines,
       CAST(100.0 * r.refunded_lines / s.lines AS DECIMAL(5,2)) AS refund_rate_pct,
       CAST(r.refund_amount AS DECIMAL(12,0)) AS refund_amount,
       CAST(100.0 * r.refund_amount / s.net_rev AS DECIMAL(5,2)) AS refund_pct_of_revenue
FROM s
JOIN r ON r.channel_key = s.channel_key
JOIN dw.dim_channel ch ON ch.channel_key = s.channel_key
ORDER BY refund_rate_pct DESC;

-- Q6b. Refund reasons by channel
SELECT ch.channel_name, r.refund_reason, COUNT(*) AS refunds,
       CAST(SUM(r.refund_amount) AS DECIMAL(12,0)) AS refund_amount
FROM dw.fact_refunds r
JOIN dw.dim_channel ch ON ch.channel_key = r.channel_key
GROUP BY ch.channel_name, r.refund_reason
ORDER BY ch.channel_name, refund_amount DESC;

-- ---------------------------------------------------------------------
-- Q7. Advertising efficiency by channel
-- ---------------------------------------------------------------------
SELECT ch.channel_name,
       CAST(SUM(a.spend) AS DECIMAL(12,0))       AS spend,
       SUM(a.clicks)                             AS clicks,
       CAST(SUM(a.spend) / NULLIF(SUM(a.clicks), 0) AS DECIMAL(6,2))           AS cpc,
       CAST(100.0 * SUM(a.clicks) / NULLIF(SUM(a.impressions), 0) AS DECIMAL(5,2)) AS ctr_pct,
       CAST(SUM(a.ad_sales) / NULLIF(SUM(a.spend), 0) AS DECIMAL(5,2))         AS roas,
       CAST(100.0 * SUM(a.spend) / NULLIF(SUM(a.ad_sales), 0) AS DECIMAL(5,1)) AS acos_pct
FROM dw.fact_ad_spend a
JOIN dw.dim_channel ch ON ch.channel_key = a.channel_key
GROUP BY ch.channel_name
ORDER BY roas DESC;

-- ---------------------------------------------------------------------
-- Q8. Window functions: month-over-month change and cumulative profit
--     (all channels, Jan 2017 - Aug 2018 = the complete months in Olist)
-- ---------------------------------------------------------------------
WITH p AS (
    SELECT DATEFROMPARTS(d.year_num, d.month_num, 1) AS month_start,
           SUM(v.net_profit_before_ads) AS profit_before_ads
    FROM dw.vw_order_line_profit v
    JOIN dw.dim_date d ON d.date_key = v.date_key
    GROUP BY DATEFROMPARTS(d.year_num, d.month_num, 1)
), a AS (
    SELECT DATEFROMPARTS(d.year_num, d.month_num, 1) AS month_start,
           SUM(x.spend) AS ad_spend
    FROM dw.fact_ad_spend x
    JOIN dw.dim_date d ON d.date_key = x.date_key
    GROUP BY DATEFROMPARTS(d.year_num, d.month_num, 1)
), m AS (
    SELECT p.month_start, p.profit_before_ads - ISNULL(a.ad_spend, 0) AS net_profit
    FROM p LEFT JOIN a ON a.month_start = p.month_start
    WHERE p.month_start BETWEEN '2017-01-01' AND '2018-08-01'
)
SELECT month_start,
       CAST(net_profit AS DECIMAL(14,0)) AS net_profit,
       CAST(100.0 * (net_profit - LAG(net_profit) OVER (ORDER BY month_start))
            / NULLIF(LAG(net_profit) OVER (ORDER BY month_start), 0) AS DECIMAL(7,1)) AS mom_change_pct,
       CAST(SUM(net_profit) OVER (ORDER BY month_start
                                  ROWS UNBOUNDED PRECEDING) AS DECIMAL(14,0)) AS cumulative_profit
FROM m
ORDER BY month_start;

-- ---------------------------------------------------------------------
-- Q9. ROLLUP: profit before ads by year > quarter > channel with subtotals
-- ---------------------------------------------------------------------
SELECT CASE WHEN GROUPING(d.year_num)    = 1 THEN 'ALL YEARS'    ELSE CAST(d.year_num AS VARCHAR(4)) END AS year_label,
       CASE WHEN GROUPING(d.quarter_num) = 1 THEN 'ALL QUARTERS' ELSE CONCAT('Q', d.quarter_num) END     AS quarter_label,
       CASE WHEN GROUPING(ch.channel_name) = 1 THEN 'ALL CHANNELS' ELSE ch.channel_name END              AS channel_label,
       CAST(SUM(v.gross_revenue - v.discount_amount) AS DECIMAL(14,0)) AS net_revenue,
       CAST(SUM(v.net_profit_before_ads) AS DECIMAL(14,0))             AS profit_before_ads
FROM dw.vw_order_line_profit v
JOIN dw.dim_date    d  ON d.date_key    = v.date_key
JOIN dw.dim_channel ch ON ch.channel_key = v.channel_key
GROUP BY ROLLUP (d.year_num, d.quarter_num, ch.channel_name)
ORDER BY d.year_num, d.quarter_num, ch.channel_name;

-- ---------------------------------------------------------------------
-- Q10a. SCD Type 2 in action: SKUs whose cost changed (history preserved)
-- ---------------------------------------------------------------------
SELECT TOP (20) p.sku, p.category,
       MAX(CASE WHEN p.is_current = 0 THEN p.unit_cost END) AS old_cost,
       MAX(CASE WHEN p.is_current = 1 THEN p.unit_cost END) AS new_cost,
       CAST(100.0 * (MAX(CASE WHEN p.is_current = 1 THEN p.unit_cost END)
                   / NULLIF(MAX(CASE WHEN p.is_current = 0 THEN p.unit_cost END), 0) - 1)
            AS DECIMAL(5,1)) AS cost_increase_pct,
       MAX(CASE WHEN p.is_current = 0 THEN p.valid_to   END) AS old_version_valid_to,
       MAX(CASE WHEN p.is_current = 1 THEN p.valid_from END) AS new_version_valid_from
FROM dw.dim_product p
WHERE p.sku IN (SELECT sku FROM dw.dim_product GROUP BY sku HAVING COUNT(*) > 1)
GROUP BY p.sku, p.category
ORDER BY p.sku;

-- Q10b. Gross margin of those SKUs before vs after the cost increase
SELECT CASE p.is_current WHEN 1 THEN 'After increase (2018+)' ELSE 'Before increase' END AS cost_version,
       COUNT(*) AS order_lines,
       CAST(100.0 * (SUM(s.gross_revenue - s.discount_amount) - SUM(s.cogs_amount))
            / NULLIF(SUM(s.gross_revenue - s.discount_amount), 0) AS DECIMAL(5,1)) AS gross_margin_pct
FROM dw.fact_sales s
JOIN dw.dim_product p ON p.product_key = s.product_key
WHERE p.sku IN (SELECT sku FROM dw.dim_product GROUP BY sku HAVING COUNT(*) > 1)
GROUP BY p.is_current
ORDER BY p.is_current;

-- ---------------------------------------------------------------------
-- Q11. RANK(): top 3 categories by profit within each channel
-- ---------------------------------------------------------------------
WITH c AS (
    SELECT ch.channel_name, p.category,
           SUM(v.net_profit_before_ads) AS profit
    FROM dw.vw_order_line_profit v
    JOIN dw.dim_product p  ON p.product_key  = v.product_key
    JOIN dw.dim_channel ch ON ch.channel_key = v.channel_key
    GROUP BY ch.channel_name, p.category
), r AS (
    SELECT *, RANK() OVER (PARTITION BY channel_name ORDER BY profit DESC) AS rnk
    FROM c
)
SELECT channel_name, rnk, category, CAST(profit AS DECIMAL(12,0)) AS profit_before_ads
FROM r
WHERE rnk <= 3
ORDER BY channel_name, rnk;

-- ---------------------------------------------------------------------
-- Q12. Top 10 customer states by profit before ads
-- ---------------------------------------------------------------------
SELECT TOP (10) c.state, COUNT(*) AS order_lines,
       CAST(SUM(v.gross_revenue - v.discount_amount) AS DECIMAL(14,0)) AS net_revenue,
       CAST(SUM(v.net_profit_before_ads) AS DECIMAL(14,0)) AS profit_before_ads
FROM dw.vw_order_line_profit v
JOIN dw.fact_sales s ON s.sales_key = v.sales_key
JOIN dw.dim_customer c ON c.customer_key = s.customer_key
GROUP BY c.state
ORDER BY SUM(v.net_profit_before_ads) DESC;
