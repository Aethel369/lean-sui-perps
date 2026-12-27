#[test_only]
module perps::market_tests;

use perps::market::{Self, LpShare, Market, PriceFeed};
use std::unit_test::assert_eq;
use sui::clock;
use sui::coin::{Self, Coin};
use sui::sui::SUI;
use sui::test_scenario;

const CREATOR: address = @0xA;
const ALICE: address = @0xB;
const BOB: address = @0xC;

const PRICE0: u64 = 3_500_000_000; // 3.5 SUI per base unit
const SUI_ONE: u64 = 1_000_000_000;
const SIZE1: u64 = 1_000_000; // one base unit
const T0: u64 = 1_000;
const HOUR: u64 = 3_600_000;
const MAX_AGE: u64 = 60_000;
const MMR: u64 = 400; // 4 %, strictly below the 5 % of a 20x initial margin
const FEE_BPS: u64 = 10; // 0.1 %
const MAX_LEV: u64 = 20;
const MAX_SIZE: u64 = 10_000_000_000;
const FUNDING_OFF: u64 = 0;
const FUNDING_ON: u64 = 100; // 1 % per hour at full skew
const LP_AMOUNT: u64 = 10_000_000_000; // 10 SUI

fun sui(s: &mut test_scenario::Scenario, value: u64): Coin<SUI> {
    coin::mint_for_testing<SUI>(value, s.ctx())
}

/// Feed at PRICE0, market with the terms above, CREATOR as the first LP (10 SUI).
fun setup(s: &mut test_scenario::Scenario, funding_bps: u64) {
    let builder = s.ctx_builder().set_clock_timestamp(T0);
    s.next_with_context(builder);
    market::new_feed(PRICE0, MAX_AGE, clock::borrow(), s.ctx());
    market::new_market(MMR, FEE_BPS, MAX_LEV, MAX_SIZE, funding_bps, clock::borrow(), s.ctx());
    // a shared object created in a transaction is available to `take_shared` from the next one
    s.next_tx(CREATOR);
    let c = sui(s, LP_AMOUNT);
    let mut m = s.take_shared<Market>();
    let lp = market::add_liquidity(&mut m, c, s.ctx());
    transfer::public_transfer(lp, CREATOR);
    test_scenario::return_shared(m);
}

/// `test_scenario` advances the clock by 1 ms per transaction: set it explicitly when a test needs a time.
fun advance(s: &mut test_scenario::Scenario, to: u64) {
    let builder = s.ctx_builder().set_clock_timestamp(to);
    s.next_with_context(builder);
}

fun deposit(s: &mut test_scenario::Scenario, who: address, amount: u64) {
    s.next_tx(who);
    let mut m = s.take_shared<Market>();
    market::deposit(&mut m, sui(s, amount), s.ctx());
    test_scenario::return_shared(m);
}

fun set_price(s: &mut test_scenario::Scenario, price: u64) {
    s.next_tx(CREATOR);
    let mut f = s.take_shared<PriceFeed>();
    market::set_price(&mut f, price, clock::borrow(), s.ctx());
    test_scenario::return_shared(f);
}

fun open_as(s: &mut test_scenario::Scenario, who: address, size: u64, is_long: bool) {
    s.next_tx(who);
    let mut m = s.take_shared<Market>();
    let f = s.take_shared<PriceFeed>();
    market::open(&mut m, &f, size, is_long, clock::borrow(), s.ctx());
    test_scenario::return_shared(f);
    test_scenario::return_shared(m);
}

// ------------------------------------------------------------------ pure math

