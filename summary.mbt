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
pub fn DataObject::summary(self : DataObject) -> Summary raise TdmsError {
  self.path.require_channel()
  demand(
    self.kind is Some(k) && k != Text && k != Time,
    "summary requires a numeric channel",
  )
  let mut n = 0
  let mut lo = 1.0 / 0.0
  let mut hi = -(1.0 / 0.0)
  let parts : Array[Double] = []
  let mut scale = 0.0
  let mut squares = 0.0
  let kind = self.kind.unwrap()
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
