///|
fn paired_acquisition() -> Acquisition raise TdmsError {
  let a = read_acquisition(independent_daqmx_fixture())
  let path = ObjectPath::channel("acq", "second")
  let d = a.daqmx[0]
  let c = a.metadata.objects[0]
  {
    metadata: { objects: [c, DataObject::new(path, properties=c.properties)], },
    daqmx: [d, { ..d, path, }],
  }
}

///|
test "acquisition writer reserves metadata segment and one segment per DAQmx channel" {
  let a = paired_acquisition()
  for n in [1, 2] {
    let limits : Limits = { ..Limits::default(), max_segments: n, }
    assert_true(
      try {
        ignore(a.write(limits~))
        false
      } catch {
        Budget(_) => true
        _ => false
      },
    )
  }
  let limits : Limits = { ..Limits::default(), max_segments: 3, }
  assert_eq(read_acquisition(a.write(limits~), limits~).daqmx.length(), 2)
}

///|
test "scale node budget is cumulative across channels and fails with Budget" {
  let a = paired_acquisition()
  let single = read_acquisition(independent_daqmx_fixture())
  for (doc, n) in [(single, 8), (a, 16)] {
    let limits : Limits = { ..Limits::default(), max_samples: n - 1, }
    assert_true(
      try {
        ignore(doc.physical(limits~))
        false
      } catch {
        Budget(_) => true
        _ => false
      },
    )
    ignore(doc.physical(limits={ ..limits, max_samples: n, }))
  }
}

///|
test "Table interpolation preserves exact knots and finite extreme midpoints" {
  let xs = [-1.0, 0.0, 1.0]
  let ys = [0.0, -1.0e308, 1.0e308]
  assert_eq(table_value(0.0, xs, ys), -1.0e308)
  assert_eq(table_value(0.5, xs, ys), 0.0)
  assert_eq(table_value(0.0, [-1.0e308, 1.0e308], [0.0, 4.0]), 2.0)
}

///|
test "strict decimal strings for integer values and timestamp parts" {
  for s in ["0x10", "0b1", "1_2", "+1", " 1", "1 ", "-", "", "０"] {
    for kind in [I64, U64] {
      assert_true(
        try {
          ignore(value_from_json(Json::string(s), kind))
          false
        } catch {
          Invalid(_) => true
          _ => false
        },
      )
    }
  }
  let stamps : Array[Json] = [
    { "seconds": "0x10", "fractions": "0" },
    { "seconds": "0", "fractions": "0b10" },
  ]
  for j in stamps {
    assert_true(
      try {
        ignore(value_from_json(j, Time))
        false
      } catch {
        Invalid(_) => true
        _ => false
      },
    )
  }
  assert_eq(
    value_from_json(Json::string("-9223372036854775808"), I64),
    Signed(-9223372036854775808L),
  )
  assert_eq(
    value_from_json(Json::string("18446744073709551615"), U64),
    Unsigned(18446744073709551615UL),
  )
}

///|
fn slope_part(owner : ObjectPath, slope : Double) -> Document {
  let c = DataObject::new(ObjectPath::channel("g", "x"), kind=I16, values=[
    Signed(1L),
  ])
  let o = if owner == c.path { c } else { DataObject::new(owner) }
  set_property(o, {
    name: "NI_Scale[0]_Linear_Slope",
    kind: F64,
    value: Real(slope),
  })
  { objects: if owner == c.path { [c] } else { [c, o] }, }
}

///|
test "multi-segment scaling rules cannot change after samples even across omissions" {
  for
    owner in [
      ObjectPath::channel("g", "x"),
      ObjectPath::group("g"),
      ObjectPath::root(),
    ] {
    let first = slope_part(owner, 2.0)
    let middle : Document = {
      objects: [
        DataObject::new(ObjectPath::channel("other", "y"), kind=I16, values=[
          Signed(1L),
        ]),
      ],
    }
    for interleaved in [false, true] {
      ignore(read(write_segments([first, middle, first], interleaved~)))
      assert_true(
        try {
          ignore(
            write_segments(
              [first, middle, slope_part(owner, 3.0)],
              interleaved~,
            ),
          )
          false
        } catch {
          Unsupported(_) => true
          _ => false
        },
      )
    }
  }
}

///|
test "JSON finite literals must not silently become infinity" {
  for token in ["1e999", "-1e999"] {
    let request = "{\"protocol\":\"moontdms/1\",\"op\":\"encode\",\"objects\":[{\"path\":\"/'g'/'x'\",\"type\":10,\"values\":[\{token}]}]}"
    assert_true(
      try {
        ignore(process_json(request))
        false
      } catch {
        Invalid(_) => true
        _ => false
      },
    )
  }
  assert_eq(value_from_json(Json::string("Infinity"), F64), Real(1.0 / 0.0))
}

///|
test "noncanonical scale keys cannot turn into implicit raw scaler nodes" {
  for index in ["0x0", "00", "+0", "0]_[1", "0_0"] {
    let a = read_acquisition(independent_daqmx_fixture())
    let c = a.metadata.objects[0]
    c.properties.clear()
    set_property(c, {
      name: "NI_Scale[\{index}]_Scale_Type",
      kind: Text,
      value: Textual("Linear"),
    })
    assert_true(
      try {
        ignore(a.physical())
        false
      } catch {
        Invalid(_) => true
        _ => false
      },
    )
  }
}
