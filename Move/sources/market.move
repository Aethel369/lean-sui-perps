/// A perpetuals market on Sui, oracle-priced and peer-to-pool.
///
/// One shared `Market` holds three balances (`vault` = traders' collateral, `liquidity` = the LP pool that is the
/// counterparty of every trade, `insurance` = fees and liquidation remainder), the open interest and the funding
/// accumulators. Each trader has one `Account` in `accounts: Table<address, Account>`, so a liquidator can settle a
/// position without its owner signing (an owned position object would not allow that). LPs hold an owned
/// `LpShare` whose value is `shares * liquidity / lp_supply`.
///
/// Units: `size` in micro base units (1e6 per unit), `price` in MIST per whole base unit, collateral in MIST.
/// Notional (MIST) = `size * price / 1e6`; pnl (MIST) = `size * |mark - entry| / 1e6`.
///
/// Settlement of a position (`close`, `liquidate`):
///   1. the account's collateral leaves `vault`;
///   2. a gain is paid by `liquidity` (`EVaultInsolvent` if it cannot);
///   3. the loss and the funding owed go to `liquidity` (capped by what is left);
///   4. the fee (notional * open_fee_bps / 10000) goes to `insurance`;
///   5. the rest is paid out (the liquidator gets `min(notional * 1%, equity)`, the insurance fund the rest).
///
/// Funding: the crowded side's accumulator grows by `price * rate_bps * elapsed / (10000 * 3_600_000)` with
/// `rate_bps = funding_bps * |long - short| / (long + short)`; `owed = size * (acc - entry) / 1e6`.
module perps::market;

use sui::balance::{Self, Balance};
use sui::clock::Clock;
use sui::coin::{Self, Coin};
use sui::event;
use sui::sui::SUI;
use sui::table::{Self, Table};

// ---------------------------------------------------------------- scales and constants

const SIZE_SCALE: u128 = 1_000_000;
const BPS: u128 = 10_000;
const HOUR_MS: u128 = 3_600_000;
const MAX_U64: u128 = 18446744073709551615;
const LIQ_BOUNTY_BPS: u64 = 100;

// ---------------------------------------------------------------- errors

const EZeroAmount: u64 = 1;
const EStalePrice: u64 = 2;
const EBadPrice: u64 = 3;
const ENotAdmin: u64 = 4;
const ENoAccount: u64 = 5;
const EInsufficientCollateral: u64 = 6;
const ETooLarge: u64 = 7;
const EVaultInsolvent: u64 = 8;
const EBadParams: u64 = 9;
const ENothingToLiquidate: u64 = 10;
const EPaused: u64 = 11;
const EMaxLeverage: u64 = 12;
const ENoPosition: u64 = 13;
const ECannotFlip: u64 = 14;
const EWrongMarket: u64 = 15;

// ---------------------------------------------------------------- objects

public struct PriceFeed has key {
    id: UID,
    admin: address,
    price: u64,
    ts_ms: u64,
    max_age_ms: u64,
}

/// One trader's state in one market.
public struct Account has copy, drop, store {
    size: u64,
    is_long: bool,
    entry_price: u64,
    collateral: u64,
    funding_entry: u128,
}

/// An LP position: `shares` of the market's liquidity pool.
public struct LpShare has key, store {
    id: UID,
    market: ID,
    shares: u64,
}

public struct Market has key {
    id: UID,
    admin: address,
    vault: Balance<SUI>,
    liquidity: Balance<SUI>,
    insurance: Balance<SUI>,
    lp_supply: u64,
    long_size: u64,
    short_size: u64,
    funding_long: u128,
    funding_short: u128,
    last_funding_ms: u64,
    funding_bps: u64,
    mmr_bps: u64,
    open_fee_bps: u64,
    max_leverage: u64,
    max_size: u64,
    paused: bool,
    accounts: Table<address, Account>,
}

public struct PriceSet has copy, drop {
    feed: ID,
    price: u64,
    ts_ms: u64,
}

