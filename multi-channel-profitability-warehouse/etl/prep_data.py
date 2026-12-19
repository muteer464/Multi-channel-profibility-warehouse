"""
prep_data.py
Turns the real Olist Brazilian e-commerce transactions into multi-channel
staging files (orders, products, fees, refunds, ads) for the warehouse.

REAL data : orders, items, prices, freight, customers, products (Olist)
SIMULATED : channel assignment, discounts, unit cost, marketplace fees,
            refunds, advertising (rule-based, seeded -> reproducible)
Currency  : BRL (as in Olist)

Usage: python prep_data.py [input_dir] [output_dir]
"""
import sys
import numpy as np
import pandas as pd
from pathlib import Path

IN = Path(sys.argv[1] if len(sys.argv) > 1 else "olist")
OUT = Path(sys.argv[2] if len(sys.argv) > 2 else "staging")
OUT.mkdir(parents=True, exist_ok=True)
rng = np.random.default_rng(42)

# ---------------------------------------------------------------- load
orders = pd.read_csv(IN / "olist_orders_dataset.csv",
                     parse_dates=["order_purchase_timestamp",
                                  "order_delivered_customer_date"])
items = pd.read_csv(IN / "olist_order_items_dataset.csv")
cust = pd.read_csv(IN / "olist_customers_dataset.csv", dtype=str)
prod = pd.read_csv(IN / "olist_products_dataset.csv")
trans = pd.read_csv(IN / "product_category_name_translation.csv",
                    encoding="utf-8-sig")

# Keep delivered orders only (clean financials; canceled orders have no fees)
orders = orders[orders.order_status == "delivered"].dropna(
    subset=["order_delivered_customer_date"])

prod = prod.merge(trans, on="product_category_name", how="left")
prod["category"] = (prod.product_category_name_english
                    .fillna(prod.product_category_name).fillna("unknown"))
prod["product_weight_g"] = prod.product_weight_g.fillna(
    prod.product_weight_g.median())

df = (items.merge(orders[["order_id", "customer_id", "order_status",
                          "order_purchase_timestamp",
                          "order_delivered_customer_date"]], on="order_id")
      .merge(cust[["customer_id", "customer_unique_id",
                   "customer_city", "customer_state"]], on="customer_id")
      .merge(prod[["product_id", "category", "product_weight_g"]],
             on="product_id", how="left"))
df["category"] = df.category.fillna("unknown")
df["weight_kg"] = df.product_weight_g.fillna(500) / 1000
df["order_date"] = df.order_purchase_timestamp.dt.date
print(f"Order lines: {len(df):,}   Orders: {df.order_id.nunique():,}")

# ---------------------------------------------------- channel assignment
CHANNELS = ["Amazon", "eBay", "Etsy", "Walmart", "TikTok Shop"]
BASE = np.array([35, 18, 12, 20, 15], dtype=float)
TILT = {  # category affinity per channel (multipliers)
    "Etsy": ({"art", "arts_and_craftmanship", "cool_stuff", "watches_gifts",
              "party_supplies", "christmas_supplies"}, 4.0),
    "TikTok Shop": ({"health_beauty", "perfumery", "fashion_bags_accessories",
                     "fashion_shoes", "fashion_male_clothing", "toys",
                     "cool_stuff"}, 3.0),
    "Amazon": ({"computers_accessories", "electronics", "telephony",
                "books_general_interest"}, 1.6),
    "Walmart": ({"housewares", "bed_bath_table", "garden_tools",
                 "small_appliances", "baby", "furniture_decor"}, 2.0),
    "eBay": ({"auto", "consoles_games", "computers_accessories",
              "musical_instruments"}, 2.0),
}
first_cat = df.sort_values("order_item_id").groupby("order_id").category.first()
order_channel = pd.Series(index=first_cat.index, dtype=object)
for cat, ids in first_cat.groupby(first_cat).groups.items():
    w = BASE.copy()
    for i, ch in enumerate(CHANNELS):
        if cat in TILT[ch][0]:
            w[i] *= TILT[ch][1]
    order_channel.loc[ids] = rng.choice(CHANNELS, size=len(ids), p=w / w.sum())
df["channel"] = df.order_id.map(order_channel)

# -------------------------------------------------------- unit cost (COGS)
cat_ratio = {c: rng.uniform(0.45, 0.72) for c in df.category.unique()}
sku = df.groupby("product_id").agg(price=("price", "median"),
                                   category=("category", "first")).reset_index()
sku["unit_cost"] = (sku.price * sku.category.map(cat_ratio)
                    * rng.uniform(0.95, 1.05, len(sku))).round(2)
products = pd.DataFrame({
    "sku": sku.product_id,
    "product_name": sku.category.str.replace("_", " ").str.title()
                    + " #" + sku.product_id.str[:6],
    "category": sku.category,
    "unit_cost": sku.unit_cost,
    "effective_date": "2016-01-01"})
