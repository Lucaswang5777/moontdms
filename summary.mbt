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
pub fn DataObject::summary(self : DataObject) -> Summary raise TdmsError {
  demand(
    self.kind is Some(k) && k != Text && k != Time,
    "summary requires a numeric channel",
  )
  let mut n = 0
  let mut lo = 1.0 / 0.0
  let mut hi = -(1.0 / 0.0)
  let mut sum = 0.0
  let mut compensation = 0.0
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
    let next = sum + x
    compensation += if sum.abs() >= x.abs() {
      sum - next + x
    } else {
      x - next + sum
    }
    sum = next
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
  let mean = if lo < hi { (sum + compensation) / n.to_double() } else { lo }
  let mut squared_deviations = 0.0
  if lo < hi {
    demand(finite(mean), "numeric summary overflow")
    let mut residual = 0.0
    for value in self.values {
      let sample = value.as_double()
      if finite(sample) {
        residual += sample - mean
      }
    }
    let offset = residual / n.to_double()
    for value in self.values {
      let sample = value.as_double()
      if finite(sample) {
        let deviation = sample - mean - offset
        squared_deviations += deviation * deviation
      }
    }
    demand(finite(squared_deviations), "numeric summary overflow")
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
      Some(squared_deviations / n.to_double())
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