public struct MarketCreated has copy, drop {
    market: ID,
    mmr_bps: u64,
    open_fee_bps: u64,
    max_leverage: u64,
    max_size: u64,
    funding_bps: u64,
}

public struct LiquidityAdded has copy, drop {
    market: ID,
    who: address,
    amount: u64,
    shares: u64,
}

public struct LiquidityRemoved has copy, drop {
    market: ID,
    who: address,
    shares: u64,
    payout: u64,
}

public struct Deposited has copy, drop {
    market: ID,
    who: address,
    amount: u64,
}

public struct Withdrawn has copy, drop {
    market: ID,
    who: address,
    amount: u64,
}

public struct Opened has copy, drop {
    market: ID,
    who: address,
    size: u64,
    is_long: bool,
    entry_price: u64,
    collateral: u64,
}

public struct Closed has copy, drop {
    market: ID,
    who: address,
    size: u64,
    pnl: u64,
    payout: u64,
}

public struct Liquidated has copy, drop {
    market: ID,
    who: address,
    size: u64,
    equity: u64,
    bounty: u64,
}

// ---------------------------------------------------------------- pure math (exported, mirrored in Lean)

/// Notional value in MIST: `size * price / 1e6`.
public fun notional_of(size: u64, price: u64): u128 {
    ((size as u128) * (price as u128)) / SIZE_SCALE
}

/// Profit of a position moving from `entry` to `mark`, in MIST (0 when the price moved against it).
/// The loss is the same function with the two prices swapped: `pnl_of(size, mark, entry, is_long)`.
public fun pnl_of(size: u64, entry: u64, mark: u64, is_long: bool): u64 {
    let (hi, lo) = if (is_long) { (mark, entry) } else { (entry, mark) };
    if (hi <= lo || size == 0) { 0 } else {
        (((size as u128) * ((hi - lo) as u128)) / SIZE_SCALE) as u64
    }
}

/// Funding owed by a position of `size` units from accumulator `entry` to `acc`, in MIST.
public fun funding_owed_of(size: u64, acc: u128, entry: u128): u64 {
    if (acc <= entry || size == 0) { 0 } else {
        let owed = ((size as u128) * (acc - entry)) / SIZE_SCALE;
        if (owed > MAX_U64) { (MAX_U64 as u64) } else { (owed as u64) }
    }
}

/// Funding rate in bps per hour for the crowded side: `funding_bps * |long - short| / (long + short)`.
public fun funding_rate_bps(long_size: u64, short_size: u64, funding_bps: u64): u64 {
    let total = (long_size as u128) + (short_size as u128);
    if (total == 0) { 0 } else {
        let skew = if (long_size > short_size) { long_size - short_size } else { short_size - long_size };
        (((funding_bps as u128) * (skew as u128)) / total) as u64
    }
}

/// Increment of the crowded side's accumulator over `elapsed` ms: `price * rate_bps * elapsed / (10000 * 3_600_000)`.
public fun funding_delta(price: u64, rate_bps: u64, elapsed: u64): u128 {
    ((price as u128) * (rate_bps as u128) * (elapsed as u128)) / (BPS * HOUR_MS)
}

/// Equity of an account at `price`, in MIST: `collateral + gain - loss - funding_owed`, floored at 0.
public fun equity_of(
    collateral: u64,
    size: u64,
    entry_price: u64,
    is_long: bool,
    price: u64,
    funding_owed: u64,
): u64 {
    let gain = pnl_of(size, entry_price, price, is_long);
    let loss = pnl_of(size, price, entry_price, is_long);
    let gross = (collateral as u128) + (gain as u128);
    let debit = (loss as u128) + (funding_owed as u128);
    if (gross <= debit) { 0 } else { ((gross - debit) as u64) }
}

// ---------------------------------------------------------------- oracle