# SCD Type 2 source: 8% of SKUs get a supplier cost increase on 2018-01-01
chg = products.sample(frac=0.08, random_state=7).copy()
chg["unit_cost"] = (chg.unit_cost * rng.uniform(1.10, 1.25, len(chg))).round(2)
chg["effective_date"] = "2018-01-01"
products = pd.concat([products, chg], ignore_index=True)
df = df.merge(sku[["product_id", "unit_cost"]], on="product_id")
# cost actually applied depends on order date
chg_map = chg.set_index("sku").unit_cost
new_cost = df.product_id.map(chg_map)
use_new = new_cost.notna() & (pd.to_datetime(df.order_date) >= "2018-01-01")
df["cogs"] = np.where(use_new, new_cost, df.unit_cost)

# ------------------------------------------------------------ discounts
DISC_P = {"Amazon": .10, "eBay": .10, "Etsy": .12, "Walmart": .15,
          "TikTok Shop": .30}
DISC_RANGE = {"TikTok Shop": (0.10, 0.30)}
has_disc = rng.random(len(df)) < df.channel.map(DISC_P).values
lo = df.channel.map(lambda c: DISC_RANGE.get(c, (0.05, 0.20))[0]).values
hi = df.channel.map(lambda c: DISC_RANGE.get(c, (0.05, 0.20))[1]).values
df["discount"] = np.where(has_disc,
                          (df.price * rng.uniform(lo, hi)).round(2), 0.0)
df["sale"] = df.price - df.discount          # item revenue after discount
df["ship"] = df.freight_value                # shipping paid by customer

# ----------------------------------------------------------------- fees
HIGH_TECH = {"electronics", "computers_accessories", "telephony",
             "consoles_games", "tablets_printing_image"}
first_line = (df.order_item_id == 1).astype(float)
n = len(df)
fee_rows = []

def add(mask, fee_type, amount):
    sub = df.loc[mask, ["order_id", "order_item_id", "channel"]].copy()
    sub["fee_type"] = fee_type
    sub["amount"] = np.round(amount[mask] if hasattr(amount, "__getitem__")
                             and len(amount) == n else amount, 2)
    fee_rows.append(sub)

m = {c: (df.channel == c).values for c in CHANNELS}
noise = lambda a, b: rng.uniform(a, b, n)

# Amazon: 15% referral + FBA fulfilment
add(m["Amazon"], "REFERRAL", (0.15 * df.sale).values)
add(m["Amazon"], "FULFILMENT",
    (df.ship * noise(.85, 1.0) + 2.0 + df.weight_kg * 1.0).values)
# eBay: 13% final value fee on item+shipping, fixed per-order fee, label
add(m["eBay"], "REFERRAL", (0.13 * (df.sale + df.ship)).values)
add(m["eBay"] & (first_line.values == 1), "PER_ORDER", np.full(n, 1.5))
add(m["eBay"], "SHIPPING_LBL", (df.ship * noise(.9, 1.1)).values)
# Etsy: listing + 6.5% transaction + 3% payment + fixed, label
add(m["Etsy"], "LISTING", np.full(n, 1.0))
add(m["Etsy"], "REFERRAL", (0.065 * (df.sale + df.ship)).values)
add(m["Etsy"], "PAYMENT",
    (0.03 * (df.sale + df.ship) + 1.25 * first_line).values)
add(m["Etsy"], "SHIPPING_LBL", (df.ship * noise(.9, 1.1)).values)
# Walmart: 8% (tech) / 15% referral + WFS fulfilment
wm_rate = np.where(df.category.isin(HIGH_TECH), 0.08, 0.15)
add(m["Walmart"], "REFERRAL", (wm_rate * df.sale).values)
add(m["Walmart"], "FULFILMENT",
    (df.ship * noise(.9, 1.05) + 1.5 + df.weight_kg * 0.8).values)
# TikTok Shop: 6% commission + 2.9% payment, label
add(m["TikTok Shop"], "REFERRAL", (0.06 * df.sale).values)
add(m["TikTok Shop"], "PAYMENT", (0.029 * (df.sale + df.ship)).values)
add(m["TikTok Shop"], "SHIPPING_LBL", (df.ship * noise(.9, 1.1)).values)
fees = pd.concat(fee_rows, ignore_index=True)

# --------------------------------------------------------------- refunds
REF_P = {"Amazon": .05, "eBay": .06, "Etsy": .03, "Walmart": .07,
         "TikTok Shop": .11}
RISKY = {"fashion_bags_accessories", "fashion_shoes", "fashion_male_clothing",
         "fashion_underwear_beach", "health_beauty", "perfumery", "toys",
         "watches_gifts"}
p = df.channel.map(REF_P) * np.where(df.category.isin(RISKY), 1.5, 1.0)
is_ref = rng.random(n) < p.values
ref = df.loc[is_ref, ["order_id", "order_item_id", "channel", "sale",
                      "order_delivered_customer_date"]].copy()
full = rng.random(len(ref)) < 0.6
ref["refund_amount"] = np.where(
    full, ref.sale, ref.sale * rng.uniform(0.3, 0.9, len(ref))).round(2)