/// The exported formulas, checked against hand-computed numbers.
#[test]
fun pure_math_matches_the_model() {
    // notional: 1 unit at 4 SUI = 4e9 MIST
    assert_eq!(market::notional_of(SIZE1, 4_000_000_000), 4_000_000_000);
    // a long from 3.5 to 4.0 gains 0.5 SUI, and the same call with the prices in the adverse order is 0
    assert_eq!(market::pnl_of(SIZE1, PRICE0, 4_000_000_000, true), 500_000_000);
    assert_eq!(market::pnl_of(SIZE1, 4_000_000_000, PRICE0, true), 0);
    // a short from 3.5 to 4.0 gains nothing; from 4.0 to 3.5 it gains 0.5 SUI
    assert_eq!(market::pnl_of(SIZE1, PRICE0, 4_000_000_000, false), 0);
    assert_eq!(market::pnl_of(SIZE1, 4_000_000_000, PRICE0, false), 500_000_000);
    // the loss of a long from 3.5 to 3.4 is the reversed call: 0.1 SUI
    assert_eq!(market::pnl_of(SIZE1, 3_400_000_000, PRICE0, true), 100_000_000);
    // equity: 0.9965 SUI of margin - 0.1 SUI of loss = 0.8965 SUI; a loss larger than the margin floors at 0
    assert_eq!(market::equity_of(996_500_000, SIZE1, PRICE0, true, 3_400_000_000, 0), 896_500_000);
    assert_eq!(market::equity_of(100_000_000, SIZE1, PRICE0, true, 3_000_000_000, 0), 0);
    // funding: long 2 : short 1 with a 100 bps/h cap -> 33 bps/h; 1 hour at 3.5 SUI = 11_550_000; 2 units owe
    // 23_100_000; balanced open interest pays nothing
    assert_eq!(market::funding_rate_bps(2 * SIZE1, SIZE1, FUNDING_ON), 33);
    assert_eq!(market::funding_rate_bps(SIZE1, SIZE1, FUNDING_ON), 0);
    assert_eq!(market::funding_delta(PRICE0, 33, HOUR), 11_550_000);
    assert_eq!(market::funding_owed_of(2 * SIZE1, 11_550_000, 0), 23_100_000);
    assert_eq!(market::funding_owed_of(SIZE1, 0, 0), 0);
    assert_eq!(market::funding_owed_of(SIZE1, 5, 9), 0);
}

// ------------------------------------------------------------------ flow

/// Alice goes long 1 unit at 3.5 SUI with 1 SUI of margin; the price rises to 4.0: the gain (0.5 SUI) comes
/// from the LP pool, the fee (0.004 SUI at the closing price) goes to insurance.
#[test]
fun long_profit_is_paid_by_the_lp_pool() {
    let mut s = test_scenario::begin(CREATOR);
    setup(&mut s, FUNDING_OFF);
    deposit(&mut s, ALICE, SUI_ONE);
    open_as(&mut s, ALICE, SIZE1, true);
    s.next_tx(ALICE);
    {
        let m = s.take_shared<Market>();
        let acc = market::account_of(&m, ALICE);
        assert_eq!(market::size_of(&acc), SIZE1);
        assert_eq!(market::entry_price_of(&acc), PRICE0);
        assert_eq!(market::collateral_of(&acc), 996_500_000);
        assert_eq!(market::long_size(&m), SIZE1);
        assert_eq!(market::vault_value(&m), 996_500_000);
        assert_eq!(market::insurance_value(&m), 3_500_000);
        test_scenario::return_shared(m);
    };
    set_price(&mut s, 4_000_000_000);
    s.next_tx(ALICE);
    {
        let mut m = s.take_shared<Market>();
        let f = s.take_shared<PriceFeed>();
        let out = market::close(&mut m, &f, clock::borrow(), s.ctx());
        assert_eq!(out.value(), 1_492_500_000);
        assert_eq!(market::liquidity_value(&m), 9_500_000_000);
        assert_eq!(market::insurance_value(&m), 7_500_000);
        assert_eq!(market::long_size(&m), 0);
        assert_eq!(market::vault_value(&m), 0);
        let acc = market::account_of(&m, ALICE);
        assert_eq!(market::size_of(&acc), 0);
        transfer::public_transfer(out, ALICE);
        test_scenario::return_shared(f);
        test_scenario::return_shared(m);
    };
    s.end();
}