public fun new_feed(price: u64, max_age_ms: u64, clock: &Clock, ctx: &mut TxContext) {
    assert!(price > 0, EBadPrice);
    assert!(max_age_ms > 0, EBadParams);
    let ts = clock.timestamp_ms();
    let feed = PriceFeed {
        id: object::new(ctx),
        admin: ctx.sender(),
        price,
        ts_ms: ts,
        max_age_ms,
    };
    event::emit(PriceSet { feed: object::id(&feed), price, ts_ms: ts });
    transfer::share_object(feed);
}

public fun set_price(feed: &mut PriceFeed, price: u64, clock: &Clock, ctx: &TxContext) {
    assert!(ctx.sender() == feed.admin, ENotAdmin);
    assert!(price > 0, EBadPrice);
    feed.price = price;
    feed.ts_ms = clock.timestamp_ms();
    event::emit(PriceSet { feed: object::id(feed), price, ts_ms: feed.ts_ms });
}

public fun feed_price(feed: &PriceFeed): u64 { feed.price }
public fun feed_ts(feed: &PriceFeed): u64 { feed.ts_ms }

fun price_checked(feed: &PriceFeed, clock: &Clock): u64 {
    assert!(feed.price > 0, EBadPrice);
    let now = clock.timestamp_ms();
    assert!(now >= feed.ts_ms && now - feed.ts_ms <= feed.max_age_ms, EStalePrice);
    feed.price
}

// ---------------------------------------------------------------- market lifecycle

public fun new_market(
    mmr_bps: u64,
    open_fee_bps: u64,
    max_leverage: u64,
    max_size: u64,
    funding_bps: u64,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    assert!(max_leverage >= 1 && max_size > 0, EBadParams);
    assert!(mmr_bps < 10_000 && open_fee_bps <= 1_000 && funding_bps <= 10_000, EBadParams);
    assert!((mmr_bps as u128) * (max_leverage as u128) < BPS, EBadParams);
    let market = Market {
        id: object::new(ctx),
        admin: ctx.sender(),
        vault: balance::zero(),
        liquidity: balance::zero(),
        insurance: balance::zero(),
        lp_supply: 0,
        long_size: 0,
        short_size: 0,
        funding_long: 0,
        funding_short: 0,
        last_funding_ms: clock.timestamp_ms(),
        funding_bps,
        mmr_bps,
        open_fee_bps,
        max_leverage,
        max_size,
        paused: false,
        accounts: table::new<address, Account>(ctx),
    };
    event::emit(MarketCreated {
        market: object::id(&market),
        mmr_bps,
        open_fee_bps,
        max_leverage,
        max_size,
        funding_bps,
    });
    transfer::share_object(market);
}

public fun set_paused(market: &mut Market, paused: bool, ctx: &TxContext) {
    assert!(ctx.sender() == market.admin, ENotAdmin);
    market.paused = paused;
}

/// Anyone may poke the market: accrues funding up to now at the fresh price.
public fun poke(market: &mut Market, feed: &PriceFeed, clock: &Clock) {
    let price = price_checked(feed, clock);
    accrue(market, price, clock.timestamp_ms());
}

fun accrue(market: &mut Market, price: u64, now: u64) {
    let elapsed = if (now > market.last_funding_ms) { now - market.last_funding_ms } else { 0 };
    if (elapsed > 0) {
        let total = (market.long_size as u128) + (market.short_size as u128);
        if (total > 0) {
            let rate = funding_rate_bps(market.long_size, market.short_size, market.funding_bps);
            let delta = funding_delta(price, rate, elapsed);
            if (market.long_size > market.short_size) {
                market.funding_long = market.funding_long + delta;
            } else if (market.short_size > market.long_size) {
                market.funding_short = market.funding_short + delta;
            };
        };
        market.last_funding_ms = now;
    }
}

// ---------------------------------------------------------------- liquidity providers

