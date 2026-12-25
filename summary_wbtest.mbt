///|
test "summary excludes nonfinite values and uses population variance" {
  let c = DataObject::new(ObjectPath::channel("g", "c"), kind=F64, values=[
    Real(1.0),
    Real(2.0),
    Real(3.0),
    Real(0.0 / 0.0),
    Real(1.0 / 0.0),
  ])
  let s = c.summary()
  assert_eq(s.finite_count, 3)
  assert_eq(s.nonfinite_count, 2)
  assert_eq(s.mean, Some(2.0))
  assert_eq(s.population_variance, Some(2.0 / 3.0))
  assert_true((s.rms.unwrap() - (14.0 / 3.0).sqrt()).abs() < 1.0e-14)
}

///|
test "population variance survives a rounded midpoint in both orders" {
  let high = Real(10000000000000002.0)
  let low = Real(10000000000000000.0)
  for samples in [[high, low], [low, high], [high, Real(0.0 / 0.0), low]] {
    let stats = DataObject::new(
      ObjectPath::channel("g", "c"),
      kind=F64,
      values=samples,
    ).summary()
    assert_eq(stats.population_variance, Some(1.0))
  }
}

///|
test "mean retains small terms across cancellation and handles large constants" {
  let path = ObjectPath::channel("g", "c")
  let mixed = DataObject::new(path, kind=F64, values=[
    Real(1.0e16),
    Real(1.0),
    Real(-1.0e16),
  ])
  assert_eq(mixed.summary().mean, Some(1.0 / 3.0))
  let constant = DataObject::new(path, kind=F64, values=[
    Real(1.0e308),
    Real(1.0e308),
  ])
  assert_eq(constant.summary().mean, Some(1.0e308))
  assert_eq(constant.summary().population_variance, Some(0.0))
  let extremes = DataObject::new(path, kind=F64, values=[
    Real(1.0e308),
    Real(-1.0e308),
  ])
  assert_true(
    try {
      ignore(extremes.summary())
      false
    } catch {
      _ => true
    },
  )
}

///|
test "a small residual survives cancellation at several magnitudes" {
  for
    values in [
      [Real(1.0e100), Real(1.0e50), Real(1.0), Real(-1.0e50), Real(-1.0e100)],
      [Real(1.0), Real(1.0e50), Real(1.0e100), Real(-1.0e50), Real(-1.0e100)],
    ] {
    let s = DataObject::new(ObjectPath::channel("g", "c"), kind=F64, values~).summary()
    assert_eq(s.mean, Some(0.2))
  }
}

///|
test "variance can be finite even when the unnormalized sum overflows" {
  let s = DataObject::new(ObjectPath::channel("g", "c"), kind=F64, values=[
    Real(-1.0e154),
    Real(1.0e154),
  ]).summary()
  assert_eq(s.population_variance, Some(1.0e308))
  assert_eq(s.rms, Some(1.0e154))
}
