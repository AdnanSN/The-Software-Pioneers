-- real_data/co2_mauna_loa.sql
-- The custom aggregates on real data: NOAA's daily CO2 record from Mauna Loa, Hawaii,
-- 16,022 days from May 1974 to November 2026 (loaded by real_data/co2_load.sql, which names the
-- source files). Needs core/ and retail/ installed first; run_all.sql does both, in order.
--
--   1. Per-decade summary in one GROUP BY: median level, rise per year, relative growth
--   2. The same numbers without the custom aggregates, checked to agree, and checked against
--      NOAA's own published annual increases
--   3. Precision: the textbook slope formula against trend_slope on 627 real monthly slopes

USE co2_real;

-- ---------------------------------------------------------------------------
-- 1. Per-decade summary
-- ---------------------------------------------------------------------------

-- yoy pairs each day with the same calendar day one year earlier, when both were measured.
-- The ratio of the two cancels the seasonal cycle, so geo_mean of the ratios is the average
-- yearly growth factor. NULLIF(p.ppm, 0) never changes a value (ppm is never 0), but without it
-- the query fails with "Division by 0" on MariaDB: see real_data/left_join_bug.sql.
CREATE OR REPLACE VIEW yoy AS
SELECT d.day, d.ppm / NULLIF(p.ppm, 0) AS ratio
  FROM co2_daily d
  JOIN co2_daily p ON p.day = d.day - INTERVAL 1 YEAR;

-- trend_slope takes x = TO_DAYS(day), so its slope is ppm per day; * 365.25 makes it per year.
CREATE OR REPLACE TEMPORARY TABLE decade_with AS
SELECT FLOOR(YEAR(c.day) / 10) * 10                               AS decade,
       COUNT(*)                                                   AS days,
       MIN(c.day)                                                 AS first_day,
       MAX(c.day)                                                 AS last_day,
       capstone_agg.percentile(c.ppm, 0.5)                        AS median_ppm,
       retail_agg.trend_slope(TO_DAYS(c.day), c.ppm) * 365.25     AS ppm_per_year,
       (capstone_agg.geo_mean(y.ratio) - 1) * 100                 AS growth_pct_per_year
FROM co2_daily c
LEFT JOIN yoy y USING (day)
GROUP BY decade;

SELECT CONCAT(decade, 's') AS decade, days, first_day, last_day,
       ROUND(median_ppm, 2)          AS median_ppm,
       ROUND(ppm_per_year, 2)        AS ppm_per_year,
       ROUND(growth_pct_per_year, 3) AS growth_pct_per_year
FROM decade_with
ORDER BY decade;

-- ---------------------------------------------------------------------------
-- 2. The same numbers without the custom aggregates
-- ---------------------------------------------------------------------------

-- PERCENTILE_CONT is a window function, so the median needs its own derived table, and so do
-- the slope and the growth. The slope here is the textbook one-pass formula, but on the exact
-- types: TO_DAYS() is an integer and ppm is DECIMAL(6,2), so MariaDB computes every SUM and
-- product exactly as DECIMAL. Only the final division is done in DOUBLE. That makes it the
-- exact reference for section 3 as well.
CREATE OR REPLACE TEMPORARY TABLE decade_without AS
SELECT s.decade, m.median_ppm, s.ppm_per_year, g.growth_pct_per_year
FROM (SELECT FLOOR(YEAR(day) / 10) * 10 AS decade,
             CAST(COUNT(*) * SUM(TO_DAYS(day) * ppm) - SUM(TO_DAYS(day)) * SUM(ppm) AS DOUBLE)
             / CAST(COUNT(*) * SUM(TO_DAYS(day) * TO_DAYS(day))
                    - SUM(TO_DAYS(day)) * SUM(TO_DAYS(day)) AS DOUBLE) * 365.25 AS ppm_per_year
        FROM co2_daily
       GROUP BY decade) AS s
