///|
test "waveform timing separates relative axis from exact epoch fields" {
  let ch = DataObject::new(
    ObjectPath::channel("g", "v"),
    kind=F64,
    values=[Real(1.0), Real(2.0)],
    properties=[
      { name: "wf_increment", kind: F64, value: Real(0.5), },
      { name: "wf_start_offset", kind: F64, value: Real(-1.0), },
      {
        name: "wf_start_time",
        kind: Time,
        value: Instant({
          seconds: 2082844800L,
          fractions: 9223372036854775808UL,
        }),
      },
    ],
  )
  let axis = ch.waveform()
  assert_eq(axis.values(), [-1.0, -0.5])
  assert_eq(axis.start_time.unwrap().unix_seconds(), 0.5)
  assert_eq(
    Timestamp::{ seconds: -1L, fractions: 5UL, }.compare({
      seconds: -1L,
      fractions: 6UL,
    }),
    -1,
  )
}

///|
test "finite waveform offsets agree for direct and nested crops after a large product" {
  let path = ObjectPath::channel("g", "x")
  let large = 0x7fe0000000000000UL.reinterpret_as_double()
  let obj = DataObject::new(
    path,
    kind=I16,
    values=[Signed(1L), Signed(2L), Signed(3L)],
    properties=[
      { name: "wf_increment", kind: F64, value: Real(large), },
      { name: "wf_start_offset", kind: F64, value: Real(-large), },
    ],
  )
  let doc : Document = { objects: [obj], }
  let axis = obj.waveform()
  assert_eq(axis.values(), [-large, 0.0, large])
  ignore(doc.csv(waveform_time=true))
  let direct = doc.select([path], start=2, end=3)
  let nested = doc.select([path], start=1, end=3).select([path], start=1, end=2)
  assert_eq(direct, nested)
  assert_eq(direct.find(path).unwrap().waveform().offset, large)
  let beyond : WaveformAxis = { ..axis, count: 4, }
  assert_true(
    try {
      ignore(beyond.at(3))
      false
    } catch {
      Invalid(_) => true
      _ => false
    },
  )
}

///|
test "a rounded intermediate product must not push the last sample out of range" {
  let a = read_acquisition(independent_daqmx_fixture())
  let path = a.daqmx[0].path
  let obj = a.metadata.objects[0]
  for i = 4; i < 10; i = i + 1 {
    a.daqmx[0].scalers[0].values.push(Signed(i.to_int64()))
  }
  let step = 0x7fbffffffffffffcUL.reinterpret_as_double()
  let base = 0xffbfffffffffffe4UL.reinterpret_as_double()
  set_property(obj, { name: "wf_increment", kind: F64, value: Real(step), })
  set_property(obj, { name: "wf_start_offset", kind: F64, value: Real(base), })
  let direct = a.select([path], start=9, end=10)
  let first = read_acquisition(a.select([path], start=5, end=10).write())
  let doc = first.physical()
  let axis = doc.find(path).unwrap().waveform()
  assert_eq(axis.at(4).reinterpret_as_uint64(), 0x7fefffffffffffffUL)
  ignore(doc.csv(waveform_time=true))
  let nested = first.select([path], start=4, end=5)
  // The writer may materialize empty parents. Compare the measured channel.
  assert_eq(nested.physical().find(path), direct.physical().find(path))
  assert_eq(nested.physical().find(path).unwrap().waveform().offset, axis.at(4))
}

