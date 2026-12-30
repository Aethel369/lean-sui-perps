# Bytecode-level refinement of `open`, `close`, `liquidate`: the measured gap

This file is the inventory of what separates the Lean model in `Program.lean` from a `RefinesModule` proof over the
compiled bytecode of `perps::market`, measured on the disassembly the compiler produced for the published package
(`sui move build --path Move --disassemble`; `Move/build/perps/disassembly/market.mvb`, 1882 instructions in the
module).

## What the kit's machine models today (`lean-sui-kit` v0.2.0 `Spec.Ins`)

`CopyLoc MoveLoc StLoc ImmBorrowField MutBorrowField ReadRef WriteRef Add Sub Mul Lt Eq Not LdU64 LdTrue LdFalse
Pop BrTrue BrFalse Branch Abort Ret`; operands `u64 | bool | obj | field k | uninit`; state = one object
(`List UInt64` fields), two locals, a stack and a pc; proofs for `counter::add`, `counter::sub` and a guard
(`addProgram`, `subProgram`, `guardProgram`).

## Layer 1 done (kit v0.3.0)

`Spec/U128.lean` (a 128-bit unsigned on `Fin (2^128)`, since Lean core has no `UInt128`), `Spec.Ins` with `ldConst128`,
`castU128`, `castU64`, `div` and `Spec/Perps.lean`:

