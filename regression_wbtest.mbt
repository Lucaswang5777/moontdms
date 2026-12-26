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

///|
test "time conversion retains the last binary ticks before Unix epoch" {
  for delta in [1UL, 15UL, 511UL, 1025UL, 8193UL] {
    let before : Timestamp = {
      seconds: 2082844799L,
      fractions: 18446744073709551615UL - delta + 1UL,
    }
    let after : Timestamp = { seconds: 2082844800L, fractions: delta, }
    assert_eq(
      before.unix_seconds(),
      -delta.to_double() / 18446744073709551616.0,
    )
    assert_eq(after.unix_seconds(), -before.unix_seconds())
  }
  assert_eq(
    Timestamp::{ seconds: 2082844799L, fractions: 0UL, }.unix_seconds(),
    -1.0,
  )
}

///|
test "standalone summaries require an actual channel" {
  for
    path in [
      ObjectPath::root(),
      ObjectPath::group("g"),
      ObjectPath::channel("", "x"),
      ObjectPath::channel("g", ""),
    ] {
    let o = DataObject::new(path, kind=I8, values=[Signed(2L)])
    assert_true(
      try {
        ignore(o.summary())
        false
      } catch {
        Invalid(_) => true
        _ => false
      },
    )
  }
}

///|
test "standalone waveforms reject invalid channel and ambiguous timing" {
  let dt : Property = { name: "wf_increment", kind: F64, value: Real(0.25), }
  let ch = ObjectPath::channel("g", "x")
  for
    obj in [
      DataObject::new(ObjectPath::channel("g", ""), properties=[dt]),
      DataObject::new(ch, properties=[dt, { ..dt, value: Real(1.0), }]),
      DataObject::new(ch, properties=[{ ..dt, kind: Text, }]),
      DataObject::new(ch, properties=[
        dt,
        { name: "wf_start_offset", kind: I8, value: Signed(128L), },
      ]),
    ] {
    assert_true(
      try {
        ignore(obj.waveform())
        false
      } catch {
        Invalid(_) => true
        _ => false
      },
    )
  }
}

///|
test "reject ambiguous repeated metadata terminators before returning a document" {
  for big in [true, false] {
    for key in [true, false] {
      let w = Writer::new(big, Limits::default())
      w.uint(1UL, 4)
      w.string("/")
      w.uint(0xffffffffUL, 4)
      w.uint(1UL, 4)
      w.string(
        if key {
          "NI_Scaling_Status\u0000\u0000"
        } else {
          "NI_Scaling_Status"
        },
      )
      w.uint(32UL, 4)
      w.string(if key { "scaled" } else { "scaled\u0000\u0000" })
      let b = daq_segment(w.finish(), b"", big, Limits::default())
      assert_true(rejected(b))
      assert_true(
        try {
          ignore(read_acquisition(b))
          false
        } catch {
          Invalid(_) => true
          _ => false
        },
      )
    }
  }
}

///|
test "metadata rejects impossible string extent and invalid empty interleaving" {
  let c = DataObject::new(ObjectPath::channel("g", "c"), kind=Text)
  let blob = write({ objects: [c], })
  // First object's 8-byte path, fixed 20-byte index, then payload size.
  assert_true(rejected(patch_uint(blob, 64, 1UL, 8)))
  assert_true(rejected(patch_uint(blob, 4, 46UL, 4)))
}

///|
test "long scale owner keys keep distinct history for many coefficients and late updates" {
  let group = String::from_array(Array::make(8192, 'g'))
  let make = fn(name : String) {
    DataObject::new(
      ObjectPath::channel(group, name),
      kind=I16,
      values=[Signed(1L)],
      properties=Array::makei(1024, i => {
        name: "NI_Scale[0]_Table_Scaled_Values[\{i}]",
        kind: I32,
        value: Signed(i.to_int64()),
      }),
    )
  }
  let first : Document = { objects: [make("one")], }
  let second : Document = { objects: [make("one"), make("two")], }
  let changed : Property = {
    ..second.objects[1].properties[1023],
    value: Signed(-1L),
  }
  second.objects[1].properties[1023] = changed
  let combined = read(write_segments([first, second]))
  assert_eq(combined.objects[0].values, [Signed(1L), Signed(1L)])
  assert_eq(
    combined.find(second.objects[1].path).unwrap().properties[1023],
    changed,
  )
  second.objects[0].properties[1023] = changed
  assert_true(
    try {
      ignore(write_segments([first, second]))
      false
    } catch {
      Unsupported(_) => true
      _ => false
    },
  )
  let w = Writer::new(false, Limits::default())
  w.append(write(first))
  w.append(write(second))
  assert_true(rejected(w.finish()))
}

///|
test "many metadata overrides keep insertion order and count all records" {
  let path = ObjectPath::channel("g", "c")
  let attrs : Array[Property] = Array::makei(2048, i => {
    name: "key\{i}",
    kind: I32,
    value: Signed(i.to_int64()),
  })
  let later : Array[Property] = Array::makei(2048, i => {
    name: "key\{2047-i}",
    kind: I32,
    value: Signed(-i.to_int64()),
  })
  let blob = write_segments([
    { objects: [DataObject::new(path, properties=attrs)], },
    { objects: [DataObject::new(path, properties=later)], },
  ])
  let properties = read(blob).find(path).unwrap().properties
  assert_eq(properties.length(), 2048)
  for i = 0; i < 2048; i = i + 1 {
    assert_eq(properties[i], later[2047 - i])
  }
  assert_true(
    rejected(blob, limits={ ..Limits::default(), max_properties: 4095, }),
  )
}