/// A short profits when the price falls: 1 unit short at 3.5, price 3.0, payout 1.4935 SUI.
#[test]
fun short_profit_is_paid_by_the_lp_pool() {
    let mut s = test_scenario::begin(CREATOR);
    setup(&mut s, FUNDING_OFF);
    deposit(&mut s, ALICE, SUI_ONE);
    open_as(&mut s, ALICE, SIZE1, false);
    set_price(&mut s, 3_000_000_000);
    s.next_tx(ALICE);
    {
        let mut m = s.take_shared<Market>();
        let f = s.take_shared<PriceFeed>();
        let out = market::close(&mut m, &f, clock::borrow(), s.ctx());
        assert_eq!(out.value(), 1_493_500_000);
        assert_eq!(market::liquidity_value(&m), 9_500_000_000);
        assert_eq!(market::insurance_value(&m), 6_500_000);
        assert_eq!(market::short_size(&m), 0);
        transfer::public_transfer(out, ALICE);
        test_scenario::return_shared(f);
        test_scenario::return_shared(m);
    };
    s.end();
}

/// A loss stays with the trader's collateral and is paid to the LP pool: 1 unit long at 3.5, price 3.4.
#[test]
fun loss_goes_to_the_lp_pool() {
    let mut s = test_scenario::begin(CREATOR);
    setup(&mut s, FUNDING_OFF);
    deposit(&mut s, ALICE, SUI_ONE);
    open_as(&mut s, ALICE, SIZE1, true);
    set_price(&mut s, 3_400_000_000);
    s.next_tx(ALICE);
    {
        let mut m = s.take_shared<Market>();
        let f = s.take_shared<PriceFeed>();
        let out = market::close(&mut m, &f, clock::borrow(), s.ctx());
        assert_eq!(out.value(), 893_100_000);
        assert_eq!(market::liquidity_value(&m), 10_100_000_000);
        assert_eq!(market::insurance_value(&m), 6_900_000);
        transfer::public_transfer(out, ALICE);
        test_scenario::return_shared(f);
        test_scenario::return_shared(m);
    };
    s.end();
}