* `notionalProgram` / `notional_exec`: the 8 instructions of `perps::market::notional_of` on the machine for every
  `size price : UInt64` (the `u128` multiplication overflow is the only abort, pinned to the VM's own check);
  `notional_val_eq`: the result read as `Nat` is `size * price / 1000000` when the product fits in 128 bits.
* `fundingDeltaProgram` / `fundingDelta_exec`: the 13 instructions of `perps::market::funding_delta`.

* kit v0.4.0: `fundingOwedProgram` / `fundingOwed_exec` — the 40 instructions of `perps::market::funding_owed_of`
  for every `(size, acc, entry)`: both early branches (`acc <= entry`, `size == 0` → 0), the `u128` `sub`/`mul`/`div`
  by 1000000, the `Gt` clamp to `MAX_U64` and both `CastU64`s; the one hypothesis is the `u128` multiplication
  overflow check, as the VM does it. `le`/`gt`/`ge` on u64 and u128, `sub`/`eq` on u128 and `callFn`/`callFnN`
  (locals of a free function, `.uninit` up to `n`) are in the machine for it.

* kit v0.5.0: `pnlProgram` / `pnl_exec` — the 44 instructions of `perps::market::pnl_of` for every
  `(size, entry, mark, is_long)`: the `is_long` branch choosing `hi`/`lo` (`BrFalse 7`, two `StLoc` blocks), `Le`
  and `Eq` into `%#3`, the `u64` `Sub` in the compute block, `CastU128` twice, the `u128` `Mul`/`Div` by 1000000 and
  `CastU64`; `pnlCore`/`pnlResult` are the result function. Axioms: `[propext, Classical.choice, Quot.sound]`.

* kit v0.6.0: `fundingRateProgram` / `fundingRate_exec` — the 39 instructions of `perps::market::funding_rate_bps`
  for every `(long_size, short_size, funding_bps)`, unconditional: the `u128` `Add` (total) with the overflow test
  discharged by `U128.addOverflow_ofU64`, the `Eq`/`LdU128 0` branch, the `Gt` between the two sizes, both `Sub`
  branches (skew), `castU128` twice, the `u128` `Mul`/`Div` and `CastU64`. Axioms: `[propext, Classical.choice,
  Quot.sound]`.

* kit v0.7.0: `equityProgram` / `equity_exec` — the 38 instructions of `perps::market::equity_of` for every
  `(collateral, size, entry_price, is_long, price, funding_owed)`: two `Call pnl_of` (modelled by `Ins.callPnl` with
  the semantics `pnl_exec` proves), the `u128` sums `gross`/`debit`, the `Le` branch and `Sub`/`CastU64`; the
  overflow/underflow tests are discharged by `U128.addOverflow_ofU64` / `U128.subOverflow_eq_false_of_not_le`.

**Layer 1 is complete**: the six pure functions of the module (`notional_of`, `pnl_of`, `funding_owed_of`,
`funding_rate_bps`, `funding_delta`, `equity_of`) have bytecode-level proofs over `Spec.exec`, with no hypotheses.

## Layer 2 (references, FreezeRef, clock) — in progress

* kit v0.8.0: `priceCheckedProgram` / `priceChecked_exec` — the 46 instructions of `perps::market::price_checked`:
  `ImmBorrowField`/`ReadRef` on the `PriceFeed` fields (price = 0, ts_ms = 1, max_age_ms = 2; the disassembly's
  handle numbers 1/2/3 are not the struct ordinals), `Call clock::timestamp_ms` (machine instruction `callTsMs` with
  `m.now`), `Gt`/`Ge`/`Sub`/`Le`, and both aborts (3 `EBadPrice`, 2 `EStalePrice`, with the exact conditions).
  Machine additions: operands `feedRef`/`feedField k`/`clockRef`, state fields `feed`/`now` (with defaults),
  `freezeRef` (identity on references), `mutBorrowField` kept `obj`-only.
* kit v0.9.0: `accrueProgram` / `accrue_exec` — the 90 instructions of `perps::market::accrue`, with the `Market`
  state as `MarketState` (fields 0–5: long_size, short_size, funding_bps, last_funding_ms, funding_long,
  funding_short), `marketRef`/`marketField k`, `MarketState.read`/`.write`, `callFundingRate` (`funding_rate_bps`)
  and `callFundingDelta` (`funding_delta`). The theorem covers both outcomes: the resulting `MarketState` and `pc=89`,
  or `arithmeticOverflow` when a `funding_long`/`funding_short` `u128` add overflows. Axioms: standard.
* Still missing in layer 2: `ImmBorrowLoc`/`MutBorrowLoc` (borrowing a local struct by reference), `Pack`/`Unpack`
  of `Account`, `Table` borrow, `balance`/`coin` references, `event::emit`, and `settle_close`/`withdraw`/`close`/
  `liquidate`/`open` (346+ instructions each with many call sites).

### `settle_close` — 246 instructions, 23 call sites (measured)

Opcodes (counts): CopyLoc 30, MoveLoc 25, ImmBorrowField 24, Call 23, ReadRef 22, ImmBorrowLoc 21, StLoc 19,
MutBorrowField 11, BrFalse 10, Pop 9, LdU 8, Branch 7, Gt 6, CastU 6, WriteRef 6, LdConst 4, Abort 3, MutBorrowLoc 3,
Sub 2, Mul 1, Div 1, Ge 1, Add 1, FreezeRef 1, Pack 1, Ret 1. Call sites: `balance::value<SUI>` 6, `balance::split<SUI>`
4, `balance::join<SUI>` 3, `pnl_of` 2, `table::contains<address, Account>`, `table::borrow<address, Account>`,
`table::borrow_mut<address, Account>`, `funding_owed_of`, `notional_of`, `coin::from_balance<SUI>`,
`object::id<Market>`, `event::emit<Closed>`. Aborts: 5 (`ENoAccount`), 13 (`ENoPosition`), 8 (`EVaultInsolvent`).

* kit v0.10.0: **prefix proved** — `settleGuardProgram` / `settleGuard_exec` (instructions 0–30): `accounts.contains`
  else abort 5; `table::borrow` + `ReadRef` → local 18; `ImmBorrowLoc` + `Account.size > 0` else abort 13; on
  success `pc = 31` (a `ret` sentinel in the program), empty stack, state unchanged. Machine additions: `AccountState`,
  `addr`/`ctxRef`/`acctRef`/`acctVal`/`acctField k`, `acctPresent`/`acct`, `tableContains`, `tableBorrow`,
  `immBorrowLoc`.
* Not yet proved in `settle_close` (instructions 31–245): `borrow_mut` + `Pack` of the updated `Account` (new
  `funding_entry`, collateral), the `u128` fee (`notional * open_fee_bps / 10000`), `Balance<SUI>` `split`/`join`/
  `value` on `vault`/`liquidity`/`settle`, `debit = loss + owed`, `pay`, `fee_eff`, `payout`, `coin::from_balance`,
  `object::id<Market>`, `event::emit<Closed>`, the remaining 6 `BrFalse` branches. Machine still needs a
  `Balance`/`Coin` model (split/join/value conservation) and `event::emit`/`object::id` as instructions.

* kit v0.11.0: **instructions 31–78 proved** — `settleCalcProgram` / `settleCalc_exec`: `acc_now`, `owed`, `gain`,
  `loss` in locals 15/12/13 at `pc = 79` with empty stack (local 8 is emptied by `MoveLoc 8` at 49); exit via `ret`
  sentinel, fuel 60 (branch lengths 44/43).
* kit v0.10.1: machine prep — `callFundingOwed` (`Call funding_owed_of`) and the `fundingOwed` model moved to
  `Spec/PerpsDefs.lean`. Instructions 31–78 were proved in kit v0.11.0. Kit v0.12.0 adds the `Balance<SUI>`/`Coin<SUI>` model with
  conservation (`splitVault_conserves`, `joinVault_conserves` over `Market.vault`) and the instructions
  `balSplitField`/`balValueField`/`balJoinField`/`balValue`/`balSplit`/`balJoin`/`coinFromBalance`/`objectIdMarket`/
  `emitClosed`, i.e. the machine side of instructions 79–245; the **proof of 79–245 itself is still not done**
  (`borrow_mut` + `Pack` of the updated `Account`, the fee as `u64`, `debit`/`pay`/`fee_eff`/`payout`, the 6 remaining
  `BrFalse` branches).

* kit v0.13.0: **instructions 79–99 proved** (`settleFeeProgram` / `settleFee_exec`): `notional_of(size, price)`,
  the fee `notional * open_fee_bps / 10000` in `u128` cast to `u64` (local 10) and `settle = vault.split(collateral)`
  (local 19), conditional on the `u128` mul check and `collateral ≤ vault`; postcondition includes the conservation
  `vault' + collateral = vault` on `toNat`. **100–245 still open** (`debit`, `pay`, `fee_eff`, `payout`,
  `borrow_mut` + `Pack` of the updated `Account`, `coin::from_balance`, `object::id<Market>`, `event::emit<Closed>`,
  6 `BrFalse` branches).

* kit v0.14.0: **instructions 100–123 proved** (`settleGainProgram` / `settleGain_exec`): the `gain > 0` block —
  `balance::value(liquidity) ≥ gain` else abort 8, `settle.join(liquidity.split(gain))`; falls to pc 124 (also the
  `gain = 0` skip), liquidity conservation in `toNat`, `settle` grows by `gain`. **124–245 still open**: `debit` sum,
  `pay`, `fee_eff`, `payout`, `borrow_mut` + `Pack` of the updated `Account`, `coin::from_balance`,
  `object::id<Market>`, `event::emit<Closed>`.

* kit v0.15.0: **instructions 124–142 proved** (`settlePayProgram` / `settlePay_exec`): `debit = loss + owed` (u128),
  `pay = min(settle.value(), debit)` into local 5. **143–245 still open**: the `pay > 0` / `fee_eff > 0`
  `liquidity`/`insurance` joins, `is_long` long_size/short_size decrement, `borrow_mut` + `Pack` of the `Account`
  (zeroed fields), `payout = settle.value()`, `coin::from_balance`, `object::id<Market>`, `event::emit<Closed>`.

* kit v0.16.0: **instructions 156–168 proved** (`settleFeeEffProgram` / `settleFeeEff_exec`):
  `fee_eff = min(fee, settle.value())` into local 11. **143–155 and 169–245 still open**: the `pay > 0` join into
  `liquidity`, `fee_eff > 0` join into `insurance` (needs the `insurance` field in `MarketState`), the `is_long`
  long_size/short_size decrement, `borrow_mut` + `Pack` of the zeroed `Account`, `payout`, `coin::from_balance`,
  `object::id<Market>`, `event::emit<Closed>`, `ret`.

* kit v0.17.0: **instructions 143–155 proved** (`settlePayJoinProgram` / `settlePayJoin_exec`): `pay` to local 16 and
  the `pay > 0` join `liquidity.join(settle.split(pay))`, exit `pc = 156`. **169–245 still open**: the `fee_eff > 0`
  join into `insurance` (needs the `insurance` field, handle 24, in `MarketState`), the `is_long` decrement of
  `long_size`/`short_size`, `borrow_mut` + `Pack` of the zeroed `Account`, `payout`, `coin::from_balance`,
  `object::id<Market>`, `event::emit<Closed>`, `ret`.

* kit v0.18.0: **instructions 169–204 proved** (`settleCloseStepProgram` / `settleCloseStep_exec`): the `fee_eff > 0`
  join into `insurance` (new field 10 in `MarketState`) and the `is_long` decrement of `long_size`/`short_size`, exit
  `pc = 205`. **205–245 still open**: `table::borrow_mut` + `Pack` of the zeroed `Account` (size, entry_price,
  collateral, funding_entry := 0), `payout = settle.value()`, `coin::from_balance`, `object::id<Market>`,
  `Pack Closed` + `event::emit<Closed>`, `MoveLoc 14; Ret`.

* kit v0.19.0: **instructions 205–245 proved** (`settleCloseFinishProgram` / `settleCloseFinish_exec`):
  `table::borrow_mut` + zeroing of the `Account` fields, `payout`, `coin::from_balance`, `object::id<Market>`,
  `Pack Closed` + `event::emit<Closed>`, `Ret`. **`settle_close` (246 instructions) is bytecode-refined in full**
  (tramos 0–30, 31–78, 79–99, 100–123, 124–142, 143–155, 156–168, 169–204, 205–245).
  **Still unrefined**: `withdraw` (172), `close` (17), `liquidate` (290), `open` (310).

* kit v0.20.0: **`withdraw` instructions 0–14 proved** (`withdrawGuardProgram` / `withdrawGuard_exec`): the
  `amount > 0` guard, `Abort 1` otherwise, exit `pc = 15`. **`withdraw` 15–171 open** (172 instructions): after the
  guard it calls `price_checked`, `accrue`, `tx_context::sender` (needs a `sender` model arm yielding `.addr`),
  `table::contains`/`borrow`, `equity_of`, `funding_owed`, then splits the vault, joins `liquidity`, clears the
  account fields and returns `Coin<SUI>`.

* kit v0.21.0: **`withdraw` instructions 15–39 proved** (`withdrawGateProgram` / `withdrawGate_exec`):
  `price_checked`, `accrue` (modeled as identity on `mkt` — limitation, see `accrue_exec` for the real effect),
  `tx_context::sender`, `table::contains` and `Abort 5`. Exit `pc = 40`. **`withdraw` 40–171 open**.
  New machine arms: `callPriceChecked`, `callAccrue`, `callSender`, `freezeRef` on `.ctxRef`.

* kit v0.21.0: **`withdraw` instructions 15–39 proved** (`withdrawGateProgram` / `withdrawGate_exec`):
  `price_checked`, `accrue` (modeled as identity on `mkt` — limitation, see `accrue_exec` for the real effect),
  `tx_context::sender`, `table::contains` and `Abort 5`. Exit `pc = 40`. **`withdraw` 40–171 open**.
  New machine arms: `callPriceChecked`, `callAccrue`, `callSender`, `freezeRef` on `.ctxRef`.

* kit v0.22.0: the `callAccrue`-as-identity limitation is gone — `Ins.callAccrue` now uses `accrueModel` (proved
  equal to the bytecode by `accrue_exec`), so `withdrawGate_exec` gives `m.mkt = s'` from `hacc : accrueModel s p now
  = .ok s'`. `MarketState`/`AccountState` and the `accrue*` models live in `Spec/PerpsDefs.lean` (no import cycle).
  Open modeling note: `callPriceChecked` vs `priceCheckedProgram` equivalence is not yet a proved lemma.

* kit v0.23.0: **`withdraw` 40–97 proved** (`withdrawLedgerProgram` / `withdrawLedger_exec`): account borrow + read,
  funding accumulators (11/16), `acc_now` (8), `owed = funding_owed_of` (13), the `owed < collateral` guard (`Abort 6`),
  `free = collateral - owed` (9) and `amount ≤ free`; exits `pc = 104` / `pc = 98`. Models `withdrawAccNow`,
  `withdrawOwed`, `withdrawFree`. Note on the guard: the VM's `Lt` computes `a < b` with the first pushed operand as
  `a`, so the bytecode continues only when `owed < collateral` (strict); `withdrawLedger_exec` takes that hypothesis.
  **`withdraw` 98–171 open**.

* kit v0.24.0: **`withdraw` 135–171 proved** (`withdrawPayProgram` / `withdrawPay_exec`): `table::borrow_mut`,
  `collateral := kept`, `funding_entry := long_acc/short_acc`, `coin::take` from `vault` (new `Ins.coinTake`),
  `object::id<Market>`, `Pack Withdrawn` (new `Ins.packWithdrawn`) + `emit`, return of `[.coin amount]` at `pc = 171`.
  **`withdraw` 98–134 still open** (the `free - amount` kept computation, the `size > 0` leverage check
  `notional_of(size, price) ≤ kept * max_leverage` with `Abort 12`, and the `Abort 6` path 98–103).

* kit v0.25.0: `MarketState.maxLeverage` (field 11) added to the model; `withdraw` 98–134 (**Abort 6 path, `kept =
  free - amount`, `size > 0` leverage check `notional_of(size, price) ≤ kept * max_leverage`, `Abort 12**) is still
  open — the attempted tramo did not close (blocker: the `brFalse` `if` landing in the instruction index is not
  rewritten by `simp only`; WIP patch at `scratch/wip_withdraw_kept.patch`, tree reverted to a green state).

* kit v0.26.0: **`withdraw` 98–134 proved** (`withdrawAbort6Program` / `withdrawAbort6_exec` for 98–103 and
  `withdrawKeptProgram` / `withdrawKept_exec` for 104–134: `kept = free - amount`, `size > 0` leverage check
  `notional_of(size, price) ≤ kept * max_leverage` with the u128 overflow check, `Abort 12`, exit `pc = 135`).
  **`withdraw` (172 instructions) is bytecode-refined in full**: 0–14, 15–39, 40–97, 98–103, 104–134, 135–171.
  **Still unrefined**: `open` (~310 instr.), `close` (~316 instr.), `liquidate` (~341 instr.) and the public views
  (`poke`, `add_liquidity`, `remove_liquidity`, `deposit`, `new_market`, `set_paused`, `account_of`, `*_of`,
  `*_value`, `lp_supply`).

* kit v0.27.0: **`callPriceChecked_refines` proved** — the `Ins.callPriceChecked` arm is formally equivalent to the
  46-instruction `priceCheckedProgram` (same outcome on `pc = 0`, stack `.clockRef :: .feedRef :: t`,
  `feed = [p, ts, ma]`: yield with `r.stack ++ t` / `pc = 1`, or the same abort). The modeling note from v0.22.0 is
  closed. Remaining unrefined functions unchanged: `open` (310), `close` (17), `liquidate` (290), `deposit` (61),
  `add_liquidity` (84), `remove_liquidity` (95), `new_market` (99), `set_paused` (17), `poke` (10), `new_feed` (44),
  `set_price` (44) and the views.

* kit v0.28.0: **`close` (17 instructions) proved** (`closeProgram` / `close_exec`): `price_checked`, `price`,
  `accrue` (via `accrueModel`), `sender`, `settle_close` call (abstracted by `Ins.callSettleClose` + `M.payout`),
  `Ret`; ends at `pc = 16` with `[.coin pay]` and `mkt = s'`. **Open**: composing the 9 `settleClose*` tramos into the
  callee effect of `Ins.callSettleClose` (real payout and state update). Still unrefined: `open` (310), `liquidate`
  (290), `deposit` (61), `add_liquidity` (84), `remove_liquidity` (95), `new_market` (99), `set_paused` (17),
  `poke` (10), `new_feed` (44), `set_price` (44) and the views.

* kit v0.36.0: **`new_market` (99 instructions) refined end-to-end** in `Spec/NewMarket.lean`:
  `new_market_exec` against `newMarketModel` — the three guard groups (abort 9), the u128 `mmr * max_leverage < 10000`
  check (mul overflow by `U128.div_mul_ofU64_of_ne`, `mmr = 0` short-circuit), `object::new`, `sender`, three
  `balance::zero`, 18-field `Pack Market`, `MarketCreated` event and `transfer::share_object`; machine gains
  `balZero`, `tableNew`, `packMarket`, `packMarketCreated`, `shareMarket`, `.marketVal`, `.table`. 0 warnings;
  axioms `[propext, Classical.choice, Quot.sound]`.
* kit v0.50.0: **`.mv` container proof, CF/borrow type checker, struct/generic/ability/PTB verifier, extended compiler**:
  `Spec/MoveContainer.lean` verified minimal Sui Move v7 container (`serializeContainer`/`deserializeContainer`,
  `deserializeContainer_serializeContainer`, byte-equality checks vs `Move.Format.serialize`; axioms
  `[propext, Quot.sound]`); `Spec/MoveTypeCheckCF.lean` annotation-based type checker with locals, branches and
  borrow/reference fragment (`Spec.CF.check_sound`, `check_no_local_error`, rejections for borrow/copy/move;
  axioms `[propext, Classical.choice, Quot.sound]`); `Spec/MoveVerifier.lean` modeled structs/generics/abilities/
  visibility/PTB resource checker (`checkProgram_sound`, `ptbRun_sound`, total value + object-id uniqueness);
  `Spec/Compiler.lean` adds typed `u64/u128`+casts (`compileT_sound`), de Bruijn locals/`let` (`compileL_sound`)
  and verified inline calls (`compileF_sound`). `lake build` 104 jobs, 0 warnings; `lskTool test` 20/20 +
  market.mv PASS. TCB boundaries documented per file (container metadata/full codec, borrow graph/fixpoint,
  full Move verifier/PTB runtime, recursion/call ABI).
* kit v0.49.0: **formal bytecode codec, fragment type checker, expanded compiler**: `Spec/MoveCodec.lean`
  verified byte-level serializer/decoder for the `Spec.Ins` subset (real Move opcodes/LE/ULEB, v7 abort pair;
  `decodeIns_encodeIns`, `decodeIns_append_encode`, `decodeBody_encodeBody`, `arithBody_roundtrip`,
  `compileArith_roundtrip`; full `.mv` container remains leansui-trusted/tested); `Spec/MoveTypeCheck.lean`
  verified stack/type checker for the branch-free fragment (`typeStep_sound`, `typed_step_cons`,
  `exec_typed_aux`, `typeCheck_sound`, `typeCheck_no_stack_error`, `U64Code.typeCheck_ok`; not a full Move
  verifier); `Spec/Compiler.lean` adds `Expr.div`, `BExpr` (tt/ff/lt/le/gt/ge/eq/beq/not, `compileB_sound`)
  and `CExpr` conditionals with absolute branch targets (`compileC_sound`, untaken-branch overflow ignored);
  `Spec/CompilerEmit.lean` end-to-end check now 15 checks. `lake build` 98 jobs, 0 warnings; axioms
  `[propext, Classical.choice, Quot.sound]`.
* kit v0.48.0: **verified Lean→Move-bytecode compiler pilot**: `Spec/Compiler.lean` defines
  `Expr := const | add | sub | mul`, `compile : Expr → List Ins`, `eval : Expr → Option UInt64` and proves
  `compile_sound_ok`/`compile_sound_overflow`/`compile_sound_exec_*` against `Spec.exec` (overflow modelled
  exactly, axioms `[propext, Classical.choice, Quot.sound]`); `Spec/MoveEmit.lean` serializes `List Spec.Ins`
  bodies to real Move v7 `.mv` bytes with `Move.Format.serialize`, remaps branches/aborts and roundtrips via
  `Spec.Decode` (`12` self-test checks; `sui move disassemble` accepts emitted modules); `Spec/CompilerEmit.lean`
  checks the full Lean expr → `.mv` → decode pipeline (`6` checks). `lake build` 94 jobs, 0 warnings.
  TCB boundary: compiler soundness is formal against `Spec.exec`; `.mv` serializer uses trusted leansui codec
  plus executable roundtrip/disassembler checks (no serialized-byte theorem yet).
* kit v0.47.0: **all entry thresholds closed; module bundle consolidated**: `liquidate_exec` has no
  `hmulMMR`/`hmul100` hypotheses (overflow-aware `liqAfterCalc` with `liq_mmr_overflow` pc 86 and
  `liq_mul100_overflow` pc 105); `close_exec` is unconditional over the honest `closeModel`
  (`callPriceChecked` abort 3/2 → `accrueModel` → `settleCloseModel`, no `hp/hts/hage/hacc/s'`);
  `withdrawProgram` moved to `Spec/Perps` to break the import cycle, `MarketModuleRefines` now carries
  `withdraw_exec` directly and `MarketModuleRefinesFull` is a compatibility abbreviation.
  `lake build` 88 jobs, 0 warnings; `lskTool test` 20/20 + market.mv PASS.
* kit v0.46.0: **overflow-aware summary arms close the `CallSide` gap completely**: `Spec/MoveVM` arms
  `.callFundingOwed`/`.callFundingDelta` use `fundingOwedStep`/`fundingDeltaStep` (`Spec/PerpsDefs`, `mulU128` in
  `Spec/U128`) and abort `.arithmeticOverflow` exactly when the bytecode `Mul` checks fail; `Spec/Perps` gains
  `fundingOwed_exec_overflow`/`fundingDelta_exec_overflow` and updated `accrueModel`; `Open`/`Liquidate`/
  `SettleClose`/`Withdraw` models include the `fundingOwedSafe`/overflow branch; frames are unconditional:
  `callSide_universal` and `frameExec_simulates` without `CallSide`/`SafeCall`. `lake build` 88 jobs, 0 warnings;
  `lskTool test` 20/20 + market.mv PASS (39 bodies, withdraw 172/172).
* kit v0.45.0: **`FrameSide`**: maximal discharge of `CallSide`. `MulCheck`/fits characterization; pnl, notional,
  fundingDelta `h1` and all other call payloads discharged unconditionally; `SafeCall` isolates only the two
  partial u128 products (`fundingOwed size*(acc-entry)` and `fundingDelta (price*rate)*elapsed`);
  `callSide_of_safe`, `frameExec_simulates_of_safe`; `not_callSide_universal` proves `CallSide` is not universal.
  `lake build` 88 jobs, 0 warnings. Remaining gap: `callFundingOwed`/`callFundingDelta` summary arms ignore
  u128 Mul overflow (callee aborts) so those two arms need overflow-aware summary/models for a fully
  unconditional simulation.
* kit v0.44.0: **nested frame-stack semantics** in `Spec/FrameExec.lean`: real caller-frame stack with
  `frameStep`/`frameExec`, nested callee execution, `ret` splicing via `returnTo`, termination via `frameMeasure`,
  `frameExec_simulates` (under `CallSide` along reachable states), and end-to-end `open_frame_exec`,
  `liquidate_frame_exec`, `withdraw_frame_exec`, `settleClose_frame_exec`; `MarketRuntime` updated with
  unconditional accrue coverage (`market_runtime_accrue_unconditional`) and arbitrary-pc `call_arms_covered_at`.
  `lake build` 86 jobs, 0 warnings. Remaining honest gap: `CallSide` arithmetic/stack side conditions are not
  discharged globally.
* kit v0.43.0: **Layer-4/6 gap closure**: `Spec/FrameAccrueTerm.lean` (`accrue_terminates`, unconditional
  `frame_callAccrue_total`/`frameFor_callAccrue_total`), `Spec/FrameGeneral.lean` (`frameFor_call*_at` for
  arbitrary code/pc, all 9 calls), `Spec/MarketWithdraw.lean` (`MarketModuleRefinesFull` including `withdraw_exec`),
  `PerpsDecode` now checks `withdraw` as a full 172/172 body, and `lskTool test` runs the `market.mv` check
  (`PASS … 39 bodies equal their Spec literals; withdraw: 172/172 …`). `lake build` 84 jobs, 0 warnings.
* kit v0.42.0: **`withdraw_exec` closed end-to-end** in `Spec/Withdraw.lean` (`withdrawInit`,
  `withdrawModel`, `withdraw_exec` over the full 172-instruction `withdrawProgram` composing the six tramo
  theorems; amount 0 abort 1, price abort 3/2, accrue error, absent abort 5, owed/free abort 6, leverage guard
  with exact u128 Mul overflow check abort 12/arithmeticOverflow, vault take abort `0x2000b`, account update and
  `Withdrawn`; `.ok` gives `pc = 171`, stack `[.coin amount]`, final market/account; unconditional). `lake build`
  78 jobs, 0 warnings; axioms `[propext, Classical.choice, Quot.sound]`.
* kit v0.41.0 (layer 6): **module composition and bytecode link** in `Spec/MarketModule.lean`,
  `Spec/PerpsDecode.lean`, `Spec/MarketRuntime.lean`, `Spec/Market.lean`: module inventory
  (`MarketEntry.program_length`) and `market_module_refines` bundle; decoder from the compiled
  `market.mv` to `Spec.Ins` with `checkMarketFile` verified on the real module (38 full bodies + `withdraw` six
  tramo slices: all equal); runtime coverage of all 9 local calls (`CallFrames`), all 25 framework arms
  (`Framework`), and `market_programs_runtime_covered`. `lake build` 76 jobs, 0 warnings. Gap found: `withdraw`
  still has only its six tramo theorems, no single `withdraw_exec` composition yet.
* kit v0.40.0 (layer 5): **Sui framework specs** in `Spec/FrameworkBalance.lean`, `Spec/FrameworkTable.lean`,
  `Spec/FrameworkHost.lean` (aggregated by `Spec/Framework.lean`): explicit specs and `step`-arm implementation
  theorems for `balance::{split,join,value,zero}`, `coin::{value,into_balance,take,from_balance}`,
  `table::{contains,borrow,borrow_mut,add,new}`, `clock::timestamp_ms`, `tx_context::sender`,
  `object::{id,new,delete}`, `event::emit`, `transfer::share_object`. `lake build` 68 jobs, 0 warnings.
* kit v0.39.0 (layer 4): **call frames** in `Spec/FramePriceAccrue.lean`, `Spec/FrameMath.lean`,
  `Spec/FrameSettle.lean`, `Spec/CallFrames.lean`: `frameFor`/`CallFrame.run` execute each local callee's actual
  bytecode program (`price_checked`, `accrue`, `pnl_of`, `equity_of`, `funding_rate_bps`, `funding_owed_of`,
  `funding_delta`, `notional_of`, `settle_close`) and splice its result into the caller; `frameFor_call*` proves
  exact agreement with the summary `step` (`.ok` ↔ `.yield`, same errors). `accrue` conditional on termination.
  `lake build` 60 jobs, 0 warnings.
* kit v0.38.0: **`open` (310 instructions) refined end-to-end** in `Spec/Open.lean`:
  `open_exec` (`OpenExec (openInit …) (openModel …)`, unconditional): paused (11), size 0 (1), size > max_size (7),
  price 0/stale (3/2), `accrueModel` error, absent account (5), flip guard (14), `owed < collateral` (6), new_size
  overflow/max_size, entry computation (`rec.size = 0 → price` else weighted average in u128), notional/fee checks,
  fee guard, leverage guard (12), fee > 0 vault→insurance split/join with overflow/`0x2000b`, long/short size add
  overflow, account writes (size, is_long, entry_price, collateral, funding_entry), `Opened` event and `Ret`
  (`pc = 309`). Machine gains `packOpened` and `AccountState.write` field 1 (`is_long`). Axioms
  `[propext, Classical.choice, Quot.sound]`; `lake build` 0 warnings; lskTool test 20/20. **Every entry point of
  `perps::market` is now bytecode-refined.**
* kit v0.37.0: **`liquidate` (290 instructions) refined end-to-end** in `Spec/Liquidate.lean`:
  `liquidate_exec` (`LiqExec (liquidateInit …) (liquidateModel …)`): price_checked/accrue/presence (aborts 3/2,
  accrue error, 5), `size > 0` (13), `acc_now`, `owed`/`equity`/`notional`, MMR guard `equity*10000 < notional*mmr_bps`
  (10), `raw_bounty`/`bounty`, `gain`/`loss` via `pnl_of`, `vault.split(collateral)` (`0x2000b`), the `gain > 0`
  liquidity split/join (8, overflow), `debit`/`pay` (`liq_pay_settle`/`liq_pay_debit`), `pay > 0` liquidity join,
  `rest = settle - bounty` underflow and `rest > 0` insurance join, size decrement overflow, account zeroing via
  `borrow_mut`, `coin::from_balance`, `Liquidated` event and `Ret`. Hypotheses: the two VM u128 mul checks
  (`notional * mmr_bps`, `notional * 100`); literal pc 224 corrected to `balSplit`; payout corrected to `bounty`.
  Axioms `[propext, Classical.choice, Quot.sound]`; `lake build` 0 warnings; lskTool test 20/20. **Still unrefined:
  `open` (310 instructions)** (the rest of the module is proved since v0.36.0).
* kit v0.35.0: **`remove_liquidity` (95 instructions) refined end-to-end** in `Spec/RemoveLiquidity.lean`:
  `remove_liquidity_exec` against `removeLiquidityModel` — LpShare unpack, market-id equality via the abstract
  bit (`rightMarket`, abort 15), shares > 0 / shares ≤ lp_supply (abort 9), payout = shares * liquidity /
  lp_supply in u128 with mul-overflow and div-by-zero handled, payout ≤ total (abort 8), lp_supply -= shares,
  coin::take on liquidity, UID delete, LiquidityRemoved event, Coin<SUI> return; machine gains
  `unpackLpShare`, `objectDelete`, `coinTakeLiq`. 0 warnings; axioms `[propext, Classical.choice, Quot.sound]`.
* kit v0.34.0: **`add_liquidity` (84 instructions) refined end-to-end** in `Spec/AddLiquidity.lean`
  (unconditional): `add_liquidity_exec` against `addLiquidityModel` — amount > 0, first-LP shares = amount vs
  `amount * lp_supply / liquidity` (u128 mul/div, div-by-zero and mul-overflow checked), shares > 0, liquidity join
  overflow, lp_supply add overflow, LiquidityAdded event, LpShare return; machine gains `packLiquidityAdded`,
  `packLpShare`, `.lpVal`. 0 warnings; axioms `[propext, Classical.choice, Quot.sound]`.
* kit v0.33.0: **`deposit` (61 instructions) refined end-to-end** in `Spec/Deposit.lean` (unconditional):
  `deposit_exec` against `depositModel` — amount 0 abort 1, account create (`Pack Account` + `table::add`) or
  collateral update (`borrow_mut` + `Add`, overflow abort), vault join (`coin::into_balance` +
  `balance::join`, overflow abort), `Deposited` event; machine gains `coinValue`, `coinIntoBalance`,
  `packAccount`, `tableAdd`. 0 warnings; axioms `[propext, Classical.choice, Quot.sound]`.
* kit v0.32.0: **`lp_supply`, `shares_of`, `set_paused`, `set_price`, `new_feed` refined end-to-end** in
  `Spec/Small.lean` (5 more functions; `MarketState`/`M` extended with `lpSupply`, `mmrBps`, `maxSize`, `paused`,
  `senderIsAdmin` — the abstract admin-address equality bit — and `share`; `admin` checked under that hypothesis,
  feed state represented by `M.feed = [price, ts, max_age]`). 0 warnings; axioms
  `[propext, Classical.choice, Quot.sound]`.
* kit v0.31.0: **`poke` (10 instructions) and 16 views refined end-to-end** in `Spec/Small.lean`:
  `poke_exec`; `long_size`/`short_size`/`funding_long`/`funding_short`/`last_funding_ms`;
  `vault_value`/`liquidity_value`/`insurance_value`; `feed_price`/`feed_ts`; `size_of`/`is_long_of`/
  `entry_price_of`/`collateral_of`; `account_of` (abort `0x20005` when absent); `has_account`.
  `lakefile.toml` now lists `Spec.SettleClose` and `Spec.Small` in `defaultTargets`. 0 warnings; axioms
  `[propext, Classical.choice, Quot.sound]`.
* kit v0.30.0: **`settle_close` composition closed** — `Spec/SettleClose.lean` proves `settleClose_exec`
  (`exec settleCloseProgram 246` matches `settleCloseModel`, with `settleCloseAcct` zeroing the account and
  `settleClose_absent` for abort 5) and the `Ins.callSettleClose` arm now applies the model (no `M.payout`
  abstraction). `close_exec` is updated: `close` ends with the model's post state, zeroed account and real
  `Coin<SUI>` payout (or the model's error). Axioms: `[propext, Classical.choice, Quot.sound]`; 0 warnings.

Next: the rest of layer 2 (borrowing a local struct by reference, `Pack`/`Unpack` of `Market`/`Account`, `Table`
borrow, `balance`/`coin` references), then layer 3 (`Pack`/`Unpack` of `Account`, events), layer 4 (`Call` frames to `price_checked`, `accrue`,
`settle_close`), layer 5 (the ~16 framework function specs, generic in `SUI`/`Account`), layer 6 (composition of
`open`/`close`/`liquidate`). `open`/`close`/`liquidate` are still NOT refined.

## Per-function measurement

| function | instr | distinct opcodes | in `Spec.Ins` | missing opcodes |
|---|---:|---:|---:|---|
| `open` | 310 | 30 | 20 | `Call CastU128 CastU64 Div FreezeRef Gt ImmBorrowLoc LdConst Le Pack` |
| `liquidate` | 290 | 29 | 17 | `Call CastU128 CastU64 Div FreezeRef Ge Gt ImmBorrowLoc LdConst LdU128 MutBorrowLoc Pack` |
| `settle_close` | 246 | 28 | 16 | `Call CastU128 CastU64 Div FreezeRef Ge Gt ImmBorrowLoc LdConst LdU128 MutBorrowLoc Pack` |
| `withdraw` | 172 | 24 | 16 | `Call CastU128 FreezeRef Gt ImmBorrowLoc LdConst Le Pack` |
| `accrue` | 90 | 18 | 14 | `Call CastU128 Gt LdU128` |
| `add_liquidity` | 84 | 25 | 16 | `Call CastU128 CastU64 Div FreezeRef Gt ImmBorrowLoc LdConst Le MutBorrowLoc` |
| `deposit` | 61 | 22 | 15 | `Call FreezeRef Gt ImmBorrowLoc LdConst LdU128 Pack` |
| `price_checked` | 46 | 18 | 13 | `Call CastU64 FreezeRef Gt ImmBorrowLoc LdConst Le Pop` |
| `pnl_of` | 44 | 16 | 11 | `Call CastU128 CastU64 Div FreezeRef Gt ImmBorrowLoc LdConst` |
| `funding_owed_of` | 40 | 17 | 11 | `Call CastU64 Div FreezeRef Gt ImmBorrowLoc LdConst LdU128 Pop` |
| `funding_rate_bps` | 39 | 16 | 11 | `Call CastU128 CastU64 Div FreezeRef Gt ImmBorrowLoc LdConst` |
| `equity_of` | 38 | 13 | 9 | `Call FreezeRef Gt ImmBorrowLoc LdConst` |
| `close` | 17 | 6 | 4 | `Call FreezeRef` |
| `funding_delta` | 13 | 6 | 3 | `Call CastU128 Div` |
| `notional_of` | 8 | 6 | 3 | `Call CastU128 CastU64 LdU128` |

`open`/`close`/`liquidate` also call (the `Call`/`CallGeneric` sites counted per function: `open` 13,
`settle_close` 23, `liquidate` 25, `close` 5, `accrue` 2):

* local functions: `price_checked`, `accrue`, `funding_rate_bps`, `funding_delta`, `funding_owed_of`,
  `notional_of`, `pnl_of`, `equity_of`, `settle_close`;
* Sui framework, **generic**: `balance::join<SUI>`, `balance::split<SUI>`, `balance::value<SUI>`,
  `coin::from_balance<SUI>`, `coin::take<SUI>`, `coin::into_balance<SUI>`, `coin::value<SUI>`,
  `table::borrow<address, Account>`, `table::borrow_mut<address, Account>`, `table::add<address, Account>`,
  `table::contains<address, Account>`, `transfer::public_transfer<LpShare>`;
* Sui framework, non-generic: `clock::timestamp_ms`, `tx_context::sender`, `object::id<Market>`,
  `event::emit<Opened|Closed|Liquidated|Deposited|Withdrawn>`.

## What closing it requires, in the order it must be built

1. **Pure opcodes of u64/u128 arithmetic and comparisons**: `Div`, `Gt`, `Ge`, `Le`, `LdConst`/`LdU128`
   (constant pool), `CastU64`/`CastU128` (truncating casts), with the Lean lemmas that relate the u64/u128 floor
   division of the bytecode to the `Nat` division of `Perps.*`. A concrete prerequisite found while starting this
   layer: **Lean core has no `UInt128`** (only `UInt8/16/32/64` and `BitVec n`), so the machine needs its own
   128-bit layer (a `BitVec 128` wrapper or a `Nat`-modulo wrapper) with `+`, `*` (aborting on overflow as the
   VM does), floor `/` and the `toNat` lemmas before `CastU128`, `LdConst(u128)` and `Div` can even be
   stated.
2. **Locals by reference and references**: `ImmBorrowLoc`, `MutBorrowLoc`, `FreezeRef`; the machine today has two
   locals with no borrow tracking, so it needs a reference kind (`&T`, `&mut T`, frozen) and the Move borrow
   discipline (no `&mut` while borrowed, moves out of locals) to state what `FreezeRef` preserves.
3. **Struct values**: `Pack`/`Unpack` for `Account`, `Opened`, `Closed`, `Liquidated`, `Deposited`, `Withdrawn`
   (the events need `drop`), typed fields (`Account.funding_entry : u128`, `Market` with three `Balance<SUI>` and a
   `Table`), and `VecLen`/`VecImmBorrow` are **not** used by this module (checked: no `Vec*` opcode appears) — one
   less layer than `accept` had.
4. **Call frames**: `Call` to local functions (non-recursive in this module) with return pc, locals base and
   return types; `open` needs a call tree of depth 3 (`open → accrue → funding_rate_bps → ...`).
5. **Cross-module function specs with generics**: one `ModuleSpec`-style instance per framework function above,
   instantiated at `SUI`/`Account`, stating the balance/table/clock/event effects (e.g. `balance::split` removes
   `amount` from the balance and returns a balance of `amount`; `table::borrow_mut` returns a reference to the
   account with its invariants; `coin::from_balance` turns a balance into a coin; `event::emit` does not touch
   state). This is where the refinement meets the `Perps` formulas: the proof of `notional_of`, `pnl_of`,
   `funding_owed_of`, `equity_of` at bytecode level instantiates those specs on the concrete instructions.
6. **Abort codes**: `LdConst` + `Abort` for codes 1..15 (the machine already has `Abort (code : UInt64)`), and the
   ordering of the checks as compiled (guards first, freshness in `price_checked`, `EMaxLeverage` after the fee
   split).

Estimate, honestly: this is not a single-round change. The kit's machine covers ~23 opcodes over a two-local,
one-object state and proved 3 small programs; `open` alone is 310 instructions over a typed shared object with a
table, three balances, u128 cancellation-free arithmetic and 13 call sites, and the three entry points pull in
~1,100 instructions of compiled code plus ~16 framework specs. It is the same class of work as running the Move
Prover on the module (`spec fun open ...` with `aborts_if`), and it would be done in the layer order above, one
layer per round: L1+L2 (`div/gt/ge/le/const/casts`, `ImmBorrowLoc`/`FreezeRef`) with the pure-function proofs
first — `notional_of` (8 instructions) and `funding_delta` (13) are the natural first targets because their
bytecode uses only L1 opcodes — then L3 (`Pack`/`Unpack`), then L4 (frames), then L5 (module specs), and only then
the composition to `open`/`close`/`liquidate`.

**Current status (kit v0.47.0):** every entry point of `perps::market` is bytecode-refined, including `open`
(310/310), `liquidate` (290/290), `settle_close` (246/246), `withdraw` (172/172, end-to-end `withdraw_exec` in
`Spec/Withdraw.lean`), `close` (17/17), `deposit`, `add_liquidity`, `remove_liquidity`, `new_market`, `poke`, the
small setters/getters and the views. All entry theorems are unconditional (no arithmetic/overflow hypotheses):
`open_exec`, `close_exec` over `closeModel`, `liquidate_exec`, `settleClose_exec`, `withdraw_exec`, etc. Layers 4–6 are implemented: call-frame equivalences (`CallFrames`,
`FrameGeneral` arbitrary code/pc, `FrameAccrueTerm` unconditional accrue termination), Sui framework specs
(`FrameworkBalance`/`FrameworkTable`/`FrameworkHost`), module composition (`MarketModule`, `MarketWithdraw`,
`MarketRuntime`) and a compiled-bytecode decoder check (`PerpsDecode.checkMarketPrograms`; `lskTool test` reports
39 full bodies equal their `Spec` literals including `withdraw` 172/172).

What is NOT claimed anywhere in this repo: that any theorem in `Program.lean` is about the bytecode. The link
between the Move code and the model in `Spec/` is the decoder check in `Spec/PerpsDecode.lean` and `lskTool test`;
the legacy `Program.lean` model is still linked only by its unit test `pure_math_matches_the_model`.
