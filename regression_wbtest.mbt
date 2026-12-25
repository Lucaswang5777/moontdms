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

///|
test "segment history compares the serialized scale, in both directions" {
  let owner = ObjectPath::channel("g", "x")
  let single = slope_part(owner, 0.1)
  set_property(single.objects[0], {
    name: "NI_Scale[0]_Linear_Slope",
    kind: F32,
    value: Real(0.1),
  })
  let double = slope_part(owner, 0.1)
  let exact = slope_part(owner, 0.125)
  set_property(exact.objects[0], {
    name: "NI_Scale[0]_Linear_Slope",
    kind: F32,
    value: Real(0.125),
  })
  for big_endian in [false, true] {
    for interleaved in [false, true] {
      for pair in [[single, double], [double, single]] {
        assert_true(
          try {
            ignore(write_segments(pair, big_endian~, interleaved~))
            false
          } catch {
            Unsupported(_) => true
            _ => false
          },
        )
      }
      for
        pair in [
          [single, single],
          [single, slope_part(owner, 0.10000000149011612)],
          [exact, slope_part(owner, 0.125)],
        ] {
        let doc = read(write_segments(pair, big_endian~, interleaved~))
        assert_eq(doc.objects[0].values.length(), 2)
      }
    }
  }
}

///|
test "Table preserves offsets near zero, across large spans and next to a knot" {
  let xs = [-1.0e18, 1.0e18]
  for x in [-1.0, 0.0, 1.0, 100.0] {
    assert_eq(table_value(x, xs, xs), x)
    assert_eq(table_value(x, xs, [2.0e18, -2.0e18]), -2.0 * x)
  }
  assert_eq(table_value(1.0e-20, [0.0, 1.0e308], [0.0, 5.0e307]), 5.0e-21)
  assert_eq(
    table_value(1.0e12 - 0.0001220703125, [0.0, 1.0e12], [-1.0e12, 0.0]),
    -0.0001220703125,
  )
  assert_eq(table_value(1.0, [-1.0e308, 1.0e308], [-5.0e307, 5.0e307]), 0.5)
  assert_eq(table_value(0.0, [-1.0e-300, 1.0e-300], [-1.0e308, 1.0e308]), 0.0)
}

