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

///|
test "U64 summary retains adjacent counter increments through TDMS I/O" {
  let path = ObjectPath::channel("g", "counter")
  for first in [8589934591UL, 9007199254740992UL, 18446744073709551614UL] {
    let values = [Unsigned(first), Unsigned(first + 1UL)]
    let doc : Document = {
      objects: [DataObject::new(path, kind=U64, values~)],
    }
    for big_endian in [false, true] {
      let obj = read(write(doc, big_endian~)).find(path).unwrap()
      assert_eq(obj.values, values)
      let s = obj.summary()
      assert_eq(s.population_variance, Some(0.25))
      assert_eq(s.finite_count, 2)
      assert_eq(s.nonfinite_count, 0)
    }
  }
}

///|
test "I64 summary keeps signed residuals, including Int64 minimum" {
  let path = ObjectPath::channel("g", "residual")
  for
    (a, b, mean) in [
      (9007199254740993L, -9007199254740992L, 0.5),
      (9007199254740992L, -9007199254740993L, -0.5),
      (9223372036854775807L, -9223372036854775808L, -0.5),
    ] {
    for values in [[Signed(a), Signed(b)], [Signed(b), Signed(a)]] {
      let s = DataObject::new(path, kind=I64, values~).summary()
      assert_eq(s.mean, Some(mean))
      assert_eq(s.minimum, Some(b.to_double()))
      assert_eq(s.maximum, Some(a.to_double()))
    }
  }
}

///|
test "64-bit summaries round after division and validate every sample" {
  let path = ObjectPath::channel("g", "c")
  let near_min = DataObject::new(path, kind=I64, values=[
    Signed(-9223372036854775808L),
    Signed(-9223372036854775807L),
    Signed(-9223372036854775807L),
  ]).summary()
  assert_eq(near_min.population_variance, Some(2.0 / 9.0))
  let mixed = DataObject::new(path, kind=I64, values=[
    Signed(-2L),
    Signed(1L),
    Signed(2L),
  ]).summary()
  assert_eq(mixed.mean, Some(1.0 / 3.0))
  assert_eq(mixed.population_variance, Some(26.0 / 9.0))
  assert_eq(mixed.rms, Some(3.0.sqrt()))
  let empty = DataObject::new(path, kind=U64, values=[]).summary()
  assert_eq(empty.mean, None)
  assert_eq(empty.population_variance, None)
  assert_eq(empty.rms, None)
  assert_true(
    try {
      ignore(
        DataObject::new(path, kind=U64, values=[Unsigned(1UL), Signed(-1L)]).summary(),
      )
      false
    } catch {
      Invalid(_) => true
      _ => false
    },
  )
}