JOIN (SELECT DISTINCT FLOOR(YEAR(day) / 10) * 10 AS decade,
             PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY ppm)
               OVER (PARTITION BY FLOOR(YEAR(day) / 10) * 10) AS median_ppm
        FROM co2_daily) AS m USING (decade)
JOIN (SELECT FLOOR(YEAR(day) / 10) * 10 AS decade,
             (EXP(AVG(LN(ratio))) - 1) * 100 AS growth_pct_per_year  -- safe here: no ratio is <= 0
        FROM yoy
       GROUP BY decade) AS g USING (decade);

-- NOAA's own decade averages of its annual increase (1 January to 31 December of each year),
-- for the four complete decades. NOAA measures the rise differently, from monthly means around
-- each new year, so the two methods agree only approximately.
CREATE OR REPLACE TEMPORARY TABLE decade_noaa AS
SELECT FLOOR(year / 10) * 10 AS decade, AVG(ppm_per_year) AS noaa_ppm_per_year
  FROM noaa_annual_increase
 WHERE year BETWEEN 1980 AND 2019
 GROUP BY decade;

SELECT CONCAT(w.decade, 's') AS decade,
       ROUND(w.ppm_per_year, 3)      AS trend_slope_ppm_per_year,
       ROUND(n.noaa_ppm_per_year, 3) AS noaa_ppm_per_year,
       ROUND(w.ppm_per_year - n.noaa_ppm_per_year, 3) AS difference
FROM decade_with w
JOIN decade_noaa n USING (decade)
ORDER BY w.decade;

-- Self-checks: every row must show pass = 1.
SELECT 'median = PERCENTILE_CONT in every decade' AS test,
       COUNT(*) = 6 AND MAX(ABS(w.median_ppm - o.median_ppm)) < 1e-9 AS pass
  FROM decade_with w JOIN decade_without o USING (decade)
UNION ALL
SELECT 'trend_slope = exact DECIMAL slope in every decade (1e-9 relative)',
       COUNT(*) = 6 AND MAX(ABS(w.ppm_per_year - o.ppm_per_year) / ABS(o.ppm_per_year)) < 1e-9
  FROM decade_with w JOIN decade_without o USING (decade)
UNION ALL
SELECT 'geo_mean = EXP(AVG(LN(ratio))) in every decade',
       COUNT(*) = 6 AND MAX(ABS(w.growth_pct_per_year - o.growth_pct_per_year)) < 1e-9
  FROM decade_with w JOIN decade_without o USING (decade)
UNION ALL
SELECT 'rise per year within 0.1 ppm of NOAA''s figure, 1980s to 2010s',
       COUNT(*) = 4 AND MAX(ABS(w.ppm_per_year - n.noaa_ppm_per_year)) < 0.1
  FROM decade_with w JOIN decade_noaa n USING (decade)
UNION ALL
SELECT 'CO2 rose at least 1.4 times as fast in the 2010s as in the 1980s',
       MAX(IF(decade = 2010, ppm_per_year, NULL)) >= 1.4 * MAX(IF(decade = 1980, ppm_per_year, NULL))
  FROM decade_with
UNION ALL
SELECT 'the rise slowed in the 1990s, so it did not speed up every decade',
       MAX(IF(decade = 1990, ppm_per_year, NULL)) < MAX(IF(decade = 1980, ppm_per_year, NULL))
  FROM decade_with;

-- ---------------------------------------------------------------------------
-- 3. Precision on real data: the slope within each month
-- ---------------------------------------------------------------------------

