# Deployment

## Sui testnet (persistent publication)

Package `0x6b70f0f25e5a7e67ae962536ddebbcad093af8aa3441aefdc129c16c84790523` (`perps::market`), published with
`sui client publish --gas-budget 2000000000 --json Move` from the wallet
`0x7003bfe6b3a34f2cc9b1e5333a96b3d435b85ccd64b3ae524dd19d7ce070c696` (`SUI_CONFIG_DIR=~/.sui-testnet`, active env
`testnet`, chain id `4c78adac`). Recorded in `Move/Published.toml`; `UpgradeCap`
`0x6088aa05ba429f7f1a2575ffab4976fc7989851e0f3bac3c2bc81ec086c53edd`.

Market terms used: mmr 400 bps (4 %), open fee 10 bps, max leverage 20x, max size 10_000 units, funding cap
100 bps/hour, price feed freshness 1 h.

| step | digest |
|---|---|
| publish | `4zVvetZEFqymCJRWkWXt2x71SNGDnWw3xZyKopEsDtr2` |
| `new_feed(3.5 SUI, 3600000, clock)` — PriceFeed `0x09d771d8a4dadd4da4f26cada2c18e84b2bade20f3c1d717ff02efc2063ca6e3` (shared) | `AkXEJVZdkJf4wuqxAbCjV85Dd11M7wd8rK9AsHkRxbmm` |
| `new_market(400, 10, 20, 10000000000, 100, clock)` — Market `0x5fa1351ed4e44c6d22f962399a19e28b5299db38dbd70f08ac1bad8c10878b43` (shared) | `8H8Wa6aAjiH2Wcsr3H9wEPey3ZadT6Xyjx5L9TE34mxG` |
| `add_liquidity(1.5 SUI)` — LpShare `0xef2ad17e3271c04e265f855fd9a3051bd4b07c72d51ed9a3fcb618fd8895b831` | `CWoqot5BVDvKkqCQaVdRrCzYLZqXDWcSbuYPteBQRdQo` |
| `deposit(0.2 SUI)` | `CkmAmKx2thPaUBxahS2LypEM6Ebf2pJEuX5AjVbd3MjD` |
| `open(size 1 unit, long)` at 3.5 SUI | `BrY3NZE2yLF8MzrWPPCk2dBxx9ov6Drf9ZsiwQ4upVsa` |
| `set_price(4.0 SUI)` | `7u8TyBDZ7hg5sSsTvT4uh5Wq78gbxoYvcyZgWKR2apFe` |
| `close` at 4.0 SUI — payout ~0.6925 SUI (balance change `690189015` MIST) | (tx succeeded; coin `3j4oSJdQSWRhsZVxZS5sr5yiV7TXrdiaMfpvkmjv7ub4`) |
| `deposit(0.2 SUI)` | `vwJpvQ9zSb5itWTrV9TnsSJENa1BhjshHBoqDBSrp8Z` |
| `open(1 unit, long)` at 4.0 SUI with 0.196 SUI of margin — **aborts 12 (EMaxLeverage)**: 4 SUI notional / 0.196 SUI = 20.4x | `7qHZiihzSoDUgtwFPSjovgzHX8JukLRSMEXTeF1YDw4C` |
| `deposit(0.05 SUI)` | `9NZ6NRsesP9YHVKjw5r7G6Sk5Bn6woSYysGjxMKRhuj7` |
| `open(1 unit, long)` at 4.0 SUI | `8q7PbmwANGaKFycBaryVuAYx7xpfKRsNYVPpbvfU66Ny` |
| `close` — payout `239990759` MIST | `2PXM493e54ygn7iUdFEKuzGh4ZKBUpcE3AhAvs1nAyBe` |

All transactions except the deliberate leverage abort: `status: success`. Balance after the run: 1.48 SUI.

```
PKG=0x6b70f0f25e5a7e67ae962536ddebbcad093af8aa3441aefdc129c16c84790523
FEED=0x09d771d8a4dadd4da4f26cada2c18e84b2bade20f3c1d717ff02efc2063ca6e3
MKT=0x5fa1351ed4e44c6d22f962399a19e28b5299db38dbd70f08ac1bad8c10878b43
sui client ptb --split-coins gas [1500000000] --assign c \
  --move-call $PKG::market::add_liquidity @$MKT c.0 --assign lp --transfer-objects "[lp]" @$ME
sui client ptb --split-coins gas [200000000] --assign d --move-call $PKG::market::deposit @$MKT d.0
sui client ptb --move-call $PKG::market::open @$MKT @$FEED 1000000 true @0x6
sui client ptb --move-call $PKG::market::set_price @$FEED 4000000000 @0x6
sui client ptb --move-call $PKG::market::close @$MKT @$FEED @0x6 --assign out --transfer-objects "[out]" @$ME
```

Note: `close` and `liquidate` return a `Coin<SUI>`, so a PTB must transfer it (`--transfer-objects`); a bare
`--move-call close` fails with `UnusedValueWithoutDrop`.

## Sui mainnet

Not deployed: needs a funded mainnet wallet (`SUI_CONFIG_DIR=~/.sui-mainnet`, active env `mainnet`) and the same
`sui client publish --gas-budget 2000000000 --json Move` followed by the same PTBs with mainnet object ids. The
`UpgradeCap` of the publication is the upgrade authority.
