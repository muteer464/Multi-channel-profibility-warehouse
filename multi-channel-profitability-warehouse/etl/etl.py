"""
etl.py  -  Multi-Channel E-Commerce Profitability & Fee Warehouse (SQL Server)

Pipeline:  CSV files -> stg.* (raw) -> cleaning -> dw.* (star schema)

Steps
  1. EXTRACT/LOAD  : staging CSVs -> stg tables (raw text, as received)
  2. CLEAN         : trim text, normalise channel names, remove duplicate order
                     lines, reject rows with bad dates/prices/channels
  3. DIMENSIONS    : customer (SCD Type 1), product (SCD Type 2), campaign
  4. FACTS         : sales, fees, refunds, ad spend (surrogate-key lookups;
                     product key chosen point-in-time via SCD2 date ranges)
  5. AUDIT         : every step logged to dw.etl_log, reconciliation printed

Setup
  pip install pandas pyodbc
  Put this file next to the 'staging' folder (orders.csv, products.csv,
  fees.csv, refunds.csv, ads.csv).  Edit SERVER below, then:  python etl.py

Login: Windows Authentication by default.  For a SQL login, set the
environment variables DW_SQL_USER and DW_SQL_PASSWORD before running
(the password is never stored in this file).
"""
import os
from pathlib import Path

import pandas as pd
import pyodbc

# ----------------------------------------------------------------- config
SERVER = os.getenv("DW_SERVER", "localhost")   # e.g. localhost\SQLEXPRESS
DATABASE = "profit_dw"
STAGING_DIR = Path(__file__).parent / "staging"
CHUNK = 50_000

FILES = {  # staging table -> csv file
    "stg.orders": "orders.csv",
    "stg.products": "products.csv",
    "stg.fees": "fees.csv",
    "stg.refunds": "refunds.csv",
    "stg.ads": "ads.csv",
}


def n(col):
    """trim a text column and turn empty string into NULL"""
    return f"NULLIF(LTRIM(RTRIM({col})),'')"


CH_JOIN = "UPPER(LTRIM(RTRIM({alias}.channel))) = UPPER(ch.channel_name)"

# ---------------------------------------------------------------- SQL steps
SQL_RESET_FACTS = [
    "DELETE FROM dw.fact_ad_spend",
    "DELETE FROM dw.fact_refunds",
    "DELETE FROM dw.fact_fees",
    "DELETE FROM dw.fact_sales",
]

SQL_CLEAN_ORDERS = f"""
IF OBJECT_ID('tempdb..#oc') IS NOT NULL DROP TABLE #oc;
WITH c AS (
    SELECT
        {n('o.order_id')}                                   AS order_id,
        {n('o.order_item_id')}                              AS order_item_id,
        ch.channel_key,
        TRY_CAST({n('o.order_date')} AS DATE)               AS order_date,
        {n('o.customer_id')}                                AS customer_id,
        {n('o.customer_city')}                              AS city,
        {n('o.customer_state')}                             AS state,
        {n('o.sku')}                                        AS sku,
        TRY_CAST({n('o.quantity')} AS INT)                  AS quantity,
        TRY_CAST({n('o.unit_price')} AS DECIMAL(12,2))      AS unit_price,
        COALESCE(TRY_CAST({n('o.discount')} AS DECIMAL(12,2)), 0)         AS discount,
        COALESCE(TRY_CAST({n('o.shipping_charged')} AS DECIMAL(12,2)), 0) AS shipping_charged,
        LOWER({n('o.order_status')})                        AS order_status
    FROM stg.orders o
    LEFT JOIN dw.dim_channel ch
           ON UPPER(LTRIM(RTRIM(o.channel))) = UPPER(ch.channel_name)
), d AS (
    SELECT *, ROW_NUMBER() OVER (PARTITION BY order_id, order_item_id
                                 ORDER BY (SELECT NULL)) AS rn
    FROM c
)
SELECT order_id, order_item_id, channel_key, order_date, customer_id,
       city, state, sku, quantity, unit_price, discount,
       shipping_charged, order_status
INTO #oc
FROM d
WHERE rn = 1
  AND order_id IS NOT NULL AND order_item_id IS NOT NULL
  AND channel_key IS NOT NULL AND order_date IS NOT NULL
  AND customer_id IS NOT NULL AND sku IS NOT NULL
  AND unit_price IS NOT NULL AND quantity > 0
"""

SQL_DUP_COUNT = f"""
SELECT COUNT(*) - COUNT(DISTINCT CONCAT({n('order_id')}, '|', {n('order_item_id')}))
FROM stg.orders
"""