-- Within one month, x varies by about 30 days but sits near 720,000 (TO_DAYS) or 2000 (NOAA's
-- decimal year), which is where the textbook formula loses digits: it subtracts two huge, nearly
-- equal sums. The slope inside a month is the seasonal cycle, from about -68 ppm/year in early
-- summer to +41 in autumn. Months with fewer than 10 measured days are left out.
--
--   exact            textbook formula on the exact types, as in section 2
--   trend_slope      the custom aggregate, which works in DOUBLE throughout
--   two passes       the window-AVG version from benchmark/with_vs_without.sql, in DOUBLE
--   textbook DOUBLE  the textbook formula once ppm is a DOUBLE (as in any DOUBLE column)
--   textbook years   the textbook formula on NOAA's decimal_year column, a DOUBLE like 2015.3781
--                    (its exact reference uses the same 4-decimal values as DECIMAL)
CREATE OR REPLACE TEMPORARY TABLE month_slopes AS
WITH m AS (
  SELECT DATE_FORMAT(day, '%Y-%m') AS month, TO_DAYS(day) AS x, ppm, CAST(ppm AS DOUBLE) AS y,
         decimal_year AS t, CAST(decimal_year AS DECIMAL(9,4)) AS t_exact
    FROM co2_daily
), centred AS (
  SELECT m.*, AVG(x) OVER w AS mean_x, AVG(y) OVER w AS mean_y
    FROM m WINDOW w AS (PARTITION BY month)
)
SELECT month, COUNT(*) AS n,
       CAST(COUNT(*) * SUM(x * ppm) - SUM(x) * SUM(ppm) AS DOUBLE)
       / CAST(COUNT(*) * SUM(x * x) - SUM(x) * SUM(x) AS DOUBLE) * 365.25           AS exact_days,
       retail_agg.trend_slope(x, y) * 365.25                                       AS trend_slope_days,
       SUM((x - mean_x) * (y - mean_y)) / SUM((x - mean_x) * (x - mean_x)) * 365.25 AS two_pass_days,
       (COUNT(*) * SUM(x * y) - SUM(x) * SUM(y))
       / (COUNT(*) * SUM(x * x) - SUM(x) * SUM(x)) * 365.25                         AS textbook_days,
       CAST(COUNT(*) * SUM(t_exact * ppm) - SUM(t_exact) * SUM(ppm) AS DOUBLE)
       / CAST(COUNT(*) * SUM(t_exact * t_exact) - SUM(t_exact) * SUM(t_exact) AS DOUBLE) AS exact_years,
       retail_agg.trend_slope(t, y)                                                AS trend_slope_years,
       (COUNT(*) * SUM(t * y) - SUM(t) * SUM(y))
       / (COUNT(*) * SUM(t * t) - SUM(t) * SUM(t))                                 AS textbook_years
FROM centred
GROUP BY month
HAVING COUNT(*) >= 10;

-- Largest error over all months, in ppm per year (as text, so tiny numbers print in full).
SELECT 'trend_slope, x = day number' AS method, COUNT(*) AS months,
       CAST(MAX(ABS(trend_slope_days - exact_days)) AS CHAR) AS max_error_ppm_per_year
  FROM month_slopes
UNION ALL
SELECT 'two passes, x = day number', COUNT(*), CAST(MAX(ABS(two_pass_days - exact_days)) AS CHAR)
  FROM month_slopes
UNION ALL
SELECT 'textbook DOUBLE, x = day number', COUNT(*), CAST(MAX(ABS(textbook_days - exact_days)) AS CHAR)
  FROM month_slopes
UNION ALL
SELECT 'trend_slope, x = decimal year', COUNT(*), CAST(MAX(ABS(trend_slope_years - exact_years)) AS CHAR)
  FROM month_slopes
UNION ALL
SELECT 'textbook DOUBLE, x = decimal year', COUNT(*), CAST(MAX(ABS(textbook_years - exact_years)) AS CHAR)
  FROM month_slopes;

SELECT 'trend_slope within 1e-8 ppm/year of the exact slope in every month' AS test,
       COUNT(*) > 600
       AND MAX(ABS(trend_slope_days - exact_days)) < 1e-8
       AND MAX(ABS(trend_slope_years - exact_years)) < 1e-8 AS pass
  FROM month_slopes
UNION ALL
SELECT 'textbook formula on DOUBLE decimal years is off by more than 1e-4 ppm/year in some month',
       MAX(ABS(textbook_years - exact_years)) > 1e-4
  FROM month_slopes;
