/-!
# Perpetuals market: the formulas and their invariants

`Move/sources/market.move` (`perps::market`) is the Sui package. Its pure functions are `notional_of`, `pnl_of`,
`funding_rate_bps`, `funding_delta`, `funding_owed_of` and `equity_of`; the defs below are those functions read off
the Move source (integer floor division, `SIZE = 1e6`, `BPS = 10000`, `HOUR = 3_600_000`).

What is proved here:

* `gain_long_formula` / `gain_short_formula`: the gain of a position is the favourable price move `size * Δ / SIZE`;
* `gain_mul_loss_eq_zero`: a price move is a gain or a loss for one position, never both;
* `gain_mono_long` / `gain_mono_short`: a gain is monotone in the favourable direction of the price;
* `fundingRate_zero_balanced`: balanced open interest pays no funding;
* `skew_le_total` and `fundingRate_le_cap`: the funding rate is at most `funding_bps` per hour;
* `fundingDelta_zero_rate` and `fundingDelta_mono_elapsed`: a zero rate accrues nothing and time only adds;
* `fundingOwed_mono_acc`: the funding owed grows with the accumulator of the position's side;
* `equity_antitone_owed`: equity never grows when the funding owed grows;
* `equity_le_collateral_add_gain`: equity is at most `collateral + gain`.

The refinement against the compiled bytecode is not claimed here: what is proved is the pure arithmetic that
`move`'s `public fun`s export (a Move unit test, `pure_math_matches_the_model`, checks the same numbers against
the implementation).
-/

namespace Perps

def SIZE : Nat := 1_000_000
def BPS : Nat := 10_000
def HOUR_MS : Nat := 3_600_000

/-- `notional_of`: `size * price / 1e6` (MIST). -/
def notional (size price : Nat) : Nat := size * price / SIZE

/-- `pnl_of`: the gain of a position from `entry` to `mark`, 0 when the price moved against it. -/
def gain (size entry mark : Nat) (isLong : Bool) : Nat :=
  let hi := if isLong then mark else entry
  let lo := if isLong then entry else mark
  if hi ≤ lo then 0 else size * (hi - lo) / SIZE

/-- The loss: `pnl_of` with the two prices swapped (`pnl_of(size, mark, entry, is_long)` in Move). -/
def loss (size entry mark : Nat) (isLong : Bool) : Nat := gain size mark entry isLong

/-- `equity_of`: `collateral + gain - loss - funding_owed`, floored at 0. -/
def equity (coll size entry mark : Nat) (isLong : Bool) (owed : Nat) : Nat :=
  if coll + gain size entry mark isLong ≤ loss size entry mark isLong + owed then 0
  else coll + gain size entry mark isLong - loss size entry mark isLong - owed

/-- `|long - short|`. -/
def skew (long short : Nat) : Nat := if long ≥ short then long - short else short - long

/-- `funding_rate_bps`: `funding_bps * |long - short| / (long + short)`. -/
def fundingRate (long short fb : Nat) : Nat :=
  let total := long + short
  if total = 0 then 0 else fb * skew long short / total

/-- `funding_delta`: `price * rate_bps * elapsed / (10000 * 3_600_000)`. -/
def fundingDelta (price rate elapsed : Nat) : Nat := price * rate * elapsed / (BPS * HOUR_MS)

/-- `funding_owed_of`: `size * (acc - entry) / 1e6`. -/
def fundingOwed (size acc entry : Nat) : Nat :=
  if acc ≤ entry then 0 else size * (acc - entry) / SIZE

theorem gain_long_of_le {size entry mark : Nat} (h : mark ≤ entry) : gain size entry mark true = 0 := by
  unfold gain
  simp [h]

theorem gain_long_of_ge {size entry mark : Nat} (h : entry ≤ mark) :
    gain size entry mark true = size * (mark - entry) / SIZE := by
  unfold gain
  rcases Nat.eq_or_lt_of_le h with rfl | hlt
  · simp
  · have hm : ¬ (mark ≤ entry) := Nat.not_le.mpr hlt
    simp [hm]

theorem gain_short_of_le {size entry mark : Nat} (h : mark ≤ entry) :
    gain size entry mark false = size * (entry - mark) / SIZE := by
  unfold gain
  rcases Nat.eq_or_lt_of_le h with rfl | hlt
  · simp
  · have hm : ¬ (entry ≤ mark) := Nat.not_le.mpr hlt
    simp [hm]

theorem gain_short_of_ge {size entry mark : Nat} (h : entry ≤ mark) : gain size entry mark false = 0 := by
  unfold gain
  simp [h]

theorem gain_long_formula {size entry mark : Nat} (h : entry ≤ mark) :
    gain size entry mark true = size * (mark - entry) / SIZE := gain_long_of_ge h

