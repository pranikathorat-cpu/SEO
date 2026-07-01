-- Campaign attribution report — Day-over-Day (DOD) version
-- Same attribution logic as the MOM report; only the date grain changed
-- from month ('%Y-%m') to day ('%Y-%m-%d').

WITH first_pay_ts AS (
    SELECT user_id, MIN(created_at) AS first_pay_at
    FROM payments
    WHERE type IN ('payu', 'paypal', 'stripe', 'bank_transfer')
      AND user_id IS NOT NULL
    GROUP BY user_id
),
campaigns_base AS (
    SELECT
        c.id AS campaign_id,
        c.user_id,
        c.created_at AS campaign_ts,
        DATE_FORMAT(CONVERT_TZ(c.created_at, '+00:00', '+05:30'), '%Y-%m-%d') AS day,
        -- New = campaign created on/before user's first payment (or never paid); Repeat = created after first payment
        CASE
            WHEN fp.first_pay_at IS NULL OR c.created_at <= fp.first_pay_at THEN 'New'
            ELSE 'Repeat'
        END AS user_type
    FROM veefly_admin.campaigns c
    LEFT JOIN first_pay_ts fp ON fp.user_id = c.user_id
    WHERE DATE(CONVERT_TZ(c.created_at, '+00:00', '+05:30')) BETWEEN {{start_date}} AND {{end_date}}
),
-- All qualifying payments (for attribution lookup)
user_payments AS (
    SELECT
        p.user_id,
        p.created_at AS pay_ts,
        p.final_headers
    FROM payments p
    WHERE p.type IN ('payu', 'paypal', 'stripe', 'bank_transfer')
      AND p.user_id IS NOT NULL
),
-- Attach most-recent payment header at/before campaign time (window function, fast)
campaign_attr AS (
    SELECT
        cb.campaign_id,
        cb.user_id,
        cb.day,
        cb.user_type,
        up.final_headers,
        ROW_NUMBER() OVER (
            PARTITION BY cb.campaign_id
            ORDER BY up.pay_ts DESC
        ) AS rn
    FROM campaigns_base cb
    LEFT JOIN user_payments up
        ON up.user_id = cb.user_id
       AND up.pay_ts <= cb.campaign_ts
),
campaigns_classified AS (
    SELECT
        ca.day,
        ca.campaign_id,
        ca.user_id,
        ca.user_type,
        COALESCE(
            CASE
                WHEN ca.final_headers IS NOT NULL THEN
                    CASE WHEN JSON_VALUE(ca.final_headers, '$.url') LIKE '%utm_source=%'
                         THEN SUBSTRING_INDEX(SUBSTRING_INDEX(JSON_VALUE(ca.final_headers, '$.url'), 'utm_source=', -1), '&', 1)
                         ELSE NULL END
                ELSE
                    CASE WHEN JSON_VALUE(u.headers, '$.url') LIKE '%utm_source=%'
                         THEN SUBSTRING_INDEX(SUBSTRING_INDEX(JSON_VALUE(u.headers, '$.url'), 'utm_source=', -1), '&', 1)
                         ELSE NULL END
            END, 'organic') AS utm_source
    FROM campaign_attr ca
    LEFT JOIN users u ON u.id = ca.user_id
    WHERE ca.rn = 1
),
campaigns_organic AS (
    SELECT day, campaign_id, user_id, user_type
    FROM campaigns_classified
    WHERE utm_source NOT IN (
            'th','Insta','ig','google_search','google_pmax','google','fb','bing_search','bing_pmax','bing',
            'an','%7B%7Bsite_source_name%7D%7D','facebook',
            'GoogleADs','GoogleAds','youtube','Youtube','google_dg',
            'facebook-SiteLink','Veefly_facebook','Facebook','source_Veefly_Facebook','fb-SiteLink','facebook-SiteLink-8',
            'newsletter','email','crm','Email'
          )
)
SELECT
    day,
    COUNT(DISTINCT CASE WHEN user_type = 'New'    THEN user_id END)     AS new_unique_campaign_users,    -- 1
    COUNT(DISTINCT CASE WHEN user_type = 'Repeat' THEN user_id END)     AS unique_repeat_campaign_users,  -- 2
    COUNT(CASE WHEN user_type = 'Repeat' THEN campaign_id END)          AS total_repeat_campaigns,        -- 3
    COUNT(DISTINCT user_id)                                             AS total_unique_users_campaigns,  -- 4
    COUNT(DISTINCT campaign_id)                                         AS total_campaigns_created        -- 5
FROM campaigns_organic
GROUP BY 1
ORDER BY 1;