/// Long 2 units, short 1 unit: the long side is crowded, so after an hour the long accumulator has grown by
/// `funding_delta(price, 33, elapsed)` and the short side's has not moved. Alice pays her side's funding on close,
/// the LP pool receives it; Bob (the short side, accumulator 0) pays nothing.
#[test]
fun funding_is_paid_by_the_crowded_side() {
    let mut s = test_scenario::begin(CREATOR);
    setup(&mut s, FUNDING_ON);
    deposit(&mut s, ALICE, 500_000_000);
    open_as(&mut s, ALICE, 2 * SIZE1, true);
    deposit(&mut s, BOB, 300_000_000);
    open_as(&mut s, BOB, SIZE1, false);
    s.next_tx(CREATOR);
    let (long_before, short_before, last) = {
        let m = s.take_shared<Market>();
        assert_eq!(market::long_size(&m), 2 * SIZE1);
        assert_eq!(market::short_size(&m), SIZE1);
        assert_eq!(market::funding_rate_bps(market::long_size(&m), market::short_size(&m), FUNDING_ON), 33);
        let a = market::funding_long(&m);
        let b = market::funding_short(&m);
        let c = market::last_funding_ms(&m);
        test_scenario::return_shared(m);
        (a, b, c)
    };
    // set the clock explicitly: `advance` to `last + HOUR`, then two transactions (+1 ms each)
    advance(&mut s, last + HOUR);
    set_price(&mut s, PRICE0);
    s.next_tx(CREATOR);
    let elapsed = HOUR + 2;
    {
        let mut m = s.take_shared<Market>();
        let f = s.take_shared<PriceFeed>();
        market::poke(&mut m, &f, clock::borrow());
        assert_eq!(market::funding_long(&m), long_before + market::funding_delta(PRICE0, 33, elapsed));
        assert_eq!(market::funding_short(&m), short_before);
        assert_eq!(market::last_funding_ms(&m), last + HOUR + 2);
        let grown = market::funding_long(&m);
        assert!(grown >= 11_550_000);
        test_scenario::return_shared(f);
        test_scenario::return_shared(m);
    };
    // Alice pays her funding plus the close fee; the LP pool receives the funding
    s.next_tx(ALICE);
    {
        let mut m = s.take_shared<Market>();
        let f = s.take_shared<PriceFeed>();
        market::poke(&mut m, &f, clock::borrow());
        let acc = market::account_of(&m, ALICE);
        let owed = market::funding_owed_of(market::size_of(&acc), market::funding_long(&m), 0);
        assert!(owed > 0);
        let out = market::close(&mut m, &f, clock::borrow(), s.ctx());
        assert_eq!(out.value(), market::collateral_of(&acc) - owed - 7_000_000);
        assert_eq!(market::liquidity_value(&m), LP_AMOUNT + owed);
        transfer::public_transfer(out, ALICE);
        test_scenario::return_shared(f);
        test_scenario::return_shared(m);
    };
    // the short side owes nothing
    s.next_tx(BOB);
    {
        let mut m = s.take_shared<Market>();
        let f = s.take_shared<PriceFeed>();
        market::poke(&mut m, &f, clock::borrow());
        let acc = market::account_of(&m, BOB);
        let owed = market::funding_owed_of(market::size_of(&acc), market::funding_short(&m), 0);
        // the short side was not the crowded one during the hour: it only pays the dust of the millisecond
        // since the last poke (1 unit = 1e6 micro, so owed = the accumulator's growth in MIST)
        assert!(owed <= 100);
        assert_eq!(owed, (market::funding_short(&m) as u64));
        let out = market::close(&mut m, &f, clock::borrow(), s.ctx());
        assert_eq!(out.value(), 296_500_000 - owed - 3_500_000);
        assert_eq!(market::long_size(&m), 0);
        assert_eq!(market::short_size(&m), 0);
        transfer::public_transfer(out, BOB);
        test_scenario::return_shared(f);
        test_scenario::return_shared(m);
    };
    s.end();
}

/// Balanced long and short (1 unit each): once both sides are open the crowded accumulator does not move, so an
/// hour later the long accumulator is still what it was (only the dust of the millisecond between the two opens).
#[test]
fun balanced_open_interest_pays_no_funding() {
    let mut s = test_scenario::begin(CREATOR);
    setup(&mut s, FUNDING_ON);
    deposit(&mut s, ALICE, 500_000_000);
    open_as(&mut s, ALICE, SIZE1, true);
    deposit(&mut s, BOB, 500_000_000);
    open_as(&mut s, BOB, SIZE1, false);
    s.next_tx(CREATOR);
    let before = {
        let m = s.take_shared<Market>();
        assert_eq!(market::long_size(&m), SIZE1);
        assert_eq!(market::short_size(&m), SIZE1);
        let a = market::funding_long(&m);
        test_scenario::return_shared(m);
        a
    };
    advance(&mut s, T0 + HOUR);
    set_price(&mut s, PRICE0);
    s.next_tx(CREATOR);
    {
        let mut m = s.take_shared<Market>();
        let f = s.take_shared<PriceFeed>();
        market::poke(&mut m, &f, clock::borrow());
        assert_eq!(market::funding_long(&m), before);
        assert_eq!(market::funding_short(&m), 0);
        assert_eq!(market::funding_delta(PRICE0, 0, HOUR), 0);
        test_scenario::return_shared(f);
        test_scenario::return_shared(m);
    };
    s.end();
}

