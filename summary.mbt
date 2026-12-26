///|
#derive(Eq, Debug)
pub(all) struct Summary {
  total : Int32
  finite_count : Int32
  nonfinite_count : Int32
  minimum : Double?
  maximum : Double?
  mean : Double?
  population_variance : Double?
  rms : Double?
}

///|
// Keep non-overlapping rounding residuals instead of losing small values
// when the running compensation itself undergoes cancellation.
fn accumulate(parts : Array[Double], value : Double) -> Unit {
  let mut x = value
  let mut used = 0
  for i = 0; i < parts.length(); i = i + 1 {
    let y = parts[i]
    let sum = x + y
    let error = if x.abs() >= y.abs() { y - (sum - x) } else { x - (sum - y) }
    if error != 0.0 {
      parts[used] = error
      used += 1
    }
    x = sum
  }
  while parts.length() > used {
    ignore(parts.pop())
  }
  parts.push(x)
}

///|
// Do not round individual I64/U64 samples to Double: two different counter
// values can map to the same Double, even when their variance is exactly 1/4.
fn wide_summary(
  values : Array[Value],
  kind : DataType,
) -> Summary raise TdmsError {
  // Bias signed samples by 2^63 without negating Int64::min_value. The
  // translation leaves variance unchanged; undo it for the mean and RMS.
  let bias = if kind == I64 { 0x8000000000000000UL } else { 0UL }
  let mut minimum = 1.0 / 0.0
  let mut maximum = -(1.0 / 0.0)
  let mut sum_lo = 0UL
  let mut sum_hi = 0UL
  let mut aa_lo = 0UL
  let mut aa_hi = 0UL
  let mut ab_lo = 0UL
  let mut ab_hi = 0UL
  let mut bb_lo = 0UL
  let mut bb_hi = 0UL
  let mask = 0xffffffffUL
  for value in values {
    value.validate(kind)
    let x = match value {
      Signed(i) => i.reinterpret_as_uint64() ^ bias
      Unsigned(u) => u
      _ => raise Invalid("expected 64-bit integer")
    }
    let sample = value.as_double()
    minimum = minimum.min(sample)
    maximum = maximum.max(sample)
    // Keep each 32-bit product limb separate until the final reduction.
    // Even for Int32.max samples each sum is below 2^63. Doubling the
    // cross product before accumulation could exceed UInt64 instead.
    let lo = x & mask
    let hi = x >> 32
    sum_lo += lo
    sum_hi += hi
    let a = lo * lo
    let b = lo * hi
    let c = hi * hi
    aa_lo += a & mask
    aa_hi += a >> 32
    ab_lo += b & mask
    ab_hi += b >> 32
    bb_lo += c & mask
    bb_hi += c >> 32
  }
  let big = @bigint.BigInt::from_uint64
  let n = big(values.length().to_uint64())
  let sum = (big(sum_hi) << 32) + big(sum_lo)
  // (lo + hi * 2^32)^2 = lo^2 + (lo * hi) * 2^33 + hi^2 * 2^64.
  let squares = (big(bb_hi) << 96) +
    (big(bb_lo) << 64) +
    (big(ab_hi) << 65) +
    (big(ab_lo) << 33) +
    (big(aa_hi) << 32) +
    big(aa_lo)
  let centered = n * squares - sum * sum
  let actual = sum - n * big(bias)
  let den = n * n
  // The shared rounder takes units of the smallest binary64 subnormal.
  let mean = round_binary_units(actual << 1074, n)
  let variance = round_binary_units(centered << 1074, den)
  let mean_square = round_binary_units(
    (centered + actual * actual) << 1074,
    den,
  )
  {
    total: values.length(),
    finite_count: values.length(),
    nonfinite_count: 0,
    minimum: Some(minimum),
    maximum: Some(maximum),
    mean: Some(mean),
    population_variance: Some(variance),
    rms: Some(mean_square.sqrt()),
  }
}

///|
pub fn DataObject::summary(self : DataObject) -> Summary raise TdmsError {
  self.path.require_channel()
  demand(
    self.kind is Some(k) && k != Text && k != Time,
    "summary requires a numeric channel",
  )
  let kind = self.kind.unwrap()
  if (kind == I64 || kind == U64) && !self.values.is_empty() {
    return wide_summary(self.values, kind)
  }
  let mut n = 0
  let mut lo = 1.0 / 0.0
  let mut hi = -(1.0 / 0.0)
  let parts : Array[Double] = []
  let mut scale = 0.0
  let mut squares = 0.0
  for value in self.values {
    value.validate(kind)
    let x = value.as_double()
    if !finite(x) {
      continue
    }
    n += 1
    if x < lo {
      lo = x
    }
    if x > hi {
      hi = x
    }
    if parts.is_empty() || finite(parts[parts.length() - 1]) {
      accumulate(parts, x)
    }
    let magnitude = x.abs()
    if magnitude > 0.0 {
      if scale < magnitude {
        let ratio = scale / magnitude
        squares = 1.0 + squares * ratio * ratio
        scale = magnitude
      } else {
        let ratio = magnitude / scale
        squares += ratio * ratio
      }
    }
  }
  let has = n > 0
  let mut sum = 0.0
  for part in parts {
    sum += part
  }
  let mean = if lo < hi { sum / n.to_double() } else { lo }
  let mut variance = 0.0
  if lo < hi {
    demand(finite(mean), "numeric summary overflow")
    parts.clear()
    for value in self.values {
      let sample = value.as_double()
      if finite(sample) {
        accumulate(parts, sample - mean)
      }
    }
    let mut residual = 0.0
    for part in parts {
      residual += part
    }
    let offset = residual / n.to_double()
    // Normalize first: the sum of squared deviations may overflow even
    // when the population variance is finite.
    let extent = (hi - mean - offset).abs().max((lo - mean - offset).abs())
    demand(finite(extent) && extent > 0.0, "numeric summary overflow")
    parts.clear()
    for value in self.values {
      let sample = value.as_double()
      if finite(sample) {
        let deviation = (sample - mean - offset) / extent
        accumulate(parts, deviation * deviation)
      }
    }
    let mut normalized = 0.0
    for part in parts {
      normalized += part
    }
    variance = normalized / n.to_double() * extent * extent
    demand(finite(variance), "numeric summary overflow")
  }
  {
    total: self.values.length(),
    finite_count: n,
    nonfinite_count: self.values.length() - n,
    minimum: if has {
      Some(lo)
    } else {
      None
    },
    maximum: if has {
      Some(hi)
    } else {
      None
    },
    mean: if has {
      Some(mean)
    } else {
      None
    },
    population_variance: if has {
      Some(variance)
    } else {
      None
    },
    rms: if has {
      Some(scale * (squares / n.to_double()).sqrt())
    } else {
      None
    },
  }
}

///|
pub extend Summary with Eq::{equal, not_equal}

///|
pub extend Summary with @debug.Debug::{to_repr}
