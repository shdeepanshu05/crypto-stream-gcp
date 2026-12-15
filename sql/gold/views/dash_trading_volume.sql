-- Dashboard serving view for crypto trading activity.
-- One row per product per minute.
-- Includes base volume, USD traded value and buy/sell activity.

SELECT
    minute_start,
    product_id,

    SPLIT(product_id, '-')[SAFE_OFFSET(0)] AS base_asset,
    SPLIT(product_id, '-')[SAFE_OFFSET(1)] AS quote_asset,

    volume AS base_volume,
    quote_volume_usd,
    trade_count,

    taker_buy_volume,
    taker_sell_volume,

    vwap,
    updated_at

FROM `crypto-de-dev-4821.gold.ohlcv_1m`

WHERE minute_start >= TIMESTAMP_SUB(
    CURRENT_TIMESTAMP(),
    INTERVAL 90 DAY
)