/*
===============================================================================
DDL Script: Create Gold Views - CONSTELLATION SCHEMA (PostgreSQL)
===============================================================================
Script Purpose:
    This script creates views for the Gold layer using CONSTELLATION SCHEMA design.
    Multiple fact tables represent different business processes sharing common dimensions.

    Business Processes:
    1. Sales Orders - Order placement process
    2. Sales Shipments - Order fulfillment process  
    3. Product Lifecycle - Product management process
    4. Customer Activity - Customer engagement process

    Shared Dimensions:
    - dim_customers (enhanced)
    - dim_products (enhanced)
    - dim_date (new)
    - dim_geography (new)

Usage:
    - Query specific business processes or combine for comprehensive analysis
===============================================================================
*/

-- =============================================================================
-- >> Create Shared Dimension: gold.dim_date
-- =============================================================================
DROP VIEW IF EXISTS gold.dim_date;

CREATE VIEW gold.dim_date AS
SELECT
    TO_CHAR(date_value, 'YYYYMMDD')::INT AS date_key,
    date_value AS full_date,
    EXTRACT(YEAR FROM date_value) AS year,
    EXTRACT(QUARTER FROM date_value) AS quarter,
    EXTRACT(MONTH FROM date_value) AS month,
    TO_CHAR(date_value, 'Month') AS month_name,
    EXTRACT(DAY FROM date_value) AS day,
    EXTRACT(DOW FROM date_value) AS day_of_week,
    TO_CHAR(date_value, 'Day') AS day_name,
    EXTRACT(WEEK FROM date_value) AS week_of_year,
    CASE WHEN EXTRACT(DOW FROM date_value) IN (0,6) THEN TRUE ELSE FALSE END AS is_weekend
FROM (
    SELECT generate_series(
        (SELECT MIN(sls_order_dt) FROM silver.crm_sales_details WHERE sls_order_dt IS NOT NULL),
        (SELECT MAX(COALESCE(sls_due_dt, sls_ship_dt, sls_order_dt)) FROM silver.crm_sales_details) + INTERVAL '1 year',
        '1 day'::interval
    )::DATE AS date_value
) dates;


-- =============================================================================
-- >> Create Shared Dimension: gold.dim_geography  
-- =============================================================================
DROP VIEW IF EXISTS gold.dim_geography;

CREATE VIEW gold.dim_geography AS
SELECT
    ROW_NUMBER() OVER (ORDER BY cntry) AS geography_key,
    cntry AS country,
    CASE 
        WHEN cntry IN ('USA', 'Canada') THEN 'North America'
        WHEN cntry IN ('Germany', 'France', 'UK', 'Italy', 'Spain') THEN 'Europe'
        WHEN cntry IN ('Australia', 'New Zealand') THEN 'Oceania'
        WHEN cntry IN ('Japan', 'China', 'India') THEN 'Asia'
        ELSE 'Other'
    END AS region,
    CASE 
        WHEN cntry IN ('USA', 'Germany', 'France', 'UK', 'Japan', 'Australia') THEN 'Developed'
        ELSE 'Developing'
    END AS market_type
FROM (
    SELECT DISTINCT cntry 
    FROM silver.erp_loc_a101 
    WHERE cntry IS NOT NULL
) unique_countries;


-- =============================================================================
-- >> Create Enhanced Dimension: gold.dim_customers
-- =============================================================================
DROP VIEW IF EXISTS gold.dim_customers;