/// Alice longs 1 unit with 0.2 SUI of margin at 3.5; the price falls to 3.42 (equity 0.1165 SUI < 4 % of the
/// 3.42 SUI notional): Bob liquidates her, gets the 1 % bounty (0.0342 SUI) and the rest goes to insurance.
#[test]
fun liquidation_pays_the_bounty_and_the_insurance_fund() {
    let mut s = test_scenario::begin(CREATOR);
    setup(&mut s, FUNDING_OFF);
    deposit(&mut s, ALICE, 200_000_000);
    open_as(&mut s, ALICE, SIZE1, true);
    set_price(&mut s, 3_420_000_000);
    s.next_tx(BOB);
    {
        let mut m = s.take_shared<Market>();
        let f = s.take_shared<PriceFeed>();
        let out = market::liquidate(&mut m, &f, ALICE, clock::borrow(), s.ctx());
        assert_eq!(out.value(), 34_200_000);
        assert_eq!(market::liquidity_value(&m), 10_080_000_000);
        assert_eq!(market::insurance_value(&m), 85_800_000);
        assert_eq!(market::long_size(&m), 0);
        let acc = market::account_of(&m, ALICE);
        assert_eq!(market::size_of(&acc), 0);
        assert_eq!(market::collateral_of(&acc), 0);
        transfer::public_transfer(out, BOB);
        test_scenario::return_shared(f);
        test_scenario::return_shared(m);
    };
    s.end();
}

/// A healthy position cannot be liquidated (abort 10 = ENothingToLiquidate).
#[test, expected_failure(abort_code = 10, location = perps::market)]
fun a_healthy_position_cannot_be_liquidated() {
    let mut s = test_scenario::begin(CREATOR);
    setup(&mut s, FUNDING_OFF);
    deposit(&mut s, ALICE, 200_000_000);
    open_as(&mut s, ALICE, SIZE1, true);
    s.next_tx(BOB);
    let mut m = s.take_shared<Market>();
    let f = s.take_shared<PriceFeed>();
    let out = market::liquidate(&mut m, &f, ALICE, clock::borrow(), s.ctx());
    transfer::public_transfer(out, BOB);
    abort 255
}

/// A price older than `max_age_ms` cannot be traded against (abort 2 = EStalePrice).
#[test, expected_failure(abort_code = 2, location = perps::market)]
fun a_stale_price_aborts() {
    let mut s = test_scenario::begin(CREATOR);
    setup(&mut s, FUNDING_OFF);
    deposit(&mut s, ALICE, SUI_ONE);
    advance(&mut s, T0 + MAX_AGE + 1);
    open_as(&mut s, ALICE, SIZE1, true);
    abort 255
}

/// 1 unit notional (3.5 SUI) with 0.1 SUI of margin is 35x: over the 20x cap (abort 12 = EMaxLeverage).
#[test, expected_failure(abort_code = 12, location = perps::market)]
fun the_leverage_cap_aborts() {
    let mut s = test_scenario::begin(CREATOR);
    setup(&mut s, FUNDING_OFF);
    deposit(&mut s, ALICE, 100_000_000);
    open_as(&mut s, ALICE, SIZE1, true);
    abort 255
}

/// Withdrawing margin down to 0.0965 SUI would leave the position above 20x: abort 12.
#[test, expected_failure(abort_code = 12, location = perps::market)]
fun withdrawing_margin_below_the_requirement_aborts() {
    let mut s = test_scenario::begin(CREATOR);
    setup(&mut s, FUNDING_OFF);
    deposit(&mut s, ALICE, SUI_ONE);
    open_as(&mut s, ALICE, SIZE1, true);
    s.next_tx(ALICE);
    let mut m = s.take_shared<Market>();
    let f = s.take_shared<PriceFeed>();
    let out = market::withdraw(&mut m, &f, 900_000_000, clock::borrow(), s.ctx());
    transfer::public_transfer(out, ALICE);
    abort 255
}

/// Increasing a position on the same side averages the entry price: 1 unit at 3.5 + 1 unit at 4.0 -> 3.75.
#[test]
fun increasing_a_position_averages_the_entry_price() {
    let mut s = test_scenario::begin(CREATOR);
    setup(&mut s, FUNDING_OFF);
    deposit(&mut s, ALICE, SUI_ONE);
    open_as(&mut s, ALICE, SIZE1, true);
    set_price(&mut s, 4_000_000_000);
    open_as(&mut s, ALICE, SIZE1, true);
    s.next_tx(ALICE);
    {
        let m = s.take_shared<Market>();
        let acc = market::account_of(&m, ALICE);
        assert_eq!(market::size_of(&acc), 2 * SIZE1);
        assert_eq!(market::entry_price_of(&acc), 3_750_000_000);
        assert_eq!(market::collateral_of(&acc), 988_500_000);
        assert_eq!(market::long_size(&m), 2 * SIZE1);
        assert_eq!(market::insurance_value(&m), 11_500_000);
        test_scenario::return_shared(m);
    };
    s.end();
}

