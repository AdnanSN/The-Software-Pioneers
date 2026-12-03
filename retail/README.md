# Retail SQL: an Indian and a German mall

Two clothing and make-up shops, one in India and one in Germany, with the pricing rules each country really has. The shops and the sales are invented; the rules come with their legal sources below. The custom aggregates in [01_retail_aggregates.sql](01_retail_aggregates.sql) (by Rahmath Shareef) do the arithmetic. The interesting part is the schema: both countries have a rule that only works if prices and tax rates are kept **with their dates**.

| | India ([02_india_mall.sql](02_india_mall.sql)) | Germany ([03_germany_mall.sql](03_germany_mall.sql)) |
|---|---|---|
| Printed price | MRP: a legal maximum, tax included | UVP: a recommendation only, selling above it is legal |
| Tax | GST with a **price slab**: the rate depends on the price per piece, and the slab changed on 22.09.2025 | VAT, a flat 19%: a discount never changes the rate |
| Rule that needs history | the GST rule **in force on the sale date** | a "was" price must be the **lowest price of the last 30 days** |
| Kept as | `gst_rates`, one row per category and validity period | `price_history`, one price per product and day |
| Aggregates used | `compound_discount`, `gini_coefficient` | `trend_slope`, `harmonic_mean`, `gini_coefficient` |

## Run it

From the repository folder (the mall scripts call the functions as `retail_agg.compound_discount(...)` and so on, so the first file comes first):

```bash
mariadb -u root -p < retail/01_retail_aggregates.sql
mariadb -u root -p < retail/02_india_mall.sql
mariadb -u root -p < retail/03_germany_mall.sql
```

Each script ends with self-checks whose expected values were worked out by hand: 22 for the functions, 8 for India, 10 for Germany. Every row must show `pass = 1`. The top-level `run_all.sql` runs these three with everything else.

## India: dated GST slabs (database `mall_retail`)

Schema: `categories`, `products` (MRP is NULL for loose goods), `offers`, `sales_lines`, and `line_offers` linking each bill line to any number of stacked offers.

A GST rate is never updated in place. Each change adds a row with its validity period, so a sale is always taxed with the rule in force on its date, and last year's bills still come out the same:

```sql
CREATE TABLE gst_rates (
  category_id INT NOT NULL,
  valid_from  DATE NOT NULL,
  valid_to    DATE NULL,             -- NULL = still in force
  threshold   DECIMAL(10,2) NULL,    -- per piece, value before tax; NULL = flat rate
  rate_up_to  DECIMAL(5,4) NOT NULL,
  rate_above  DECIMAL(5,4) NULL,
  ...
);

-- the rule for each bill line
JOIN gst_rates r ON r.category_id = c.category_id
                AND sl.sale_date >= r.valid_from
                AND (r.valid_to IS NULL OR sl.sale_date <= r.valid_to)
```

A data-quality query checks that no category has two rules valid on the same day.

Findings, each one a self-check in the script:

- **Offers stack multiplicatively.** 20% + 10% + 5% is 31.6% off, not 35%; `compound_discount` computes it in one aggregate over `line_offers`. One stack (40% + 30% + 10% = 62.2%) would sell a T-shirt below cost, so the price floor applies.
- **Discounts move items across the GST slab.** The MRP is tax-inclusive, and the slab is judged on the price actually charged per piece, before tax. A ₹3,499 blazer with two offers bills at ₹2,519.28, or ₹2,399 before tax, so it falls into the 5% slab. Deciding the slab from the MRP (18%) would overstate the tax by ₹264.33; across the two lines that cross, ₹479.56.
- **The same shirt, two tax rates.** A ₹1,799 shirt sold on 20.09.2025 pays 12% GST (₹192.75); sold on 25.09.2025 it pays 5% (₹85.67).
- Revenue concentration across products: `gini_coefficient` = 0.49, with the top product at 30% of revenue.

Sources and simplifications:

- GST on apparel: until 21.09.2025, 5% up to ₹1,000 per piece and 12% above. From 22.09.2025, 5% up to ₹2,500 and 18% above (56th GST Council; Notification 9/2025-Central Tax (Rate)), judged per piece on the value before tax.
- MRP must be printed on pre-packaged goods under the Legal Metrology (Packaged Commodities) Rules, 2011, and includes all taxes. Loose goods have no MRP.
- Simplified: make-up and loose accessories use a flat 18%. Their real rate depends on the exact HSN code.

## Germany: the 30-day reference price (database `mall_retail_de`)

Schema: `categories_de` (flat VAT rate, whether a unit price is required), `products_de` (UVP, net content and unit), `sales_lines_de` (price charged and the crossed-out "was" price, if any), and `price_history`, one price per product and day.

When a shop advertises "was X, now Y", X must be the lowest price of the 30 days before. Only the price history can answer that, so every "was" price is checked against it, and `trend_slope` shows which way the price moved in those 30 days:

```sql
SELECT sl.line_id, sl.price_charged, sl.was_price,
       (SELECT MIN(ph.price_charged) FROM price_history ph
         WHERE ph.product_id = sl.product_id
           AND ph.price_date >= sl.sale_date - INTERVAL 30 DAY
           AND ph.price_date <  sl.sale_date)                       AS lowest_30d,
       (SELECT retail_agg.trend_slope(TO_DAYS(ph.price_date), ph.price_charged)
          FROM price_history ph
         WHERE ph.product_id = sl.product_id
           AND ph.price_date >= sl.sale_date - INTERVAL 30 DAY
           AND ph.price_date <  sl.sale_date)                       AS eur_per_day_30d
  FROM sales_lines_de sl
 WHERE sl.was_price IS NOT NULL;
```

Findings:

- **Inflated "was" prices.** A dress advertised "was €79.99, now €49.99" (37.5% off) had cost €59.99 for most of the 30 days before, so the true discount is 16.7%. `trend_slope` over the price history shows the price rising just before the "sale", which is how a raised-then-cut price shows up in the data. A shirt's "was €39.99" matches its 30-day low and is fine.
- **Arithmetic vs. harmonic average unit price** for make-up sold by weight: €3,808/kg vs. €2,372/kg. The harmonic mean is what you actually pay per kg if you spend the same money on each product.
- **Selling above the UVP is legal** (a dress at 14.3% over), unlike selling above an Indian MRP.
- VAT is carved out of the gross price, so net + VAT = gross on every line.

Sources and simplifications:

- VAT 19% for clothing and cosmetics (UStG §12(1)), with no price slab.
- Unit price (Grundpreis) per 1 kg or 1 l, PAngV §4 and §5. The per-100 g option was removed on 28.05.2022. Goods under 10 g or 10 ml are exempt (§4(3) no. 1), which is why the 3.5 g lipsticks have none.
- Price reductions must be advertised against the lowest price of the previous 30 days, PAngV §11, which implements the EU Omnibus Directive (2019/2161).
- Simplified: the sale date stands in for the date the reduction started, and stepwise reductions (§11(2)) are not modelled.

## The functions

What each retail aggregate does, its plain-SQL equivalent, and which ones are not worth writing are in the main README, under [The functions](../README.md#the-functions) and [When to write a custom aggregate, and when not to](../README.md#when-to-write-a-custom-aggregate-and-when-not-to).