///|
test "protocol integer fields respect the exact decimal token before conversion" {
  for
    token in [
      "2.0000000000000001", "1.99999999999999999", "20000000000000001e-16",
    ] {
    let request = "{\"protocol\":\"moontdms/1\",\"op\":\"encode\",\"objects\":[{\"path\":\"/'g'/'x'\",\"type\":\{token},\"values\":[\"1\"]}]}"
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
  let hex = encode_hex(write(slope_part(ObjectPath::channel("g", "x"), 2.0)))
  for op in ["select", "crop_raw"] {
    for field in ["start", "end"] {
      for
        token in [
          "0.99999999999999999", "1.000000000000000001", "1e-999", "-1e-999", "-0",
          "1.0", "1e0", "100e-2", "0.01e+2",
        ] {
        let request = "{\"protocol\":\"moontdms/1\",\"op\":\"\{op}\",\"paths\":[\"/'g'/'x'\"],\"hex\":\"\{hex}\",\"\{field}\":\{token}}"
        let ok = try {
          ignore(process_json(request))
          true
        } catch {
          Invalid(_) => false
          e => raise e
        }
        assert_eq(ok, ["-0", "1.0", "1e0", "100e-2", "0.01e+2"].contains(token))
      }
    }
  }
}

///|
test "terminated metadata consumes its full field but not embedded NULs" {
  for big in [false, true] {
    let w = Writer::new(big, Limits::default())
    for s in ["", "\u0000", "a\u0000b\u0000", "scaled\u0000", "测量"] {
      w.string(s)
    }
    let b = w.finish()
    let r = Reader::new(b, 0, b.length(), big, Limits::default())
    for s in ["", "", "a\u0000b", "scaled", "测量"] {
      assert_eq(r.string(), s)
    }
    assert_eq(r.pos, r.end)
  }
}

///|
test "raw text is offset delimited and logical metadata cannot lose a terminator" {
  let path = ObjectPath::channel("g", "c")
  let c = DataObject::new(path, kind=Text, values=[
    Textual("x\u0000"),
    Textual("\u0000"),
    Textual(""),
  ])
  let d : Document = { objects: [c], }
  set_property(c, { name: "text", kind: Text, value: Textual("a\u0000b"), })
  assert_eq(read(write(d)).find(path), Some(c))
  set_property(c, { name: "text", kind: Text, value: Textual("x\u0000"), })
  assert_true(
    try {
      ignore(write(d))
      false
    } catch {
      Invalid(_) => true
      e => raise e
    },
  )
}

///|
test "waveform count follows empty, prefix and nested crops with its original type" {
  let path = ObjectPath::channel("g", "x")
  let c = DataObject::new(path, kind=I16, values=[
    Signed(1L),
    Signed(2L),
    Signed(3L),
  ])
  let doc : Document = { objects: [c], }
  assert_eq(doc.select([path], end=1).objects[0].property("wf_samples"), None)
  for row in [(I32, Signed(3L)), (U64, Unsigned(3UL)), (F32, Real(3.0))] {
    let (kind, value) = row
    set_property(c, { name: "wf_samples", kind, value, })
    let prefix = doc.select([path], end=2)
    let empty = prefix.select([path], start=2, end=2)
    for cut in [prefix, empty] {
      let ch = read(write(cut)).find(path).unwrap()
      assert_eq(ch.properties[0].kind, kind)
      assert_eq(
        ch.property("wf_samples").unwrap().as_double(),
        ch.values.length().to_double(),
      )
    }
    assert_eq(c.property("wf_samples"), Some(value))
  }
}

///|
test "raw DAQmx crop preserves waveform count type and source metadata" {
  let a = read_acquisition(independent_daqmx_fixture())
  let c = a.metadata.objects[0]
  set_property(c, { name: "wf_samples", kind: I32, value: Signed(4L), })
  for big in [false, true] {
    let b = a.select([c.path], start=1, end=3).write(big_endian=big)
    let out = read_acquisition(b)
    assert_eq(
      out.metadata.find(c.path).unwrap().property("wf_samples"),
      Some(Signed(2L)),
    )
    assert_eq(out.daqmx[0].scalers[0].values.length(), 2)
  }
  assert_eq(c.property("wf_samples"), Some(Signed(4L)))
}

///|
test "writer adds missing parents once and budgets unique ancestors across segments" {
  let a = DataObject::new(ObjectPath::channel("g'1", "c"), kind=I16, values=[
    Signed(2L),
  ])
  let b = DataObject::new(ObjectPath::channel("g2", "x"), kind=I16, values=[
    Signed(3L),
  ])
  let first : Document = { objects: [a], }
  let second : Document = { objects: [b], }
  let three = { ..Limits::default(), max_objects: 3, }
  assert_eq(read(write(Document::new())).objects, [
    DataObject::new(ObjectPath::root()),
  ])
  for
    bytes in [
      write(first, limits=three),
      write_interleaved(first, limits=three),
    ] {
    let r = Reader::new(bytes, 28, bytes.length(), false, three)
    assert_eq(r.u32(), 3U)
    let out = read(bytes, limits=three)
    assert_eq(out.objects, [
      a,
      DataObject::new(ObjectPath::root()),
      DataObject::new(ObjectPath::group("g'1")),
    ])
    assert_eq(read(write(out)), out)
  }
  assert_eq(first.objects, [a])
  assert_true(
    try {
      ignore(write(first, limits={ ..three, max_objects: 2, }))
      false
    } catch {
      Budget(_) => true
      e => raise e
    },
  )
  assert_true(
    try {
      ignore(
        write_segments([first, second], limits={ ..three, max_objects: 4, }),
      )
      false
    } catch {
      Budget(_) => true
      e => raise e
    },
  )
  assert_eq(read(write_segments([first, second])).objects.length(), 5)
}

///|
test "JSON and CSV preserve the sign of a floating zero" {
  let minus = 9223372036854775808UL.reinterpret_as_double()
  let v : Value = Real(minus)
  assert_eq(value_to_json(v).stringify(), "-0.0")
  assert_eq(v.text(), "-0.0")
  assert_false(negative_zero(0.0))
}