CREATE VIEW gold.dim_customers AS
SELECT
    ROW_NUMBER() OVER (ORDER BY cst_id) AS customer_key,
    ci.cst_id AS customer_id,
    ci.cst_key AS customer_number,
    ci.cst_firstname AS first_name,
    ci.cst_lastname AS last_name,
    CONCAT(ci.cst_firstname, ' ', ci.cst_lastname) AS full_name,
    geo.geography_key,
    la.cntry AS country,
    geo.region,
    geo.market_type,
    ci.cst_marital_status AS marital_status,
    CASE
        WHEN ci.cst_gndr != 'Unknow' THEN ci.cst_gndr
        ELSE COALESCE(ca.gen, 'Unknown') 
    END AS gender,
    ca.bdate AS birth_date,
    CASE 
        WHEN ca.bdate IS NOT NULL THEN 
            EXTRACT(YEAR FROM AGE(CURRENT_DATE, ca.bdate))
        ELSE NULL
    END AS age,
    CASE 
        WHEN ca.bdate IS NOT NULL AND EXTRACT(YEAR FROM AGE(CURRENT_DATE, ca.bdate)) < 25 THEN 'Young Adult'
        WHEN ca.bdate IS NOT NULL AND EXTRACT(YEAR FROM AGE(CURRENT_DATE, ca.bdate)) BETWEEN 25 AND 45 THEN 'Adult'
        WHEN ca.bdate IS NOT NULL AND EXTRACT(YEAR FROM AGE(CURRENT_DATE, ca.bdate)) BETWEEN 46 AND 65 THEN 'Middle Age'
        WHEN ca.bdate IS NOT NULL AND EXTRACT(YEAR FROM AGE(CURRENT_DATE, ca.bdate)) > 65 THEN 'Senior'
        ELSE 'Unknown'
    END AS age_group,
    ci.cst_create_date AS create_date
FROM
    silver.crm_cust_info AS ci
    LEFT JOIN silver.erp_cust_az12 AS ca ON ci.cst_key = ca.cid
    LEFT JOIN silver.erp_loc_a101 AS la ON ci.cst_key = la.cid
    LEFT JOIN gold.dim_geography AS geo ON la.cntry = geo.country;


-- =============================================================================
-- >> Create Enhanced Dimension: gold.dim_products
-- =============================================================================
DROP VIEW IF EXISTS gold.dim_products;

CREATE VIEW gold.dim_products AS
SELECT
    ROW_NUMBER() OVER (ORDER BY prd_start_dt, pn.sls_prd_key) AS product_key,
    pn.prd_id AS product_id,
    pn.sls_prd_key AS product_number,
    pn.prd_nm AS product_name,  
    pn.cat_id AS category_id,
    pc.cat AS category,
    pc.subcat AS subcategory,
    pc.maintenance AS maintenance_required,
    pn.prd_cost AS product_cost,
    CASE 
        WHEN pn.prd_cost < 500 THEN 'Low Cost'
        WHEN pn.prd_cost BETWEEN 500 AND 1500 THEN 'Medium Cost'
        WHEN pn.prd_cost > 1500 THEN 'High Cost'
        ELSE 'Unknown'
    END AS cost_category,
    pn.prd_line AS product_line,
    pn.prd_start_dt AS start_date,
    pn.prd_end_dt AS end_date,
    CASE 
        WHEN pn.prd_end_dt IS NULL THEN 'Active'
        ELSE 'Discontinued'
    END AS status,
    CASE 
        WHEN pn.prd_end_dt IS NOT NULL THEN 
            pn.prd_end_dt - pn.prd_start_dt
        ELSE CURRENT_DATE - pn.prd_start_dt
    END AS lifecycle_days
FROM
    silver.crm_prd_info AS pn
    LEFT JOIN silver.erp_px_cat_g1v2 AS pc ON pn.cat_id = pc.id;


-- =============================================================================
-- >> CONSTELLATION FACT TABLE 1: gold.fact_sales_orders (Order Placement Process)
-- =============================================================================
DROP VIEW IF EXISTS gold.fact_sales_orders;

