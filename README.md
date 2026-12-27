# lean-sui-perps

A perpetuals market on Sui (`perps::market`), oracle-priced and peer-to-pool, with a Lean 4 model of its formulas.
Part of the `lean-sui` suite (`lean-sui-kit`, `lean-sui-proofs`, `lean-sui-amm`, `lean-sui-launch`).

## What the Move package does

`Move/sources/market.move`:

* `PriceFeed` (shared): `price` in MIST per whole base unit, `ts_ms`, `max_age_ms`; `set_price` by the admin;
  every trade checks freshness (`EStalePrice`, 2).
* `Market` (shared): `vault` (traders' collateral), `liquidity` (the LP pool that is the counterparty of every
  trade), `insurance` (fees and liquidation remainder), `long_size`/`short_size`, the two funding accumulators, and
  `accounts: Table<address, Account>` — one account per trader, so a liquidator can settle a position its owner
  does not sign for.
* `LpShare` (owned): LP position worth `shares * liquidity / lp_supply` (`add_liquidity` / `remove_liquidity`).
* Trading: `deposit`, `withdraw` (keeps `notional <= margin * max_leverage`), `open` (open or increase on the same
  side; the entry price is the size-weighted average; the open fee goes to insurance; a flip needs `close` first),
  `close` (returns a `Coin<SUI>`: equity minus the close fee), `liquidate` (allowed when
  `equity * 10000 < notional * mmr_bps`; the caller gets `min(notional * 1%, equity)`, the rest to insurance),
  `poke` (accrues funding).
* Funding: `rate_bps = funding_bps * |long - short| / (long + short)` per hour, accrued into the crowded side's
  accumulator by `price * rate_bps * elapsed / (10000 * 3_600_000)`; a position owes
  `size * (acc - entry) / 1e6`, paid to the LP pool.
* Settlement of a position: (1) the account's collateral leaves `vault`; (2) a gain is paid by `liquidity`
  (`EVaultInsolvent` if it cannot); (3) the loss and the funding owed go to `liquidity`; (4) the fee goes to
  `insurance`; (5) the rest is paid out.

Pure formulas exported for tests and for Lean: `notional_of`, `pnl_of`, `funding_rate_bps`, `funding_delta`,
`funding_owed_of`, `equity_of`.

## Lean model (`Program.lean`)

The same six functions read off the Move source (`SIZE = 1e6`, `BPS = 10000`, `HOUR_MS = 3_600_000`), and:

| theorem | statement |
|---|---|
| `gain_long_formula`, `gain_short_formula` | the gain is `size * Δ / 1e6` in the favourable direction |
| `gain_mul_loss_eq_zero` | one price move is a gain or a loss for a position, never both |
| `gain_mono_long`, `gain_mono_short` | a gain is monotone in the favourable direction of the price |
| `skew_le_total` | `|long - short| <= long + short` |
| `fundingRate_zero_balanced` | balanced open interest pays no funding |
| `fundingRate_le_cap` | the funding rate is at most `funding_bps` per hour |
| `fundingDelta_zero_rate`, `fundingDelta_mono_elapsed` | zero rate accrues nothing; time only adds |
| `fundingOwed_mono_acc` | funding owed grows with the accumulator of the position's side |
| `equity_antitone_owed` | equity never grows when the funding owed grows |
| `equity_le_collateral_add_gain` | equity is at most `collateral + gain` |

Axioms (`Proof/Axioms.lean`): only `propext`, `Quot.sound` (no `Classical.choice`).

```
lake build
lake env lean Proof/Axioms.lean
sui move test --path Move     # 15 tests
```

The Move test `pure_math_matches_the_model` checks the exported formulas against the same numbers used in Lean
(`pnl_of(1 unit, 3.5, 4.0, true) = 0.5 SUI`, `funding_rate_bps(2, 1, 100) = 33`, `funding_delta(3.5, 33, 1 h) =
11_550_000`, `funding_owed_of(2 units, 11_550_000, 0) = 23_100_000`, ...); the 14 flow tests check the settlement
arithmetic end to end (long/short profit from the LP pool, loss to the LP pool, funding by the crowded side,
liquidation bounty and insurance, leverage cap, stale price, margin withdrawal, entry averaging, LP shares after
PnL).

## Deployment

Testnet package `0x6b70f0f25e5a7e67ae962536ddebbcad093af8aa3441aefdc129c16c84790523`; see `DEPLOY.md` for the
package id, the `UpgradeCap` and the digest of every transaction.

## Honest scope

This is a perp core, not Hyperliquid: one market per `Market` object with an admin-set oracle price (no order book,
no matching engine, no sequencer, no cross-margin portfolio, no limit orders, no TWAP), margin is isolated per
market, funding uses a single fixed cap (not the skew-proportional dynamic rate of a real venue), and the
verification is over the pure formulas (the bytecode-level refinement of the Move functions is not claimed — as in
the rest of the suite, `lean-sui-kit`'s `Spec` covers only the `counter::add`/`sub` subset).