reasons = ["Item not as described", "Damaged in transit", "Wrong size/fit",
           "Changed mind", "Defective product", "Late delivery"]
ref["refund_reason"] = rng.choice(reasons, len(ref),
                                  p=[.22, .18, .20, .15, .15, .10])
ref["refund_date"] = (ref.order_delivered_customer_date.dt.normalize()
                      + pd.to_timedelta(rng.integers(3, 21, len(ref)), "D")
                      ).dt.date
refunds = ref[["order_id", "order_item_id", "channel", "refund_amount",
               "refund_reason", "refund_date"]]

# ------------------------------------------------------------------- ads
AD_RATIO = {"Amazon": .08, "eBay": .03, "Etsy": .06, "Walmart": .05,
            "TikTok Shop": .12}
ROAS = {"Amazon": 4.0, "eBay": 3.5, "Etsy": 3.0, "Walmart": 3.0,
        "TikTok Shop": 1.8}
CAMP = {"Amazon": ["Sponsored Products - Auto", "Sponsored Products - Manual",
                   "Sponsored Brands"],
        "eBay": ["Promoted Listings Standard", "Promoted Listings Advanced",
                 "Offsite Ads"],
        "Etsy": ["Etsy Ads - Core", "Etsy Ads - Seasonal", "Offsite Ads"],
        "Walmart": ["Sponsored Products - Auto", "Sponsored Products - Manual",
                    "Sponsored Brands"],
        "TikTok Shop": ["Video Shopping Ads", "LIVE Shopping Ads",
                        "Product Shopping Ads"]}
SHARE = [0.5, 0.3, 0.2]
daily = (df.groupby(["order_date", "channel"]).sale.sum().reset_index())
ad_rows = []
for r in daily.itertuples():
    for camp, sh in zip(CAMP[r.channel], SHARE):
        spend = r.sale * AD_RATIO[r.channel] * sh * rng.uniform(0.7, 1.3)
        cpc = rng.uniform(0.6, 1.2)
        clicks = int(spend / cpc)
        impressions = int(clicks / rng.uniform(0.010, 0.020)) if clicks else 0
        ad_rows.append((r.order_date, r.channel, camp, round(spend, 2),
                        clicks, impressions,
                        round(spend * ROAS[r.channel]
                              * rng.uniform(0.8, 1.2), 2)))
ads = pd.DataFrame(ad_rows, columns=["ad_date", "channel", "campaign_name",
                                     "spend", "clicks", "impressions",
                                     "ad_sales"])

# ---------------------------------------------------- orders staging file
orders_out = pd.DataFrame({
    "order_id": df.order_id, "order_item_id": df.order_item_id,
    "channel": df.channel, "order_date": df.order_date,
    "customer_id": df.customer_unique_id,
    "customer_city": df.customer_city, "customer_state": df.customer_state,
    "sku": df.product_id, "quantity": 1, "unit_price": df.price,
    "discount": df.discount, "shipping_charged": df.ship,
    "order_status": df.order_status})

# Realistic dirt for the ETL to clean (documented in the report)
dirty = orders_out.sample(frac=0.03, random_state=1).index
orders_out.loc[dirty, "channel"] = orders_out.loc[dirty, "channel"].map(
    lambda c: rng.choice([c.upper(), c.lower(), " " + c + " "]))
orders_out.loc[orders_out.sample(frac=0.01, random_state=2).index,
               "customer_city"] = None
dups = orders_out.sample(n=200, random_state=3)
orders_out = pd.concat([orders_out, dups], ignore_index=True)

# --------------------------------------------------------------- write
orders_out.to_csv(OUT / "orders.csv", index=False)
products.to_csv(OUT / "products.csv", index=False)
fees.to_csv(OUT / "fees.csv", index=False)
refunds.to_csv(OUT / "refunds.csv", index=False)
ads.to_csv(OUT / "ads.csv", index=False)

# --------------------------------------------------------------- sanity
fee_by = fees.groupby(["order_id", "order_item_id"]).amount.sum().rename("fees")
chk = df.merge(fee_by.reset_index(), on=["order_id", "order_item_id"],
               how="left").fillna({"fees": 0})
chk = chk.merge(refunds[["order_id", "order_item_id", "refund_amount"]],
                on=["order_id", "order_item_id"], how="left").fillna(
    {"refund_amount": 0})
chk["profit"] = (chk.sale + chk.ship - chk.cogs - chk.fees
                 - chk.refund_amount)
s = chk.groupby("channel").agg(lines=("profit", "size"),
                               revenue=("sale", "sum"),
                               profit=("profit", "sum"))
s = s.join(ads.groupby("channel").spend.sum())
s["net_after_ads"] = s.profit - s.spend
s["margin_%"] = (100 * s.net_after_ads / (s.revenue)).round(1)
print(s.round(0))
print({k: len(v) for k, v in [("orders", orders_out), ("products", products),
                              ("fees", fees), ("refunds", refunds),
                              ("ads", ads)]})