/// Deposit SUI into the liquidity pool (the counterparty of every trade) and mint shares: `shares = amount` for
/// the first LP, `amount * lp_supply / liquidity` afterwards.
public fun add_liquidity(market: &mut Market, coin: Coin<SUI>, ctx: &mut TxContext): LpShare {
    let amount = coin.value();
    assert!(amount > 0, EZeroAmount);
    let before = market.liquidity.value();
    let shares = if (market.lp_supply == 0) { amount } else {
        (((amount as u128) * (market.lp_supply as u128)) / (before as u128)) as u64
    };
    assert!(shares > 0, EZeroAmount);
    market.liquidity.join(coin.into_balance());
    market.lp_supply = market.lp_supply + shares;
    event::emit(LiquidityAdded {
        market: object::id(market),
        who: ctx.sender(),
        amount,
        shares,
    });
    LpShare { id: object::new(ctx), market: object::id(market), shares }
}

/// Burn `share` for its proportional slice of the liquidity pool: `shares * liquidity / lp_supply`.
public fun remove_liquidity(market: &mut Market, share: LpShare, ctx: &mut TxContext): Coin<SUI> {
    let LpShare { id, market: mkt, shares } = share;
    assert!(mkt == object::id(market), EWrongMarket);
    assert!(shares > 0 && shares <= market.lp_supply, EBadParams);
    let total = market.liquidity.value();
    let payout = (((shares as u128) * (total as u128)) / (market.lp_supply as u128)) as u64;
    assert!(payout <= total, EVaultInsolvent);
    market.lp_supply = market.lp_supply - shares;
    let out = coin::take(&mut market.liquidity, payout, ctx);
    id.delete();
    event::emit(LiquidityRemoved { market: object::id(market), who: ctx.sender(), shares, payout });
    out
}

// ---------------------------------------------------------------- accounts

public fun deposit(market: &mut Market, coin: Coin<SUI>, ctx: &mut TxContext) {
    let amount = coin.value();
    assert!(amount > 0, EZeroAmount);
    let who = ctx.sender();
    if (market.accounts.contains(who)) {
        let acc = market.accounts.borrow_mut(who);
        acc.collateral = acc.collateral + amount;
    } else {
        market.accounts.add(who, Account {
            size: 0,
            is_long: true,
            entry_price: 0,
            collateral: amount,
            funding_entry: 0,
        });
    };
    market.vault.join(coin.into_balance());
    event::emit(Deposited { market: object::id(market), who, amount });
}

public fun withdraw(
    market: &mut Market,
    feed: &PriceFeed,
    amount: u64,
    clock: &Clock,
    ctx: &mut TxContext,
): Coin<SUI> {
    assert!(amount > 0, EZeroAmount);
    let price = price_checked(feed, clock);
    accrue(market, price, clock.timestamp_ms());
    let who = ctx.sender();
    assert!(market.accounts.contains(who), ENoAccount);
    let rec = *market.accounts.borrow(who);
    let long_acc = market.funding_long;
    let short_acc = market.funding_short;
    let acc_now = if (rec.is_long) long_acc else short_acc;
    let owed = funding_owed_of(rec.size, acc_now, rec.funding_entry);
    assert!(owed < rec.collateral, EInsufficientCollateral);
    let free = rec.collateral - owed;
    assert!(amount <= free, EInsufficientCollateral);
    let kept = free - amount;
    if (rec.size > 0) {
        assert!(notional_of(rec.size, price) <= (kept as u128) * (market.max_leverage as u128), EMaxLeverage);
    };
    let acc = market.accounts.borrow_mut(who);
    acc.collateral = kept;
    acc.funding_entry = if (rec.is_long) long_acc else short_acc;
    let out = coin::take(&mut market.vault, amount, ctx);
    event::emit(Withdrawn { market: object::id(market), who, amount });
    out
}

// ---------------------------------------------------------------- trading