///|
test "repeated contiguous chunks skip empty channels but interleaved counts still agree" {
  let objects = Array::makei(512, i => {
    DataObject::new(ObjectPath::channel("g", "c\{i}"), kind=I8)
  })
  objects[127].values.push(Signed(42L))
  let blob = write({ objects, })
  let bytes = Bytes::makei(blob.length() + 4095, i => {
    if i < blob.length() {
      blob[i]
    } else {
      b'\x2a'
    }
  })
  let full = patch_uint(bytes, 12, (bytes.length() - 28).to_uint64(), 8)
  let found = read(full)
  assert_eq(found.objects[127].values, Array::make(4096, Signed(42L)))
  assert_eq(found.objects[128].values.length(), 0)
  assert_true(rejected(patch_uint(full, 4, 46UL, 4)))
}

///|
test "a signed-zero change to a sampled scale is not a repeat" {
  for
    owner in [
      ObjectPath::channel("g", "x"),
      ObjectPath::group("g"),
      ObjectPath::root(),
    ] {
    let minus = slope_part(owner, -0.0)
    let plus = slope_part(owner, 0.0)
    for big_endian in [false, true] {
      for pair in [[minus, plus], [plus, minus]] {
        let w = Writer::new(false, Limits::default())
        for part in pair {
          w.append(write(part, big_endian~))
        }
        assert_true(
          try {
            ignore(read_acquisition(w.finish()))
            false
          } catch {
            Unsupported(_) => true
            _ => false
          },
        )
        for interleaved in [false, true] {
          assert_true(
            try {
              ignore(write_segments(pair, big_endian~, interleaved~))
              false
            } catch {
              Unsupported(_) => true
              _ => false
            },
          )
          ignore(
            read_acquisition(
              write_segments([minus, minus], big_endian~, interleaved~),
            ),
          )
        }
      }
    }
  }
}

///|
test "finite physical results survive overflow inside scale nodes" {
  let path = ObjectPath::channel("g", "x")
  let large = 0x7fe0000000000000UL.reinterpret_as_double()
  let c = DataObject::new(path, kind=F64, values=[Real(large)])
  let raw = 0xffffffffU
  let steps : Array[ScaleOp] = [
    Linear(raw, 2.0, -large),
    Polynomial(raw, [-large, 2.0]),
  ]
  for step in steps {
    assert_eq(compute_scales(c, None, [step]).1, [Real(large)])
    let plan = [step, Table(0U, [0.0, 1.5 * large], [0.0, 3.0])]
    assert_eq(compute_scales(c, None, plan).1, [Real(2.0)])
  }
  // A Horner stage itself may exceed Double range and later shrink again.
  let unit = DataObject::new(path, kind=F64, values=[Real(1.0)])
  // (2^27 + 1)*(2^27 - 1) - 2^54 = -1, not zero.
  let near = DataObject::new(path, kind=F64, values=[Real(134217729.0)])
  let cancel : ScaleOp = Linear(raw, 134217727.0, -18014398509481984.0)
  assert_eq(compute_scales(near, None, [cancel]).1, [Real(-1.0)])
  let quadratic : ScaleOp = Polynomial(raw, [-large, large, large])
  assert_eq(compute_scales(unit, None, [quadratic]).1, [Real(large)])
  assert_eq(compute_scales(c, None, [Linear(raw, 4.0, -large)]).1, [
    Real(1.0 / 0.0),
  ])
  assert_eq(compute_scales(c, None, [Linear(raw, -4.0, large)]).1, [
    Real(-1.0 / 0.0),
  ])
}

///|
test "polynomial preserves residuals through successive cancellations" {
  let a = read_acquisition(independent_daqmx_fixture())
  let path = a.daqmx[0].path
  let owner = a.metadata.objects[0]
  owner.properties.clear()
  set_property(owner, {
    name: "NI_Scale[1]_Scale_Type",
    kind: Text,
    value: Textual("Polynomial"),
  })
  set_property(owner, {
    name: "NI_Scale[1]_Polynomial_Input_Source",
    kind: U32,
    value: Unsigned(0UL),
  })
  set_property(owner, {
    name: "NI_Scale[1]_Polynomial_Coefficients_Size",
    kind: U32,
    value: Unsigned(4UL),
  })
  a.daqmx[0].scalers[0].values[1] = Signed(24576L)
  // The high coefficient is exactly 8192 + 2^-39. At x = 24576,
  // the three nonconstant terms sum to 24603 (not 24612).
  for constant in [-24606.0, -24603.0, -24600.0] {
    let co = [constant, -3145727.0, -201326464.0, 8192.000000000002]
    for i = 0; i < co.length(); i = i + 1 {
      set_property(owner, {
        name: "NI_Scale[1]_Polynomial_Coefficients[\{i}]",
        kind: F64,
        value: Real(co[i]),
      })
    }
    let raw = a.select([path], start=1, end=2).write(big_endian=true)
    let physical = read_acquisition(raw).physical()
    let reopened = read_acquisition(write(physical)).physical()
    assert_eq(reopened.find(path).unwrap().values, [Real(constant + 24603.0)])
  }
}
