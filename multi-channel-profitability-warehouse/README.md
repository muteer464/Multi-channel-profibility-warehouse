# Multi-Channel E-Commerce Profitability \& Fee Warehouse

A SQL Server data warehouse and Power BI dashboard that answers one question marketplace sellers struggle with:
**which sales channel, product, and category actually make money after fees, refunds, and advertising?**

!\[Dashboard overview](docs/dashboard\_overview.png)

**Live interactive demo:** `https://github.com/muteer464` (GitHub Pages, source inn `docs/index.html`)

## Why this project

Sellers on Amazon, eBay, Etsy, Walmart, and TikTok Shop can see revenue per channel, but commissions, fulfilment and shipping-label costs, payment fees, refunds, advertising, and product cost sit in different reports. The channel with the most sales is easily mistaken for the most profitable one. This project brings all of it into one dimensional model.

## Key findings

|Channel|Net revenue (BRL)|Net profit (BRL)|Net margin|
|-|-|-|-|
|Etsy|1.73M|368,121|**21.3%**|
|eBay|2.26M|386,699|17.1%|
|Walmart|2.76M|364,071|13.2%|
|Amazon|3.99M|475,162|11.9%|
|TikTok Shop|2.19M|95,214|**4.4%**|

* **Revenue is a misleading ranking.** TikTok Shop is third by revenue but last by profit: heavy discounting (6.3% of gross revenue), a 13% refund rate, and ad spend at 11.9% of revenue outweigh its low commission.
* **Commission is not the main cost.** Fulfilment and shipping-label costs are the largest fee on every channel; after netting out shipping income, the fee burden falls from 26-35% to 9-17% of revenue.
* **Seasonality:** combined monthly profit peaked in November 2017 (Black Friday) at 134,207 BRL, 62.5% above October.
* **Advertising:** every channel runs below its break-even ROAS on direct returns; TikTok Shop is furthest away (ROAS 1.8 against about 6.2 needed).
* **Slowly changing dimension in action:** for SKUs with a cost increase, gross margin fell from 40.9% to 30.4%, and history stays correct because product cost is a Type 2 dimension.

## Data: what is real and what is simulated

|Real (Olist Brazilian E-Commerce dataset)|Simulated (rule-based, seeded, reproducible)|
|-|-|
|96,470 delivered orders, 110,189 order lines, prices, shipping charged, customers, products, dates (Sep 2016 - Aug 2018)|Channel assignment, discounts, unit cost, marketplace fees, refunds, advertising|

**The profit figures are outputs of a model, not measured facts about the real platforms.** Fee rules follow documented marketplace structures (for example 15% Amazon referral, 13% eBay final value fee, 6.5% Etsy transaction fee) and are defined in `etl/prep\_data.py`. Replacing the generated layers with real exports would use the same warehouse design.

## Architecture

```
Olist CSVs  ->  prep\_data.py  ->  staging CSVs  ->  etl.py  ->  stg schema  ->  dw star schema  ->  SQL queries + Power BI
                (adds fees, costs,                  (clean, dedupe,            (4 facts,
                 refunds, ads)                       validate, audit log)       7 dimensions)
```

## Data model

|Fact table|Grain|
|-|-|
|`fact\_sales`|one order line|
|`fact\_fees`|one fee per order line|
|`fact\_refunds`|one refund per order line|
|`fact\_ad\_spend`|one campaign per day|

Dimensions: `dim\_date`, `dim\_channel`, `dim\_product` (SCD Type 2 on unit cost), `dim\_customer` (Type 1), `dim\_fee\_type`, `dim\_campaign`, `dim\_order\_status`. `dim\_date` and `dim\_channel` are conformed across all four facts. The view `vw\_order\_line\_profit` calculates net profit per order line.

## ETL highlights

* Staging layer with raw text, then set-based T-SQL transformations driven from Python
* Cleaning: whitespace and case-insensitive channel mapping, 200 duplicate order lines removed, missing cities handled
* Surrogate-key lookups; product key chosen point-in-time through SCD Type 2 date ranges
* Every step logged to `dw.etl\_log`; warehouse totals reconciled against staging

## Analysis (`sql/queries.sql`)

Profit waterfall by channel, fee breakdown, monthly trend, top and bottom products, category-by-channel margin, refund cost, advertising efficiency (ROAS, ACoS), `LAG` and running totals, `ROLLUP`, `RANK`, and an SCD Type 2 before/after comparison.

## Dashboard

Power BI report with an overview page (KPIs, profit by channel, monthly trend, channel table) and a products page (category-by-channel margin heatmap, top categories, lowest-margin categories). Measures are in `dashboard/measures.dax`.

!\[Products page](docs/dashboard\_products.png)

## Tech stack

SQL Server (T-SQL), Python (pandas, pyodbc), Power BI (DAX), dimensional modelling (star schema, SCD Type 2)

## How to run

1. Download the [Olist Brazilian E-Commerce dataset](https://www.kaggle.com/datasets/olistbr/brazilian-ecommerce) from Kaggle and unzip it into a folder named `olist`.
2. In SSMS, run `sql/schema\_sqlserver.sql` (it creates the `profit\_dw` database).
3. In a terminal:

```
   pip install -r requirements.txt
   cd etl
   python prep\_data.py ../olist staging
   set DW\_SERVER=localhost\\SQLEXPRESS     (use your own server name)
   python etl.py
   ```

   The script uses Windows Authentication by default; for a SQL login set `DW\_SQL\_USER` and `DW\_SQL\_PASSWORD`.

4. Run the queries in `sql/queries.sql`, or open the Power BI file and point it at your server.

## Limitations

* Fees, costs, refunds, discounts, and ads are simulated; findings describe the model, not real platforms.
* Olist is a Brazilian marketplace, so amounts are in BRL and geography reflects Brazil.
* Ad spend is recorded per channel and day, so product-level profit is shown before advertising.
* Refunds are costed as a full loss of the sale (no restocking), which overstates real refund cost.

## Credits

Order data: Olist, *Brazilian E-Commerce Public Dataset by Olist* (Kaggle), released under CC BY-NC-SA 4.0 (check the dataset page for current terms). This repository is a non-commercial portfolio project.

## Author

**Mutee** - BS Data Analytics student, Emerson University Multan. [LinkedIn](https://www.linkedin.com/in/your-profile)

