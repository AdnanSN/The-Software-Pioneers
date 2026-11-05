-- real_data/left_join_bug.sql
-- A MariaDB bug we hit on the CO2 data: a stored aggregate whose argument divides by a column
-- of a LEFT JOINed table fails with "Division by 0" when the LAST row of a group has no match,
-- even though that row's column is NULL and NULL / anything is NULL. A built-in aggregate on the
-- same expression is fine, and so is the stored aggregate when the unmatched row is not last.
--
-- What the cases below suggest: after the group's last row, while FETCH GROUP NEXT ROW finds no
-- more rows, the server evaluates the argument once more on the unmatched row, with the
-- joined column read as 0 instead of NULL. So IF(c.v IS NULL, ...) and COALESCE(c.v, 1) do not
-- help, while NULLIF(c.v, 0) does. In the default sql_mode (STRICT_TRANS_TABLES and
-- ERROR_FOR_DIVISION_BY_ZERO) that division is an error; without strict mode the result is
-- right and no warning is left behind.
--
-- This script records what happens instead of stopping at the error, so it runs on every
-- version in CI. Seen on MariaDB 10.6, 11.4 and 12.3 (see the README for the exact versions).

CREATE DATABASE IF NOT EXISTS left_join_bug;
USE left_join_bug;

CREATE OR REPLACE TABLE a (k INT PRIMARY KEY, v DECIMAL(6,2) NOT NULL);
INSERT INTO a VALUES (1, 10), (2, 20);

-- The smallest stored aggregate there is: counts the non-NULL values, like COUNT(x).
DROP FUNCTION IF EXISTS agg_count;
DELIMITER //
CREATE AGGREGATE FUNCTION agg_count(x DOUBLE) RETURNS INT
  DETERMINISTIC
BEGIN
  DECLARE n INT DEFAULT 0;
  DECLARE CONTINUE HANDLER FOR NOT FOUND RETURN n;
  LOOP
    FETCH GROUP NEXT ROW;
    IF x IS NOT NULL THEN
      SET n = n + 1;
    END IF;
  END LOOP;
END //

-- Runs one query and records its single value, or the error it raised.
CREATE OR REPLACE PROCEDURE try_case(label VARCHAR(100), query TEXT)
BEGIN
  DECLARE failed BOOLEAN DEFAULT FALSE;
  DECLARE CONTINUE HANDLER FOR SQLEXCEPTION
  BEGIN
    GET DIAGNOSTICS CONDITION 1 @err_no = MYSQL_ERRNO, @err_text = MESSAGE_TEXT;
    INSERT INTO cases (label, result) VALUES (label, CONCAT('ERROR ', @err_no, ': ', @err_text));
    SET failed = TRUE;
  END;
  SET @case_sql = CONCAT('SET @case_value = (', query, ')');
  PREPARE stmt FROM @case_sql;
  EXECUTE stmt;
  DEALLOCATE PREPARE stmt;
  IF NOT failed THEN
    INSERT INTO cases (label, result) VALUES (label, @case_value);
  END IF;
END //
DELIMITER ;

CREATE OR REPLACE TEMPORARY TABLE cases (
  id     INT AUTO_INCREMENT PRIMARY KEY,
  label  VARCHAR(100) NOT NULL,
  result VARCHAR(200) NULL
);

-- Row k = 1 is matched (10 / 20); row k = 2 is unmatched, so c.v is NULL there. Right answer: 1.
CALL try_case('built-in COUNT(b.v / c.v), unmatched row last',
  'SELECT COUNT(b.v / c.v) FROM a b LEFT JOIN a c ON c.k = b.k + 1');
CALL try_case('agg_count(b.v / c.v), unmatched row last',
  'SELECT agg_count(b.v / c.v) FROM a b LEFT JOIN a c ON c.k = b.k + 1');
CALL try_case('agg_count(b.v / c.v), unmatched row first',
  'SELECT agg_count(b.v / c.v) FROM a b LEFT JOIN a c ON c.k = b.k - 1');
CALL try_case('agg_count(IF(c.v IS NULL, NULL, b.v / c.v))',
  'SELECT agg_count(IF(c.v IS NULL, NULL, b.v / c.v)) FROM a b LEFT JOIN a c ON c.k = b.k + 1');
CALL try_case('agg_count(b.v / COALESCE(c.v, 1))',
  'SELECT agg_count(b.v / COALESCE(c.v, 1)) FROM a b LEFT JOIN a c ON c.k = b.k + 1');
CALL try_case('agg_count(b.v / NULLIF(c.v, 0)), the workaround',
  'SELECT agg_count(b.v / NULLIF(c.v, 0)) FROM a b LEFT JOIN a c ON c.k = b.k + 1');
CALL try_case('agg_count(c.v), no division',
  'SELECT agg_count(c.v) FROM a b LEFT JOIN a c ON c.k = b.k + 1');

SELECT VERSION() AS version, label AS `case`, result FROM cases ORDER BY id;

-- Only the parts that must hold whether or not the bug is fixed are checked.
SELECT 'built-in COUNT gives 1' AS test,
       (SELECT result FROM cases WHERE label LIKE 'built-in%') = '1' AS pass
UNION ALL
SELECT 'the NULLIF workaround gives 1, like the built-in',
       (SELECT result FROM cases WHERE label LIKE '%the workaround') = '1'
UNION ALL
SELECT 'every other case gives 1 or fails with Division by 0, nothing else',
       (SELECT COUNT(*) FROM cases WHERE result = '1' OR result LIKE 'ERROR 1365:%') = 7;

DROP PROCEDURE try_case;
