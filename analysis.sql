-- Zippto Night Owl | DuckDB SQL
-- Run from the project root with DuckDB:
--   duckdb < analysis.sql
-- Source definitions follow questions.md exactly.

CREATE OR REPLACE VIEW raw_orders AS
SELECT * FROM read_csv_auto('data/orders.csv', header=true);

CREATE OR REPLACE VIEW normalized_orders AS
SELECT
    *,
    CASE
      WHEN ends_with(CAST(created_at AS VARCHAR), 'Z')
        THEN timezone('Asia/Kolkata', CAST(created_at AS TIMESTAMPTZ))
      ELSE CAST(created_at AS TIMESTAMP)
    END AS created_ist,
    CASE lower(trim(city))
      WHEN 'bengaluru' THEN 'Bengaluru'
      WHEN 'bangalore' THEN 'Bengaluru'
      WHEN 'blr' THEN 'Bengaluru'
      WHEN 'mumbai' THEN 'Mumbai'
      WHEN 'bombay' THEN 'Mumbai'
      WHEN 'gurugram' THEN 'Gurugram'
      WHEN 'gurgaon' THEN 'Gurugram'
      WHEN 'hyderabad' THEN 'Hyderabad'
      WHEN 'hyd' THEN 'Hyderabad'
      ELSE 'UNKNOWN'
    END AS city_clean,
    regexp_replace(order_id, '-R$', '') AS base_order_id
FROM raw_orders;

CREATE OR REPLACE VIEW deduped_orders AS
SELECT * EXCLUDE (rn)
FROM (
    SELECT *, row_number() OVER (PARTITION BY order_id ORDER BY source_system) AS rn
    FROM normalized_orders
)
WHERE rn = 1;

CREATE OR REPLACE VIEW delivered_orders AS
SELECT * FROM deduped_orders
WHERE status = 'DELIVERED' AND NOT is_test;

CREATE OR REPLACE VIEW refund_rows AS
SELECT * FROM deduped_orders
WHERE status = 'REFUNDED' AND NOT is_test;

CREATE OR REPLACE VIEW since_launch_orders AS
SELECT *, CASE WHEN hour(created_ist) < 4 THEN 'Night' ELSE 'Day' END AS period
FROM delivered_orders
WHERE created_ist >= TIMESTAMP '2026-09-28 00:00:00';

CREATE OR REPLACE VIEW since_launch_refunds AS
SELECT
    r.*,
    d.created_ist AS order_created_ist,
    d.city_clean AS order_city,
    CASE WHEN hour(d.created_ist) < 4 THEN 'Night' ELSE 'Day' END AS period
FROM refund_rows r
JOIN delivered_orders d
  ON r.base_order_id = d.order_id
WHERE d.created_ist >= TIMESTAMP '2026-09-28 00:00:00';

-- Q1. Clean delivered orders, all 16 weeks.
SELECT count(*) AS clean_delivered_orders FROM delivered_orders;

-- Q2. Net GMV by city since launch, ranked.
SELECT city_clean AS city,
       sum(gmv) + coalesce((
         SELECT sum(r.gmv) FROM since_launch_refunds r
         WHERE r.order_city = d.city_clean
       ), 0) AS net_gmv_inr
FROM since_launch_orders d
GROUP BY city_clean
ORDER BY net_gmv_inr DESC;

-- Q3. Share of since-launch delivered orders that are night orders.
SELECT
  100.0 * count(*) FILTER (WHERE period = 'Night') / count(*) AS night_order_share_pct
FROM since_launch_orders;

-- Q4. Average GMV order value, night vs day.
SELECT period, avg(gmv) AS average_order_value_inr
FROM since_launch_orders
GROUP BY period ORDER BY period;

-- Q5. On-time delivery percentage, night vs day.
SELECT period,
       100.0 * avg(CASE WHEN delivered_minutes <= promised_minutes THEN 1 ELSE 0 END)
         AS on_time_pct
FROM since_launch_orders
GROUP BY period ORDER BY period;

-- Common finance view: refunds reduce goods-margin revenue; delivery fee remains
-- the delivered order's fee. Night store costs are allocated across every
-- enabled store-night in the 56-day post-launch window, including zero-order nights.
CREATE OR REPLACE VIEW finance_orders AS
SELECT
  d.*,
  coalesce(r.refund_gmv, 0) AS refund_gmv,
  0.22 * (d.gmv - d.discount) + d.delivery_fee
      + 0.22 * coalesce(r.refund_gmv, 0) AS net_revenue,
  rc.rider_cost_per_order + 7.0 AS rider_and_packaging_cost