CREATE VIEW gold.fact_sales_orders AS
SELECT
    sd.sls_ord_num AS order_number,
    pr.product_key,
    cu.customer_key,
    dd.date_key AS order_date_key,
    ddd.date_key AS due_date_key,
    sd.sls_cust_id AS customer_id,
    sd.sls_order_dt AS order_date,
    sd.sls_due_dt AS due_date,
    sd.sls_sales AS order_amount,
    sd.sls_quantity AS order_quantity, 
    sd.sls_price AS unit_price,
    sd.sls_sales / NULLIF(sd.sls_quantity, 0) AS calculated_unit_price,
    CASE 
        WHEN sd.sls_due_dt IS NOT NULL THEN 
            sd.sls_due_dt - sd.sls_order_dt
        ELSE NULL
    END AS order_to_due_days,
    1 AS order_count
FROM
    silver.crm_sales_details AS sd
    LEFT JOIN gold.dim_products AS pr ON pr.product_number = sd.sls_prd_key
    LEFT JOIN gold.dim_customers AS cu ON cu.customer_id = sd.sls_cust_id
    LEFT JOIN gold.dim_date AS dd ON dd.full_date = sd.sls_order_dt
    LEFT JOIN gold.dim_date AS ddd ON ddd.full_date = sd.sls_due_dt
WHERE sd.sls_order_dt IS NOT NULL;


-- =============================================================================
-- >> CONSTELLATION FACT TABLE 2: gold.fact_sales_shipments (Fulfillment Process)
-- =============================================================================
DROP VIEW IF EXISTS gold.fact_sales_shipments;

CREATE VIEW gold.fact_sales_shipments AS
SELECT
    sd.sls_ord_num AS order_number,
    pr.product_key,
    cu.customer_key,
    dds.date_key AS ship_date_key,
    ddo.date_key AS order_date_key,
    sd.sls_cust_id AS customer_id,
    sd.sls_ship_dt AS ship_date,
    sd.sls_order_dt AS order_date,
    sd.sls_sales AS shipped_amount,
    sd.sls_quantity AS shipped_quantity,
    CASE 
        WHEN sd.sls_ship_dt IS NOT NULL AND sd.sls_order_dt IS NOT NULL THEN 
            sd.sls_ship_dt - sd.sls_order_dt
        ELSE NULL
    END AS order_to_ship_days,
    CASE 
        WHEN sd.sls_ship_dt IS NOT NULL AND sd.sls_due_dt IS NOT NULL THEN 
            sd.sls_due_dt - sd.sls_ship_dt
        ELSE NULL
    END AS ship_to_due_days,
    CASE 
        WHEN sd.sls_ship_dt IS NOT NULL AND sd.sls_due_dt IS NOT NULL THEN 
            CASE WHEN sd.sls_ship_dt <= sd.sls_due_dt THEN 1 ELSE 0 END
        ELSE NULL
    END AS on_time_delivery,
    1 AS shipment_count
FROM
    silver.crm_sales_details AS sd
    LEFT JOIN gold.dim_products AS pr ON pr.product_number = sd.sls_prd_key
    LEFT JOIN gold.dim_customers AS cu ON cu.customer_id = sd.sls_cust_id
    LEFT JOIN gold.dim_date AS dds ON dds.full_date = sd.sls_ship_dt
    LEFT JOIN gold.dim_date AS ddo ON ddo.full_date = sd.sls_order_dt
WHERE sd.sls_ship_dt IS NOT NULL;


-- =============================================================================
-- >> CONSTELLATION FACT TABLE 3: gold.fact_product_lifecycle (Product Management Process)
-- =============================================================================
DROP VIEW IF EXISTS gold.fact_product_lifecycle;

CREATE VIEW gold.fact_product_lifecycle AS
SELECT
    pr.product_key,
    ds.date_key AS start_date_key,
    de.date_key AS end_date_key,
    pr.product_id,
    pr.start_date,
    pr.end_date,
    pr.lifecycle_days,
    pr.product_cost AS launch_cost,
    COUNT(sd.sls_ord_num) AS total_orders,
    COALESCE(SUM(sd.sls_sales), 0) AS total_revenue,
    COALESCE(SUM(sd.sls_quantity), 0) AS total_quantity_sold,
    COUNT(DISTINCT sd.sls_cust_id) AS unique_customers,
    CASE 
        WHEN COUNT(sd.sls_ord_num) > 0 THEN 
            COALESCE(SUM(sd.sls_sales), 0) / pr.lifecycle_days
        ELSE 0
    END AS revenue_per_day,
    1 AS product_count