SQL_DIM_CUSTOMER = """
MERGE dw.dim_customer AS t
USING (SELECT customer_id,
              ISNULL(MAX(city), 'unknown') AS city,
              MAX(state)                   AS state
       FROM #oc GROUP BY customer_id) AS s
   ON t.customer_id = s.customer_id
WHEN MATCHED AND (ISNULL(t.city,'') <> ISNULL(s.city,'')
               OR ISNULL(t.state,'') <> ISNULL(s.state,''))
    THEN UPDATE SET t.city = s.city, t.state = s.state
WHEN NOT MATCHED THEN
    INSERT (customer_id, city, state) VALUES (s.customer_id, s.city, s.state);
"""

# SCD Type 2: one row per SKU per cost version; history closed by valid_to
SQL_DIM_PRODUCT_INSERT = f"""
WITH v AS (
    SELECT {n('sku')} AS sku,
           MAX({n('product_name')}) AS product_name,
           MAX({n('category')})     AS category,
           MAX(TRY_CAST({n('unit_cost')} AS DECIMAL(12,2))) AS unit_cost,
           TRY_CAST({n('effective_date')} AS DATE) AS eff
    FROM stg.products
    GROUP BY {n('sku')}, TRY_CAST({n('effective_date')} AS DATE)
)
INSERT INTO dw.dim_product (sku, product_name, category, unit_cost,
                            valid_from, valid_to, is_current)
SELECT v.sku, v.product_name, ISNULL(v.category, 'unknown'), v.unit_cost,
       v.eff, '9999-12-31', 1
FROM v
WHERE v.sku IS NOT NULL AND v.unit_cost IS NOT NULL AND v.eff IS NOT NULL
  AND NOT EXISTS (SELECT 1 FROM dw.dim_product p
                  WHERE p.sku = v.sku AND p.valid_from = v.eff)
"""

SQL_DIM_PRODUCT_CLOSE = """
UPDATE p
SET p.valid_to   = DATEADD(DAY, -1, nx.next_from),
    p.is_current = 0
FROM dw.dim_product p
JOIN (SELECT product_key,
             LEAD(valid_from) OVER (PARTITION BY sku ORDER BY valid_from) AS next_from
      FROM dw.dim_product) nx
  ON nx.product_key = p.product_key
WHERE nx.next_from IS NOT NULL
  AND (p.is_current = 1 OR p.valid_to <> DATEADD(DAY, -1, nx.next_from))
"""

SQL_DIM_CAMPAIGN = f"""
INSERT INTO dw.dim_campaign (channel_key, campaign_name, campaign_type)
SELECT DISTINCT ch.channel_key, {n('a.campaign_name')},
       CASE WHEN a.campaign_name LIKE '%Brand%'   THEN 'Brand'
            WHEN a.campaign_name LIKE '%Offsite%' THEN 'Offsite'
            WHEN a.campaign_name LIKE '%Video%'
              OR a.campaign_name LIKE '%LIVE%'    THEN 'Video'
            ELSE 'Product' END
FROM stg.ads a
JOIN dw.dim_channel ch ON {CH_JOIN.format(alias='a')}
WHERE {n('a.campaign_name')} IS NOT NULL
  AND NOT EXISTS (SELECT 1 FROM dw.dim_campaign c
                  WHERE c.channel_key = ch.channel_key
                    AND c.campaign_name = {n('a.campaign_name')})
"""

SQL_FACT_SALES = """
INSERT INTO dw.fact_sales
    (order_id, order_item_id, date_key, channel_key, product_key,
     customer_key, order_status_key, quantity, gross_revenue,
     discount_amount, shipping_charged, cogs_amount)
SELECT o.order_id, o.order_item_id, d.date_key, o.channel_key,
       p.product_key, c.customer_key, s.order_status_key, o.quantity,
       o.quantity * o.unit_price, o.discount, o.shipping_charged,
       o.quantity * p.unit_cost
FROM #oc o
JOIN dw.dim_date         d ON d.full_date   = o.order_date
JOIN dw.dim_product      p ON p.sku = o.sku
                          AND o.order_date BETWEEN p.valid_from AND p.valid_to
JOIN dw.dim_customer     c ON c.customer_id = o.customer_id
JOIN dw.dim_order_status s ON s.order_status = o.order_status
"""