FROM since_launch_orders d
LEFT JOIN (
  SELECT base_order_id, sum(gmv) AS refund_gmv
  FROM since_launch_refunds GROUP BY base_order_id
) r ON d.order_id = r.base_order_id
JOIN read_csv_auto('data/cost_rider_by_hour.csv', header=true) rc
  ON hour(d.created_ist) = rc.hour;

CREATE OR REPLACE VIEW enabled_store_nights AS
SELECT s.store_id, s.city,
       calendar.night_date
FROM read_csv_auto('data/stores.csv', header=true) s
CROSS JOIN (
  SELECT CAST(unnest(generate_series(
    DATE '2026-09-28',
    (SELECT max(created_ist::DATE) FROM since_launch_orders),
    INTERVAL 1 DAY
  )) AS DATE) AS night_date
) calendar
WHERE s.night_enabled = true;

-- Q6. Contribution margin per order, including all enabled store-night costs.
WITH fixed AS (
  SELECT count(*) * 2300.0 AS night_store_fixed_cost
  FROM enabled_store_nights
),
period_totals AS (
  SELECT period, count(*) AS orders,
         sum(net_revenue) AS net_revenue,
         sum(rider_and_packaging_cost) AS variable_cost
  FROM finance_orders GROUP BY period
)
SELECT p.period,
       (p.net_revenue - p.variable_cost
        - CASE WHEN p.period = 'Night' THEN f.night_store_fixed_cost ELSE 0 END)
        / p.orders AS contribution_margin_per_order_inr
FROM period_totals p CROSS JOIN fixed f
ORDER BY p.period;

-- Q7. City with the most negative contribution margin per night order.
WITH city_night AS (
  SELECT city_clean AS city, count(*) AS orders,
         sum(net_revenue) AS net_revenue,
         sum(rider_and_packaging_cost) AS variable_cost
  FROM finance_orders WHERE period = 'Night'
  GROUP BY city_clean
),
city_fixed AS (
  SELECT city, count(*) * 2300.0 AS fixed_cost
  FROM enabled_store_nights GROUP BY city
)
SELECT n.city,
       (n.net_revenue - n.variable_cost - coalesce(f.fixed_cost, 0))
          / n.orders AS contribution_margin_per_night_order_inr
FROM city_night n
LEFT JOIN city_fixed f USING (city)
ORDER BY contribution_margin_per_night_order_inr ASC
LIMIT 1;

-- Q8. Night repeat rate: customers with >=2 night orders / customers with >=1.
WITH customer_nights AS (
  SELECT customer_id, count(*) AS night_orders
  FROM since_launch_orders WHERE period = 'Night'
  GROUP BY customer_id
)
SELECT
  count(*) FILTER (WHERE night_orders >= 2) AS repeat_night_customers,
  count(*) AS night_customers,
  100.0 * count(*) FILTER (WHERE night_orders >= 2) / count(*) AS night_repeat_rate_pct
FROM customer_nights;

-- Q9. Refunded GMV as a percentage of delivered GMV, night vs day.
WITH refund_by_order AS (
  SELECT base_order_id, sum(gmv) AS refund_gmv
  FROM since_launch_refunds GROUP BY base_order_id
)
SELECT d.period,
       100.0 * -coalesce(sum(r.refund_gmv), 0) / sum(d.gmv) AS refund_rate_pct
FROM since_launch_orders d
LEFT JOIN refund_by_order r ON r.base_order_id = d.order_id
GROUP BY d.period;

-- Q10. Duplicate order rows removed.
SELECT count(*) - count(DISTINCT order_id) AS duplicate_order_rows_removed
FROM raw_orders;

-- Q11. Raw rows with UTC-stamped timestamps (Z suffix).
SELECT count(*) AS raw_utc_timestamp_rows
FROM raw_orders WHERE ends_with(CAST(created_at AS VARCHAR), 'Z');

-- Q12. Night orders per assigned user and lift, using every assigned user.
WITH per_customer AS (
  SELECT e.customer_id, e.experiment_group,
         count(o.order_id) AS night_orders
  FROM read_csv_auto('data/experiment_assignment.csv', header=true) e
  LEFT JOIN since_launch_orders o
    ON e.customer_id = o.customer_id AND o.period = 'Night'
  GROUP BY e.customer_id, e.experiment_group
),
group_summary AS (
  SELECT experiment_group, count(*) AS assigned_users,
         sum(night_orders) AS night_orders,
         sum(night_orders) * 1.0 / count(*) AS night_orders_per_assigned_user
  FROM per_customer GROUP BY experiment_group
)
SELECT *,
       100.0 * (
         max(night_orders_per_assigned_user) FILTER (WHERE experiment_group='free_delivery')
         / max(night_orders_per_assigned_user) FILTER (WHERE experiment_group='control') - 1
       ) AS free_delivery_lift_pct
FROM group_summary
ORDER BY experiment_group;