theorem gain_short_formula {size entry mark : Nat} (h : mark ≤ entry) :
    gain size entry mark false = size * (entry - mark) / SIZE := gain_short_of_le h

theorem gain_mul_loss_eq_zero (size entry mark : Nat) (isLong : Bool) :
    gain size entry mark isLong * loss size entry mark isLong = 0 := by
  cases isLong with
  | true =>
    by_cases h : mark ≤ entry
    · rw [gain_long_of_le h]; simp
    · have h2 : entry ≤ mark := Nat.le_of_not_le h
      have hl : loss size entry mark true = 0 :=
        gain_long_of_le (size := size) (entry := mark) (mark := entry) h2
      rw [hl]; simp
  | false =>
    by_cases h : entry ≤ mark
    · rw [gain_short_of_ge h]; simp
    · have h2 : mark ≤ entry := Nat.le_of_not_le h
      have hl : loss size entry mark false = 0 :=
        gain_short_of_ge (size := size) (entry := mark) (mark := entry) h2
      rw [hl]; simp

theorem gain_mono_long {size entry m1 m2 : Nat} (h1 : entry ≤ m1) (h2 : m1 ≤ m2) :
    gain size entry m1 true ≤ gain size entry m2 true := by
  rw [gain_long_formula h1, gain_long_formula (Nat.le_trans h1 h2)]
  exact Nat.div_le_div_right (Nat.mul_le_mul_left size (Nat.sub_le_sub_right h2 entry))

theorem gain_mono_short {size entry m1 m2 : Nat} (h1 : m2 ≤ m1) (h2 : m1 ≤ entry) :
    gain size entry m1 false ≤ gain size entry m2 false := by
  rw [gain_short_formula h2, gain_short_formula (Nat.le_trans h1 h2)]
  exact Nat.div_le_div_right (Nat.mul_le_mul_left size (Nat.sub_le_sub_left h1 entry))

theorem fundingRate_zero_balanced (s fb : Nat) : fundingRate s s fb = 0 := by
  unfold fundingRate skew
  simp

theorem skew_le_total (long short : Nat) : skew long short ≤ long + short := by
  unfold skew
  split <;> omega

theorem fundingRate_le_cap (long short fb : Nat) : fundingRate long short fb ≤ fb := by
  unfold fundingRate
  by_cases ht : long + short = 0
  · simp [ht]
  · simp only [ht, ite_false]
    have hS : 0 < long + short := Nat.pos_of_ne_zero ht
    have hle : fb * skew long short ≤ fb * (long + short) := Nat.mul_le_mul_left fb (skew_le_total long short)
    have heq : fb * (long + short) / (long + short) = fb := by
      rw [Nat.mul_comm fb (long + short)]
      exact Nat.mul_div_right fb hS
    calc fb * skew long short / (long + short)
        ≤ fb * (long + short) / (long + short) := Nat.div_le_div_right hle
      _ = fb := heq

theorem fundingDelta_zero_rate (price elapsed : Nat) : fundingDelta price 0 elapsed = 0 := by
  unfold fundingDelta
  simp

theorem fundingDelta_mono_elapsed {price rate e1 e2 : Nat} (h : e1 ≤ e2) :
    fundingDelta price rate e1 ≤ fundingDelta price rate e2 := by
  unfold fundingDelta
  exact Nat.div_le_div_right (Nat.mul_le_mul_left (price * rate) h)

theorem fundingOwed_zero_before_entry (size entry : Nat) : fundingOwed size entry entry = 0 := by
  unfold fundingOwed
  simp

theorem fundingOwed_mono_acc {size entry a1 a2 : Nat} (h : a1 ≤ a2) :
    fundingOwed size a1 entry ≤ fundingOwed size a2 entry := by
  unfold fundingOwed
  by_cases h1 : a1 ≤ entry
  · simp [h1]
  · have h2 : ¬ (a2 ≤ entry) := fun hc => h1 (Nat.le_trans h hc)
    simp only [h1, h2, ite_false]
    exact Nat.div_le_div_right (Nat.mul_le_mul_left size (Nat.sub_le_sub_right h entry))

theorem equity_antitone_owed {coll size entry mark : Nat} {isLong : Bool} {o1 o2 : Nat} (h : o1 ≤ o2) :
    equity coll size entry mark isLong o2 ≤ equity coll size entry mark isLong o1 := by
  unfold equity
  split <;> split <;> omega

theorem equity_le_collateral_add_gain (coll size entry mark : Nat) (isLong : Bool) (owed : Nat) :
    equity coll size entry mark isLong owed ≤ coll + gain size entry mark isLong := by
  unfold equity
  split <;> omega

end Perps