SQL_FACT_FEES = f"""
INSERT INTO dw.fact_fees (sales_key, date_key, channel_key, fee_type_key, fee_amount)
SELECT s.sales_key, s.date_key, s.channel_key, ft.fee_type_key,
       TRY_CAST({n('f.amount')} AS DECIMAL(14,2))
FROM stg.fees f
JOIN dw.dim_channel  ch ON {CH_JOIN.format(alias='f')}
JOIN dw.fact_sales   s  ON s.order_id      = {n('f.order_id')}
                       AND s.order_item_id = {n('f.order_item_id')}
                       AND s.channel_key   = ch.channel_key
JOIN dw.dim_fee_type ft ON ft.fee_type_code = UPPER({n('f.fee_type')})
WHERE TRY_CAST({n('f.amount')} AS DECIMAL(14,2)) IS NOT NULL
"""

SQL_FACT_REFUNDS = f"""
INSERT INTO dw.fact_refunds (sales_key, date_key, channel_key, refund_reason, refund_amount)
SELECT s.sales_key, d.date_key, s.channel_key, {n('r.refund_reason')},
       TRY_CAST({n('r.refund_amount')} AS DECIMAL(14,2))
FROM stg.refunds r
JOIN dw.dim_channel ch ON {CH_JOIN.format(alias='r')}
JOIN dw.fact_sales  s  ON s.order_id      = {n('r.order_id')}
                      AND s.order_item_id = {n('r.order_item_id')}
                      AND s.channel_key   = ch.channel_key
JOIN dw.dim_date    d  ON d.full_date = TRY_CAST({n('r.refund_date')} AS DATE)
WHERE TRY_CAST({n('r.refund_amount')} AS DECIMAL(14,2)) IS NOT NULL
"""

SQL_FACT_ADS = f"""
INSERT INTO dw.fact_ad_spend
    (date_key, channel_key, campaign_key, spend, clicks, impressions, ad_sales)
SELECT d.date_key, ch.channel_key, cp.campaign_key,
       SUM(TRY_CAST({n('a.spend')} AS DECIMAL(14,2))),
       SUM(COALESCE(TRY_CAST({n('a.clicks')} AS INT), 0)),
       SUM(COALESCE(TRY_CAST({n('a.impressions')} AS INT), 0)),
       SUM(COALESCE(TRY_CAST({n('a.ad_sales')} AS DECIMAL(14,2)), 0))
FROM stg.ads a
JOIN dw.dim_channel  ch ON {CH_JOIN.format(alias='a')}
JOIN dw.dim_campaign cp ON cp.channel_key   = ch.channel_key
                       AND cp.campaign_name = {n('a.campaign_name')}
JOIN dw.dim_date     d  ON d.full_date = TRY_CAST({n('a.ad_date')} AS DATE)
WHERE TRY_CAST({n('a.spend')} AS DECIMAL(14,2)) IS NOT NULL
GROUP BY d.date_key, ch.channel_key, cp.campaign_key
"""

SQL_SUMMARY = """
SELECT ch.channel_name,
       COUNT(*)                                                  AS order_lines,
       CAST(SUM(v.gross_revenue - v.discount_amount) AS DECIMAL(14,0)) AS revenue,
       CAST(SUM(v.net_profit_before_ads) AS DECIMAL(14,0))       AS profit_before_ads,
       CAST(MAX(a.ad_spend) AS DECIMAL(14,0))                    AS ad_spend
FROM dw.vw_order_line_profit v
JOIN dw.dim_channel ch ON ch.channel_key = v.channel_key
JOIN (SELECT channel_key, SUM(spend) AS ad_spend
      FROM dw.fact_ad_spend GROUP BY channel_key) a
  ON a.channel_key = v.channel_key
GROUP BY ch.channel_name
ORDER BY revenue DESC
"""


# ------------------------------------------------------------------ helpers
def connect():
    drivers = [d for d in pyodbc.drivers() if "SQL Server" in d]
    if not drivers:
        raise SystemExit("No SQL Server ODBC driver found. Install "
                         "'ODBC Driver 18 for SQL Server' from Microsoft.")
    prefer = [d for d in ("ODBC Driver 18 for SQL Server",
                          "ODBC Driver 17 for SQL Server") if d in drivers]
    driver = prefer[0] if prefer else drivers[-1]
    cs = f"DRIVER={{{driver}}};SERVER={SERVER};DATABASE={DATABASE};"
    user, pwd = os.getenv("DW_SQL_USER"), os.getenv("DW_SQL_PASSWORD")
    cs += f"UID={user};PWD={pwd};" if user else "Trusted_Connection=yes;"
    cs += "TrustServerCertificate=yes;"
    print(f"Connecting to {SERVER} / {DATABASE} using '{driver}' ...")
    return pyodbc.connect(cs)