FROM
    gold.dim_products AS pr
    LEFT JOIN gold.dim_date AS ds ON ds.full_date = pr.start_date
    LEFT JOIN gold.dim_date AS de ON de.full_date = pr.end_date
    LEFT JOIN silver.crm_sales_details AS sd ON sd.sls_prd_key = pr.product_number
GROUP BY pr.product_key, pr.product_id, ds.date_key, de.date_key, pr.start_date, pr.end_date, pr.lifecycle_days, pr.product_cost;


-- =============================================================================
-- >> CONSTELLATION FACT TABLE 4: gold.fact_customer_activity (Customer Engagement Process)
-- =============================================================================
DROP VIEW IF EXISTS gold.fact_customer_activity;

CREATE VIEW gold.fact_customer_activity AS
WITH customer_metrics AS (
    SELECT 
        cu.customer_key,
        cu.customer_id,
        cu.create_date,
        MIN(sd.sls_order_dt) AS first_order_date,
        MAX(sd.sls_order_dt) AS last_order_date,
        COUNT(DISTINCT sd.sls_ord_num) AS total_orders,
        COUNT(DISTINCT sd.sls_prd_key) AS unique_products_purchased,
        SUM(sd.sls_sales) AS lifetime_value,
        SUM(sd.sls_quantity) AS total_items_purchased,
        AVG(sd.sls_sales) AS avg_order_value
    FROM 
        gold.dim_customers AS cu
        LEFT JOIN silver.crm_sales_details AS sd ON cu.customer_id = sd.sls_cust_id
    GROUP BY cu.customer_key, cu.customer_id, cu.create_date
)
SELECT
    cm.customer_key,
    dc.date_key AS registration_date_key,
    dfo.date_key AS first_order_date_key,
    dlo.date_key AS last_order_date_key,
    cm.customer_id,
    cm.create_date AS registration_date,
    cm.first_order_date,
    cm.last_order_date,
    CASE 
        WHEN cm.first_order_date IS NOT NULL THEN 
            cm.first_order_date - cm.create_date
        ELSE NULL
    END AS registration_to_first_order_days,
    CASE 
        WHEN cm.first_order_date IS NOT NULL AND cm.last_order_date IS NOT NULL THEN 
            cm.last_order_date - cm.first_order_date
        ELSE NULL
    END AS customer_lifespan_days,
    COALESCE(cm.total_orders, 0) AS total_orders,
    COALESCE(cm.unique_products_purchased, 0) AS unique_products_purchased,
    COALESCE(cm.lifetime_value, 0) AS lifetime_value,
    COALESCE(cm.total_items_purchased, 0) AS total_items_purchased,
    COALESCE(cm.avg_order_value, 0) AS avg_order_value,
    CASE 
        WHEN cm.total_orders = 0 THEN 'Inactive'
        WHEN cm.total_orders = 1 THEN 'One-time'
        WHEN cm.total_orders BETWEEN 2 AND 5 THEN 'Occasional'
        WHEN cm.total_orders > 5 THEN 'Frequent'
        ELSE 'Unknown'
    END AS customer_segment,
    1 AS customer_count
FROM 
    customer_metrics AS cm
    LEFT JOIN gold.dim_date AS dc ON dc.full_date = cm.create_date
    LEFT JOIN gold.dim_date AS dfo ON dfo.full_date = cm.first_order_date
    LEFT JOIN gold.dim_date AS dlo ON dlo.full_date = cm.last_order_date;