/// Open or increase a position on the caller's account (same side only: a flip needs `close` first). The entry
/// price is the size-weighted average; the funding accrued so far is charged first; the open fee goes to insurance.
public fun open(
    market: &mut Market,
    feed: &PriceFeed,
    size: u64,
    is_long: bool,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    assert!(!market.paused, EPaused);
    assert!(size > 0, EZeroAmount);
    assert!(size <= market.max_size, ETooLarge);
    let price = price_checked(feed, clock);
    accrue(market, price, clock.timestamp_ms());
    let who = ctx.sender();
    assert!(market.accounts.contains(who), ENoAccount);
    let rec = *market.accounts.borrow(who);
    assert!(rec.size == 0 || rec.is_long == is_long, ECannotFlip);
    let long_acc = market.funding_long;
    let short_acc = market.funding_short;
    let acc_now = if (rec.is_long) long_acc else short_acc;
    let owed = funding_owed_of(rec.size, acc_now, rec.funding_entry);
    assert!(owed < rec.collateral, EInsufficientCollateral);
    let margin_before = rec.collateral - owed;
    let new_size = rec.size + size;
    assert!(new_size <= market.max_size, ETooLarge);
    let entry = if (rec.size == 0) { price } else {
        (((rec.size as u128) * (rec.entry_price as u128) + (size as u128) * (price as u128))
            / (new_size as u128)) as u64
    };
    let notional = notional_of(new_size, price);
    let fee = ((notional * (market.open_fee_bps as u128)) / BPS) as u64;
    assert!(margin_before > fee, EInsufficientCollateral);
    let margin = margin_before - fee;
    assert!(notional <= (margin as u128) * (market.max_leverage as u128), EMaxLeverage);
    if (fee > 0) {
        market.insurance.join(market.vault.split(fee));
    };
    if (is_long) {
        market.long_size = market.long_size + size;
    } else {
        market.short_size = market.short_size + size;
    };
    let entry_acc = if (is_long) long_acc else short_acc;
    let acc = market.accounts.borrow_mut(who);
    acc.size = new_size;
    acc.is_long = is_long;
    acc.entry_price = entry;
    acc.collateral = margin;
    acc.funding_entry = entry_acc;
    event::emit(Opened {
        market: object::id(market),
        who,
        size: new_size,
        is_long,
        entry_price: entry,
        collateral: margin,
    });
}

/// Close the caller's position and return its equity as a coin.
public fun close(
    market: &mut Market,
    feed: &PriceFeed,
    clock: &Clock,
    ctx: &mut TxContext,
): Coin<SUI> {
    let price = price_checked(feed, clock);
    accrue(market, price, clock.timestamp_ms());
    settle_close(market, ctx.sender(), price, ctx)
}

fun settle_close(market: &mut Market, who: address, price: u64, ctx: &mut TxContext): Coin<SUI> {
    assert!(market.accounts.contains(who), ENoAccount);
    let rec = *market.accounts.borrow(who);
    assert!(rec.size > 0, ENoPosition);
    let acc_now = if (rec.is_long) market.funding_long else market.funding_short;
    let owed = funding_owed_of(rec.size, acc_now, rec.funding_entry);
    let gain = pnl_of(rec.size, rec.entry_price, price, rec.is_long);
    let loss = pnl_of(rec.size, price, rec.entry_price, rec.is_long);
    let notional = notional_of(rec.size, price);
    let fee = ((notional * (market.open_fee_bps as u128)) / BPS) as u64;
    let mut settle = market.vault.split(rec.collateral);
    if (gain > 0) {
        assert!(market.liquidity.value() >= gain, EVaultInsolvent);
        settle.join(market.liquidity.split(gain));
    };
    let debit = (loss as u128) + (owed as u128);
    let pay = if (debit > (settle.value() as u128)) { settle.value() } else { (debit as u64) };
    if (pay > 0) {
        market.liquidity.join(settle.split(pay));
    };
    let fee_eff = if (fee > settle.value()) { settle.value() } else { fee };
    if (fee_eff > 0) {
        market.insurance.join(settle.split(fee_eff));
    };
    if (rec.is_long) {
        market.long_size = market.long_size - rec.size;
    } else {
        market.short_size = market.short_size - rec.size;
    };
    let acc = market.accounts.borrow_mut(who);
    acc.size = 0;
    acc.entry_price = 0;
    acc.collateral = 0;
    acc.funding_entry = 0;
    let payout = settle.value();
    let out = coin::from_balance(settle, ctx);
    event::emit(Closed { market: object::id(market), who, size: rec.size, pnl: gain, payout });
    out
}

