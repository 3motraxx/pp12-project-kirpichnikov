CREATE SCHEMA IF NOT EXISTS analytics;

CREATE TABLE IF NOT EXISTS analytics.sessions_analytics (
    session_id      BIGINT PRIMARY KEY,
    user_id         BIGINT NOT NULL,
    session_start   TIMESTAMP NOT NULL,
    device_type     TEXT NOT NULL,
    traffic_source  TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS analytics.models_analytics (
    model_id    BIGINT PRIMARY KEY,
    model_name  TEXT NOT NULL,
    category    TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS analytics.orders_analytics (
    order_id          BIGINT PRIMARY KEY,
    user_id           BIGINT NOT NULL,
    session_id        BIGINT NOT NULL REFERENCES analytics.sessions_analytics(session_id),
    order_date        TIMESTAMP NOT NULL,
    status            TEXT NOT NULL,
    discount_percent  NUMERIC(5,2) NOT NULL
);

CREATE TABLE IF NOT EXISTS analytics.order_items_analytics (
    order_item_id  BIGINT PRIMARY KEY,
    order_id       BIGINT NOT NULL REFERENCES analytics.orders_analytics(order_id),
    model_id       BIGINT NOT NULL REFERENCES analytics.models_analytics(model_id),
    quantity       INTEGER NOT NULL CHECK (quantity > 0),
    unit_price     NUMERIC(12,2) NOT NULL CHECK (unit_price >= 0)
);

CREATE INDEX IF NOT EXISTS ix_sessions_user_time
    ON analytics.sessions_analytics(user_id, session_start, session_id);
CREATE INDEX IF NOT EXISTS ix_orders_user_date
    ON analytics.orders_analytics(user_id, order_date, order_id);
CREATE INDEX IF NOT EXISTS ix_orders_period_status
    ON analytics.orders_analytics(order_date, status);
CREATE INDEX IF NOT EXISTS ix_items_order
    ON analytics.order_items_analytics(order_id);
CREATE INDEX IF NOT EXISTS ix_items_model
    ON analytics.order_items_analytics(model_id);


SELECT 'sessions_analytics' AS table_name, COUNT(*) AS row_count FROM analytics.sessions_analytics
UNION ALL SELECT 'models_analytics', COUNT(*) FROM analytics.models_analytics
UNION ALL SELECT 'orders_analytics', COUNT(*) FROM analytics.orders_analytics
UNION ALL SELECT 'order_items_analytics', COUNT(*) FROM analytics.order_items_analytics;


WITH visitors AS (
    SELECT device_type, COUNT(DISTINCT user_id) AS unique_visitors
    FROM analytics.sessions_analytics
    WHERE session_start >= TIMESTAMP '2026-01-01 00:00:00'
      AND session_start <  TIMESTAMP '2026-04-01 00:00:00'
    GROUP BY device_type
), buyers AS (
    SELECT s.device_type, COUNT(DISTINCT o.user_id) AS unique_buyers
    FROM analytics.orders_analytics o
    JOIN analytics.sessions_analytics s ON s.session_id = o.session_id
    WHERE o.status = 'completed'
      AND o.order_date >= TIMESTAMP '2026-01-01 00:00:00'
      AND o.order_date <  TIMESTAMP '2026-04-01 00:00:00'
    GROUP BY s.device_type
)
SELECT v.device_type, COALESCE(b.unique_buyers, 0) AS unique_buyers,
       v.unique_visitors,
       ROUND(100.0 * COALESCE(b.unique_buyers, 0) / NULLIF(v.unique_visitors, 0), 2) AS conversion_percent
FROM visitors v
LEFT JOIN buyers b USING (device_type)
ORDER BY v.device_type;


WITH first_sessions AS (
    SELECT DISTINCT ON (user_id) user_id, session_start AS first_session_start, session_id AS first_session_id
    FROM analytics.sessions_analytics
    ORDER BY user_id, session_start, session_id
), first_completed_orders AS (
    SELECT DISTINCT ON (user_id) user_id, order_id, order_date, session_id, status
    FROM analytics.orders_analytics
    WHERE status = 'completed'
    ORDER BY user_id, order_date, order_id
), intervals AS (
    SELECT o.user_id, o.order_id, s.first_session_id, s.first_session_start,
           o.order_date,
           EXTRACT(EPOCH FROM (o.order_date - s.first_session_start)) / 60.0 AS minutes_to_purchase
    FROM first_completed_orders o
    JOIN first_sessions s USING (user_id)
    WHERE o.order_date >= TIMESTAMP '2026-01-01 00:00:00'
      AND o.order_date <  TIMESTAMP '2026-04-01 00:00:00'
)
SELECT
       ROUND((
           SELECT PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY minutes_to_purchase)
           FROM intervals
           WHERE minutes_to_purchase BETWEEN 0 AND 10080
       )::numeric, 2) AS median_minutes,
       COUNT(*) FILTER (WHERE minutes_to_purchase BETWEEN 0 AND 10080) AS sample_size,
       COUNT(*) FILTER (WHERE minutes_to_purchase < 0 OR minutes_to_purchase > 10080 OR minutes_to_purchase IS NULL) AS excluded_count
FROM intervals;


WITH first_sessions AS (
    SELECT DISTINCT ON (user_id) user_id, session_start AS first_session_start, session_id AS first_session_id
    FROM analytics.sessions_analytics ORDER BY user_id, session_start, session_id
), first_completed_orders AS (
    SELECT DISTINCT ON (user_id) user_id, order_id, order_date
    FROM analytics.orders_analytics WHERE status = 'completed'
    ORDER BY user_id, order_date, order_id
)
SELECT o.user_id, o.order_id, s.first_session_id, s.first_session_start, o.order_date,
       ROUND((EXTRACT(EPOCH FROM (o.order_date - s.first_session_start)) / 60.0)::numeric, 2) AS minutes_to_purchase,
       (o.order_date - s.first_session_start BETWEEN INTERVAL '0 minutes' AND INTERVAL '10080 minutes') AS included_in_sample
FROM first_completed_orders o JOIN first_sessions s USING (user_id)
WHERE o.order_date >= TIMESTAMP '2026-01-01 00:00:00'
  AND o.order_date <  TIMESTAMP '2026-04-01 00:00:00'
ORDER BY o.order_date, o.user_id;


WITH first_sessions AS (
    SELECT DISTINCT ON (user_id) user_id, session_start, session_id, traffic_source
    FROM analytics.sessions_analytics
    ORDER BY user_id, session_start, session_id
), january_cohort AS (
    SELECT user_id, traffic_source
    FROM first_sessions
    WHERE session_start >= TIMESTAMP '2026-01-01 00:00:00'
      AND session_start <  TIMESTAMP '2026-02-01 00:00:00'
), february_users AS (
    SELECT DISTINCT user_id
    FROM analytics.sessions_analytics
    WHERE session_start >= TIMESTAMP '2026-02-01 00:00:00'
      AND session_start <  TIMESTAMP '2026-03-01 00:00:00'
)
SELECT c.traffic_source,
       COUNT(DISTINCT c.user_id) AS cohort_size,
       COUNT(DISTINCT c.user_id) FILTER (WHERE f.user_id IS NOT NULL) AS returned_users,
       ROUND(100.0 * COUNT(DISTINCT c.user_id) FILTER (WHERE f.user_id IS NOT NULL)
             / NULLIF(COUNT(DISTINCT c.user_id), 0), 2) AS retention_percent
FROM january_cohort c
LEFT JOIN february_users f USING (user_id)
GROUP BY c.traffic_source
ORDER BY c.traffic_source;


WITH order_lines AS (
    SELECT oi.order_id,
           oi.quantity * oi.unit_price * (1 - o.discount_percent / 100.0) AS line_total
    FROM analytics.orders_analytics o
    JOIN analytics.order_items_analytics oi ON oi.order_id = o.order_id
    WHERE o.status = 'completed'
      AND o.order_date >= TIMESTAMP '2026-01-01 00:00:00'
      AND o.order_date <  TIMESTAMP '2026-04-01 00:00:00'
), order_totals AS (
    SELECT order_id, SUM(line_total) AS order_total
    FROM order_lines GROUP BY order_id
), quartiles AS (
    SELECT PERCENTILE_CONT(0.25) WITHIN GROUP (ORDER BY order_total) AS q1,
           PERCENTILE_CONT(0.75) WITHIN GROUP (ORDER BY order_total) AS q3
    FROM order_totals
), bounds AS (
    SELECT q1, q3, q3 - q1 AS iqr,
           q1 - 1.5 * (q3 - q1) AS lower_bound,
           q3 + 1.5 * (q3 - q1) AS upper_bound
    FROM quartiles
)
SELECT COUNT(*) FILTER (WHERE t.order_total BETWEEN b.lower_bound AND b.upper_bound) AS orders_without_outliers,
       COUNT(*) AS all_completed_orders,
       ROUND(b.q1::numeric, 2) AS q1,
       ROUND(b.q3::numeric, 2) AS q3,
       ROUND(b.iqr::numeric, 2) AS iqr,
       ROUND(b.lower_bound::numeric, 2) AS lower_bound,
       ROUND(b.upper_bound::numeric, 2) AS upper_bound
FROM order_totals t CROSS JOIN bounds b
GROUP BY b.q1, b.q3, b.iqr, b.lower_bound, b.upper_bound;


WITH order_totals AS (
    SELECT o.order_id,
           SUM(oi.quantity * oi.unit_price * (1 - o.discount_percent / 100.0)) AS order_total
    FROM analytics.orders_analytics o
    JOIN analytics.order_items_analytics oi ON oi.order_id = o.order_id
    WHERE o.status = 'completed'
      AND o.order_date >= TIMESTAMP '2026-01-01 00:00:00'
      AND o.order_date <  TIMESTAMP '2026-04-01 00:00:00'
    GROUP BY o.order_id
), b AS (
    SELECT PERCENTILE_CONT(0.25) WITHIN GROUP (ORDER BY order_total) AS q1,
           PERCENTILE_CONT(0.75) WITHIN GROUP (ORDER BY order_total) AS q3
    FROM order_totals
), limits AS (SELECT q1 - 1.5*(q3-q1) AS lo, q3 + 1.5*(q3-q1) AS hi FROM b)
SELECT t.order_id, ROUND(t.order_total::numeric, 2) AS order_total,
       (t.order_total BETWEEN l.lo AND l.hi) AS without_outlier
FROM order_totals t CROSS JOIN limits l
ORDER BY t.order_id;


SELECT ROUND(CORR(o.discount_percent::double precision, oi.quantity::double precision)::numeric, 3) AS pearson_correlation,
       COUNT(*) AS sample_rows
FROM analytics.orders_analytics o
JOIN analytics.order_items_analytics oi ON oi.order_id = o.order_id
WHERE o.status = 'completed'
  AND o.order_date >= TIMESTAMP '2026-01-01 00:00:00'
  AND o.order_date <  TIMESTAMP '2026-04-01 00:00:00';


SELECT m.category, SUM(oi.quantity) AS quantity_sum
FROM analytics.orders_analytics o
JOIN analytics.order_items_analytics oi ON oi.order_id = o.order_id
JOIN analytics.models_analytics m ON m.model_id = oi.model_id
WHERE o.status = 'completed'
  AND o.order_date >= TIMESTAMP '2026-01-01 00:00:00'
  AND o.order_date <  TIMESTAMP '2026-04-01 00:00:00'
GROUP BY m.category
ORDER BY quantity_sum DESC, m.category;


WITH order_totals AS (
    SELECT o.order_id,
           SUM(oi.quantity * oi.unit_price * (1 - o.discount_percent / 100.0)) AS order_total
    FROM analytics.orders_analytics o
    JOIN analytics.order_items_analytics oi ON oi.order_id = o.order_id
    WHERE o.status = 'completed'
      AND o.order_date >= TIMESTAMP '2026-01-01 00:00:00'
      AND o.order_date <  TIMESTAMP '2026-04-01 00:00:00'
    GROUP BY o.order_id
)
SELECT ROUND(AVG(order_total)::numeric, 2) AS average_check,
       COUNT(*) AS completed_orders
FROM order_totals;