def scalar(cur, sql):
    return cur.execute(sql).fetchone()[0]


def log(cur, step, read, loaded, rejected=0, notes=""):
    cur.execute("INSERT INTO dw.etl_log (step_name, rows_read, rows_loaded, "
                "rows_rejected, notes) VALUES (?,?,?,?,?)",
                step, read, loaded, rejected, notes)
    print(f"  {step:<28} read={read:>8,}  loaded={loaded:>8,}  "
          f"rejected={rejected:>6,}  {notes}")


def load_staging(conn, cur):
    print("\n[1/5] Loading CSV files into staging tables")
    for table, fname in FILES.items():
        df = pd.read_csv(STAGING_DIR / fname, dtype=str).fillna("")
        cols = list(df.columns)
        cur.execute(f"TRUNCATE TABLE {table}")
        sql = (f"INSERT INTO {table} ({', '.join(cols)}) "
               f"VALUES ({', '.join('?' * len(cols))})")
        cur.fast_executemany = True
        for i in range(0, len(df), CHUNK):
            cur.executemany(sql, df.iloc[i:i + CHUNK].values.tolist())
        conn.commit()
        log(cur, f"load {table}", len(df), len(df))
    conn.commit()


# --------------------------------------------------------------------- main
def main():
    conn = connect()
    cur = conn.cursor()

    load_staging(conn, cur)

    print("\n[2/5] Cleaning orders (trim, channel names, duplicates, validity)")
    for s in SQL_RESET_FACTS:
        cur.execute(s)
    read = scalar(cur, "SELECT COUNT(*) FROM stg.orders")
    dups = scalar(cur, SQL_DUP_COUNT)
    cur.execute(SQL_CLEAN_ORDERS)
    clean = cur.rowcount
    invalid = read - dups - clean
    log(cur, "clean orders", read, clean, dups + invalid,
        f"{dups} duplicates, {invalid} invalid")
    conn.commit()

    print("\n[3/5] Loading dimensions")
    cur.execute(SQL_DIM_CUSTOMER)
    log(cur, "dim_customer (SCD1)", clean, cur.rowcount)
    cur.execute(SQL_DIM_PRODUCT_INSERT)
    ins = cur.rowcount
    cur.execute(SQL_DIM_PRODUCT_CLOSE)
    closed = cur.rowcount
    log(cur, "dim_product (SCD2)", scalar(cur, "SELECT COUNT(*) FROM stg.products"),
        ins, 0, f"{closed} old versions closed")
    cur.execute(SQL_DIM_CAMPAIGN)
    log(cur, "dim_campaign", scalar(cur, "SELECT COUNT(*) FROM stg.ads"), cur.rowcount)
    conn.commit()

    print("\n[4/5] Loading fact tables")
    cur.execute(SQL_FACT_SALES)
    loaded = cur.rowcount
    log(cur, "fact_sales", clean, loaded, clean - loaded)
    for name, sql, src in [("fact_fees", SQL_FACT_FEES, "stg.fees"),
                           ("fact_refunds", SQL_FACT_REFUNDS, "stg.refunds"),
                           ("fact_ad_spend", SQL_FACT_ADS, "stg.ads")]:
        read = scalar(cur, f"SELECT COUNT(*) FROM {src}")
        cur.execute(sql)
        loaded = cur.rowcount
        note = "aggregated per campaign-day" if name == "fact_ad_spend" else ""
        log(cur, name, read, loaded, max(read - loaded, 0) if not note else 0, note)
    conn.commit()

    print("\n[5/5] Reconciliation")
    for t in ["dim_date", "dim_channel", "dim_product", "dim_customer",
              "dim_campaign", "fact_sales", "fact_fees", "fact_refunds",
              "fact_ad_spend"]:
        print(f"  dw.{t:<15} {scalar(cur, f'SELECT COUNT(*) FROM dw.{t}'):>9,} rows")
    print("\n  Profit by channel (BRL):")
    print(f"  {'channel':<12}{'lines':>9}{'revenue':>12}{'profit_pre_ads':>16}{'ad_spend':>11}")
    for r in cur.execute(SQL_SUMMARY).fetchall():
        print(f"  {r[0]:<12}{r[1]:>9,}{int(r[2]):>12,}{int(r[3]):>16,}{int(r[4]):>11,}")
    conn.commit()
    conn.close()
    print("\nETL complete.")


if __name__ == "__main__":
    main()