///|
test "a crop must preserve the finite prefix when the new origin lies halfway between Doubles" {
  let p = ObjectPath::channel("g", "a")
  for
    (base, step) in [
      (0x7fe0000000000000UL, 0x7fcffffffffffffeUL),
      (0x7feffffffffffffcUL, 0x7ca8000000000000UL),
    ] {
    let obj = DataObject::new(
      p,
      kind=I16,
      values=[Signed(0L), Signed(1L), Signed(2L), Signed(3L)],
      properties=[
        {
          name: "wf_start_offset",
          kind: F64,
          value: Real(base.reinterpret_as_double()),
        },
        {
          name: "wf_increment",
          kind: F64,
          value: Real(step.reinterpret_as_double()),
        },
      ],
    )
    let doc : Document = { objects: [obj], }
    let axis = obj.waveform()
    assert_eq(axis.at(2).reinterpret_as_uint64(), 0x7fefffffffffffffUL)
    for stop in [3, 4] {
      let cut = read(write(doc.select([p], start=1, end=stop)))
      let sub = cut.find(p).unwrap().waveform()
      assert_eq(sub.at(0), axis.at(1))
      assert_true(finite(sub.at(1)))
      let tail = cut.select([p], start=1, end=2)
      assert_eq(tail.find(p).unwrap().values, [Signed(2L)])
      if stop == 3 {
        ignore(cut.csv(waveform_time=true))
      } else {
        // The fourth sample really is out of range: do not saturate it.
        assert_true(
          try {
            ignore(sub.at(2))
            false
          } catch {
            Invalid(_) => true
            _ => false
          },
        )
      }
    }
  }
}

///|
test "successive DAQmx crops preserve usable times through write and read" {
  let a = read_acquisition(independent_daqmx_fixture())
  let p = a.daqmx[0].path
  for i = 4; i < 18; i = i + 1 {
    a.daqmx[0].scalers[0].values.push(Signed(i.to_int64()))
  }
  let step = 0x7fae1e1e1e1e1e1cUL.reinterpret_as_double()
  set_property(a.metadata.objects[0], {
    name: "wf_increment",
    kind: F64,
    value: Real(step),
  })
  set_property(a.metadata.objects[0], {
    name: "wf_start_offset",
    kind: F64,
    value: Real(0.0),
  })
  let mut cropped = a
  for n in [5, 6, 2, 2, 2] {
    cropped = read_acquisition(
      cropped.select([p], start=n).write(big_endian=true),
    )
    ignore(cropped.physical().csv(waveform_time=true))
  }
  assert_eq(cropped.daqmx[0].scalers[0].values, [Signed(17L)])
}

///|
test "a rebased axis must not turn a real overflow into a finite timestamp" {
  let p = ObjectPath::channel("g", "x")
  let obj = DataObject::new(
    p,
    kind=I16,
    values=[Signed(0L), Signed(1L), Signed(2L)],
    properties=[
      {
        name: "wf_start_offset",
        kind: F64,
        value: Real(0x7feffffffffffffdUL.reinterpret_as_double()),
      },
      {
        name: "wf_increment",
        kind: F64,
        value: Real(0x7ca6000000000000UL.reinterpret_as_double()),
      },
    ],
  )
  let doc : Document = { objects: [obj], }
  for big_endian in [false, true] {
    let cut = read(write(doc.select([p], start=1), big_endian~))
    assert_true(finite(cut.find(p).unwrap().waveform().at(0)))
    for (source, index) in [(doc, 2), (cut, 1)] {
      assert_true(
        try {
          ignore(source.csv(waveform_time=true))
          false
        } catch {
          Invalid(_) => true
          _ => false
        },
      )
      assert_true(
        try {
          ignore(source.select([p], start=index))
          false
        } catch {
          Invalid(_) => true
          _ => false
        },
      )
      ignore(source.select([p], end=index).csv(waveform_time=true))
    }
  }
}

///|
test "reject an unencodable overflow boundary but allow the valid prefix" {
  // In ulps relative to Double.max: -1, -5/8, -1/4, 1/8, 1/2.
  // On dropping the first sample neither -1 nor 0 preserves the boundary.
  let p = ObjectPath::channel("g", "x")
  let obj = DataObject::new(p, kind=I16, values=Array::make(5, Signed(1L)), properties=[
    {
      name: "wf_start_offset",
      kind: F64,
      value: Real(0x7feffffffffffffeUL.reinterpret_as_double()),
    },
    {
      name: "wf_increment",
      kind: F64,
      value: Real(0x7c88000000000000UL.reinterpret_as_double()),
    },
  ])
  let doc : Document = { objects: [obj], }
  assert_true(
    try {
      ignore(doc.select([p], start=1))
      false
    } catch {
      Invalid(_) => true
      _ => false
    },
  )
  let axis = obj.waveform()
  for i in [1, 2, 3] {
    assert_true(finite(axis.at(i)))
    let cut = read(write(doc.select([p], start=i, end=4)))
    ignore(cut.csv(waveform_time=true))
  }
}