/// Opening on the other side without closing first is refused (abort 14 = ECannotFlip).
#[test, expected_failure(abort_code = 14, location = perps::market)]
fun opening_the_other_side_aborts() {
    let mut s = test_scenario::begin(CREATOR);
    setup(&mut s, FUNDING_OFF);
    deposit(&mut s, ALICE, SUI_ONE);
    open_as(&mut s, ALICE, SIZE1, true);
    open_as(&mut s, ALICE, SIZE1, false);
    abort 255
}

/// Withdraw free margin and round-trip the LP share: the LP gets its 10 SUI back.
#[test]
fun withdraw_and_lp_round_trip() {
    let mut s = test_scenario::begin(CREATOR);
    setup(&mut s, FUNDING_OFF);
    deposit(&mut s, ALICE, SUI_ONE);
    s.next_tx(ALICE);
    {
        let mut m = s.take_shared<Market>();
        let f = s.take_shared<PriceFeed>();
        let out = market::withdraw(&mut m, &f, 400_000_000, clock::borrow(), s.ctx());
        assert_eq!(out.value(), 400_000_000);
        assert_eq!(market::vault_value(&m), 600_000_000);
        transfer::public_transfer(out, ALICE);
        test_scenario::return_shared(f);
        test_scenario::return_shared(m);
    };
    s.next_tx(CREATOR);
    {
        let mut m = s.take_shared<Market>();
        let lp = s.take_from_address<LpShare>(CREATOR);
        let out = market::remove_liquidity(&mut m, lp, s.ctx());
        assert_eq!(out.value(), LP_AMOUNT);
        assert_eq!(market::lp_supply(&m), 0);
        assert_eq!(market::liquidity_value(&m), 0);
        transfer::public_transfer(out, CREATOR);
        test_scenario::return_shared(m);
    };
    s.end();
}

/// An LP that adds liquidity after a loss gets fewer shares, and its withdrawal is proportional:
/// 10 SUI of shares, a trader loses 0.1 SUI (liquidity 10.1 SUI), a second LP adds 10.1 SUI -> 10 SUI of shares
/// (lp_supply 20 SUI), then it removes them and gets 10.1 SUI.
#[test]
fun lp_shares_track_pnl() {
    let mut s = test_scenario::begin(CREATOR);
    setup(&mut s, FUNDING_OFF);
    deposit(&mut s, ALICE, SUI_ONE);
    open_as(&mut s, ALICE, SIZE1, true);
    set_price(&mut s, 3_400_000_000);
    s.next_tx(ALICE);
    {
        let mut m = s.take_shared<Market>();
        let f = s.take_shared<PriceFeed>();
        let out = market::close(&mut m, &f, clock::borrow(), s.ctx());
        transfer::public_transfer(out, ALICE);
        test_scenario::return_shared(f);
        test_scenario::return_shared(m);
    };
    s.next_tx(BOB);
    {
        let mut m = s.take_shared<Market>();
        assert_eq!(market::liquidity_value(&m), 10_100_000_000);
        let c = sui(&mut s, 10_100_000_000);
        let lp = market::add_liquidity(&mut m, c, s.ctx());
        assert_eq!(market::shares_of(&lp), 10_000_000_000);
        assert_eq!(market::lp_supply(&m), 20_000_000_000);
        let out = market::remove_liquidity(&mut m, lp, s.ctx());
        assert_eq!(out.value(), 10_100_000_000);
        transfer::public_transfer(out, BOB);
        test_scenario::return_shared(m);
    };
    s.end();
}

