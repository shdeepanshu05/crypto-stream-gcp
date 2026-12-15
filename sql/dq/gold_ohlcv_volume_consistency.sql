-- DQ: Validate consistency of Gold trading volume.
--
-- Every trade must contribute to either taker buy
-- volume or taker sell volume.
--
-- Therefore:
-- total volume = buy volume + sell volume
--
-- Also validate that volume metrics are non-negative.
-- Check the last three days.

WITH recent_bars AS (

    SELECT
        volume,
        quote_volume_usd,
        taker_buy_volume,
        taker_sell_volume

    FROM `crypto-de-dev-4821.gold.ohlcv_1m`

    WHERE minute_start >= TIMESTAMP_SUB(
        TIMESTAMP_TRUNC(CURRENT_TIMESTAMP(), DAY),
        INTERVAL 3 DAY
    )
),

checked AS (

    SELECT
        COUNT(*) AS bars_checked,

        COUNTIF(
            volume < 0
            OR quote_volume_usd < 0
            OR taker_buy_volume < 0
            OR taker_sell_volume < 0
        ) AS negative_metric_rows,

        COUNTIF(
            ABS(
                volume -
                (taker_buy_volume + taker_sell_volume)
            ) > CAST('0.00000001' AS NUMERIC)
        ) AS volume_mismatch_rows,

        COUNTIF(
            volume < 0
            OR quote_volume_usd < 0
            OR taker_buy_volume < 0
            OR taker_sell_volume < 0
            OR ABS(
                volume -
                (taker_buy_volume + taker_sell_volume)
            ) > CAST('0.00000001' AS NUMERIC)
        ) AS failed_count

    FROM recent_bars
)

SELECT

    'gold_ohlcv_volume_consistency' AS check_name,

    'gold' AS layer,

    'error' AS severity,

    failed_count,

    FORMAT(
        '%d bars checked; %d negative metric rows; %d volume mismatches',
        bars_checked,
        negative_metric_rows,
        volume_mismatch_rows
    ) AS details

FROM checked;