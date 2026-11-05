-- run_all.sql: installs every function and runs every demo and test, in the right order.
-- Run it from the repository folder:  mariadb -u root -p < run_all.sql
-- The benchmark is separate because it takes about three minutes:
--                                      mariadb -u root -p < benchmark/with_vs_without.sql

-- core/: the four core aggregates, the portfolio_returns demo, and the 28 tests
source core/core_aggregates.sql
source core/tests.sql

-- team/: positive_avg (needs capstone_agg from core/) and agg_sum_squares
source team/positive_avg.sql
source team/sum_squares.sql

-- retail/: the retail aggregates with self-checks, then the two mall examples that use them
source retail/01_retail_aggregates.sql
source retail/02_india_mall.sql
source retail/03_germany_mall.sql

-- real_data/: the same aggregates on NOAA's daily CO2 record from Mauna Loa (needs core/ and retail/)
source real_data/co2_load.sql
source real_data/co2_mauna_loa.sql
-- the MariaDB LEFT JOIN bug the CO2 analysis ran into, as a small repro that never stops the run
source real_data/left_join_bug.sql