/// Liquidate `who`'s account: allowed when `equity * 10000 < notional * mmr_bps`. The caller gets
/// `min(notional * 1%, equity)` and the rest of the equity goes to the insurance fund.
public fun liquidate(
    market: &mut Market,
    feed: &PriceFeed,
    who: address,
    clock: &Clock,
    ctx: &mut TxContext,
): Coin<SUI> {
    let price = price_checked(feed, clock);
    accrue(market, price, clock.timestamp_ms());
    assert!(market.accounts.contains(who), ENoAccount);
    let rec = *market.accounts.borrow(who);
    assert!(rec.size > 0, ENoPosition);
    let acc_now = if (rec.is_long) market.funding_long else market.funding_short;
    let owed = funding_owed_of(rec.size, acc_now, rec.funding_entry);
    let equity = equity_of(rec.collateral, rec.size, rec.entry_price, rec.is_long, price, owed);
    let notional = notional_of(rec.size, price);
    assert!((equity as u128) * BPS < notional * (market.mmr_bps as u128), ENothingToLiquidate);
    let raw_bounty = ((notional * (LIQ_BOUNTY_BPS as u128)) / BPS) as u64;
    let bounty = if (raw_bounty > equity) { equity } else { raw_bounty };
    let gain = pnl_of(rec.size, rec.entry_price, price, rec.is_long);
    let loss = pnl_of(rec.size, price, rec.entry_price, rec.is_long);
    let mut settle = market.vault.split(rec.collateral);
    if (gain > 0) {
        assert!(market.liquidity.value() >= gain, EVaultInsolvent);
        settle.join(market.liquidity.split(gain));
    };
    let debit = (loss as u128) + (owed as u128);
    let pay = if (debit > (settle.value() as u128)) { settle.value() } else { (debit as u64) };
    if (pay > 0) {
        market.liquidity.join(settle.split(pay));
    };
    let rest = settle.value() - bounty;
    if (rest > 0) {
        market.insurance.join(settle.split(rest));
    };
    if (rec.is_long) {
        market.long_size = market.long_size - rec.size;
    } else {
        market.short_size = market.short_size - rec.size;
    };
    let acc = market.accounts.borrow_mut(who);
    acc.size = 0;
    acc.entry_price = 0;
    acc.collateral = 0;
    acc.funding_entry = 0;
    let out = coin::from_balance(settle, ctx);
    event::emit(Liquidated { market: object::id(market), who, size: rec.size, equity, bounty });
    out
}

// ---------------------------------------------------------------- views

public fun long_size(market: &Market): u64 { market.long_size }
public fun short_size(market: &Market): u64 { market.short_size }
public fun vault_value(market: &Market): u64 { market.vault.value() }
public fun liquidity_value(market: &Market): u64 { market.liquidity.value() }
public fun insurance_value(market: &Market): u64 { market.insurance.value() }
public fun lp_supply(market: &Market): u64 { market.lp_supply }
public fun funding_long(market: &Market): u128 { market.funding_long }
public fun funding_short(market: &Market): u128 { market.funding_short }
public fun last_funding_ms(market: &Market): u64 { market.last_funding_ms }
public fun account_of(market: &Market, who: address): Account { *market.accounts.borrow(who) }
public fun has_account(market: &Market, who: address): bool { market.accounts.contains(who) }
public fun size_of(account: &Account): u64 { account.size }
public fun is_long_of(account: &Account): bool { account.is_long }
public fun entry_price_of(account: &Account): u64 { account.entry_price }
public fun collateral_of(account: &Account): u64 { account.collateral }
public fun shares_of(share: &LpShare): u64 { share.shares }
