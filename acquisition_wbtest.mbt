///|
fn independent_daqmx_fixture() -> Bytes raise TdmsError {
  decode_hex(
    "5444536d8e0000006912000073010000000000006b0100000000000001000000100000002f27616371272f27766f6c746167652769120000ffffffff010000000400000000000000010000000300000000000000000000000000000000000000010000000200000008000000130000004e495f4e756d6265725f4f665f5363616c65730700000002000000160000004e495f5363616c655b315d5f5363616c655f5479706520000000060000004c696e6561721f0000004e495f5363616c655b315d5f4c696e6561725f496e7075745f536f757263650700000000000000180000004e495f5363616c655b315d5f4c696e6561725f536c6f70650a000000000000000000d03f1e0000004e495f5363616c655b315d5f4c696e6561725f595f496e746572636570740a000000000000000000f83f0b000000756e69745f737472696e672000000001000000560c00000077665f696e6372656d656e740a0000007b14ae47e17a843f0f00000077665f73746172745f6f66667365740a000000000000000000e03f9cff00006400c800",
  )
}

///|
test "DAQmx independently assembled fixture preserves raw and physical crop" {
  let path = ObjectPath::channel("acq", "voltage")
  let source = read_acquisition(independent_daqmx_fixture())
  assert_eq(source.raw_channel(path).unwrap().scalers[0].values, [
    Signed(-100L),
    Signed(0L),
    Signed(100L),
    Signed(200L),
  ])
  assert_eq(source.physical().find(path).unwrap().values, [
    Real(-23.5),
    Real(1.5),
    Real(26.5),
    Real(51.5),
  ])
  let crop = source.select([path], start=1, end=3)
  for big in [false, true] {
    let after = read_acquisition(crop.write(big_endian=big))
    assert_eq(after.raw_channel(path).unwrap().scalers[0].values, [
      Signed(0L),
      Signed(100L),
    ])
    let c = after.physical().find(path).unwrap()
    assert_eq(c.values, [Real(1.5), Real(26.5)])
    assert_eq(c.waveform().at(0), 0.51)
  }
  assert_eq(source.raw_channel(path).unwrap().scalers[0].values.length(), 4)
}

///|
test "metadata-only DAQmx indexes declare empty streams and constrain future layouts" {
  let b = independent_daqmx_fixture()
  let end = inspect(b)[0].raw_offset
  let prefix = patch_uint(Bytes::makei(end, i => b[i]), 4, 134UL, 4)
  let header = patch_uint(prefix, 12, (end - 28).to_uint64(), 8)
  let path = ObjectPath::channel("acq", "voltage")
  let empty = read_acquisition(header)
  let channel = empty.raw_channel(path).unwrap()
  assert_eq(channel.scalers, [{ id: 0U, kind: I16, values: [], }])
  let crop = empty.select([path], start=0, end=0)
  assert_eq(read_acquisition(crop.write()).daqmx, empty.daqmx)
  for previous in [header, b] {
    for
      changed in [
        patch_uint(header, 76, 2UL, 4),
        patch_uint(header, 92, 1UL, 4),
      ] {
      let combined = Bytes::makei(previous.length() + changed.length(), i => {
        if i < previous.length() {
          previous[i]
        } else {
          changed[i - previous.length()]
        }
      })
      assert_true(
        try {
          ignore(read_acquisition(combined))
          false
        } catch {
          _ => true
        },
      )
    }
  }
}

///|
test "physical rewrite explicitly suppresses a second NI scale" {
  let source = read_acquisition(independent_daqmx_fixture()).physical()
  let after = read_acquisition(write(source)).physical()
  assert_eq(source.objects.length(), 1)
  assert_eq(after.objects, [
    source.objects[0],
    DataObject::new(ObjectPath::root()),
    DataObject::new(ObjectPath::group("acq")),
  ])
}

///|
test "DAQmx prefixes are bounded and empty sample streams remain typed" {
  let b = independent_daqmx_fixture()
  for n = 0; n < b.length(); n = n + 1 {
    assert_true(
      try {
        ignore(read_acquisition(Bytes::makei(n, i => b[i])))
        false
      } catch {
        _ => true
      },
    )
  }
  let source = read_acquisition(b).select(
    [ObjectPath::channel("acq", "voltage")],
    start=0,
    end=0,
  )
  let after = read_acquisition(source.write())
  assert_eq(after.daqmx.length(), 1)
  assert_eq(
    after.physical().find(ObjectPath::channel("acq", "voltage")).unwrap().kind,
    Some(F64),
  )
}

///|
test "DAQmx raw sample and scale graph intermediate budgets" {
  let b = independent_daqmx_fixture()
  assert_true(
    try {
      ignore(
        read_acquisition(b, limits={ ..Limits::default(), max_samples: 3, }),
      )
      false
    } catch {
      _ => true
    },
  )
  let source = read_acquisition(b)
  assert_true(
    try {
      ignore(source.physical(limits={ ..Limits::default(), max_samples: 7, }))
      false
    } catch {
      _ => true
    },
  )
  assert_eq(
    source.physical(limits={ ..Limits::default(), max_samples: 8, }).objects.length(),
    1,
  )
}

///|
test "caller constructed raw channels validate type ids samples and metadata" {
  let source = read_acquisition(independent_daqmx_fixture())
  let d = source.daqmx[0]
  let duplicate : Acquisition = { metadata: source.metadata, daqmx: [d, d], }
  assert_true(
    try {
      ignore(duplicate.write())
      false
    } catch {
      _ => true
    },
  )
  let missing : Acquisition = { metadata: Document::new(), daqmx: [d], }
  assert_true(
    try {
      ignore(missing.physical())
      false
    } catch {
      _ => true
    },
  )
  let mismatched : Acquisition = {
    metadata: source.metadata,
    daqmx: [{ ..d, native_type: Some(U8), }],
  }
  assert_true(
    try {
      ignore(mismatched.write())
      false
    } catch {
      _ => true
    },
  )
}

///|
test "scaling cycles unknown sensors and out of range sources never become physical values" {
  let source = read_acquisition(independent_daqmx_fixture())
  let c = source.metadata.objects[0]
  set_property(c, {
    name: "NI_Scale[1]_Linear_Input_Source",
    kind: U32,
    value: Unsigned(1UL),
  })
  assert_true(
    try {
      ignore(source.physical())
      false
    } catch {
      _ => true
    },
  )
  set_property(c, {
    name: "NI_Scale[1]_Linear_Input_Source",
    kind: U32,
    value: Unsigned(99UL),
  })
  assert_true(
    try {
      ignore(source.physical())
      false
    } catch {
      _ => true
    },
  )
  set_property(c, {
    name: "NI_Scale[1]_Scale_Type",
    kind: Text,
    value: Textual("Thermocouple"),
  })
  assert_true(
    try {
      ignore(source.physical())
      false
    } catch {
      _ => true
    },
  )
  let after = read_acquisition(source.write())
  assert_eq(
    after.metadata.objects[0].property("NI_Scale[1]_Scale_Type"),
    Some(Textual("Thermocouple")),
  )
  assert_eq(after.daqmx[0].scalers[0].values, source.daqmx[0].scalers[0].values)
}

///|
test "inherited scale is applied once and channel scaled marker takes precedence" {
  let source = read_acquisition(independent_daqmx_fixture())
  let c = source.metadata.objects[0]
  let group = DataObject::new(
    ObjectPath::group("acq"),
    properties=c.properties.map(p => p),
  )
  c.properties.clear()
  source.metadata.objects.push(group)
  let p = source.physical()
  assert_eq(p.find(c.path).unwrap().values, [
    Real(-23.5),
    Real(1.5),
    Real(26.5),
    Real(51.5),
  ])
  let after = read_acquisition(write(p)).physical()
  assert_eq(p.objects.length(), 2)
  assert_eq(after.objects, [
    p.objects[0],
    p.objects[1],
    DataObject::new(ObjectPath::root()),
  ])
}

///|
test "empty AdvancedAPI output keeps its raw scalar data type" {
  let source = read_acquisition(independent_daqmx_fixture()).select(
    [ObjectPath::channel("acq", "voltage")],
    start=0,
    end=0,
  )
  set_property(source.metadata.objects[0], {
    name: "NI_Scale[1]_Scale_Type",
    kind: Text,
    value: Textual("AdvancedAPI"),
  })
  set_property(source.metadata.objects[0], {
    name: "NI_Scale[1]_AdvancedAPI_Input_Source",
    kind: U32,
    value: Unsigned(0UL),
  })
  assert_eq(source.physical().objects[0].kind, Some(I16))
}

///|
test "numeric scales reject even empty time and text inputs but pass-through keeps types" {
  for kind in [Time, Text] {
    let c = DataObject::new(ObjectPath::channel("g", "x"), kind~, properties=[
      {
        name: "NI_Scale[0]_Scale_Type",
        kind: Text,
        value: Textual("AdvancedAPI"),
      },
      { name: "NI_Scale[1]_Scale_Type", kind: Text, value: Textual("Linear"), },
      {
        name: "NI_Scale[1]_Linear_Input_Source",
        kind: U32,
        value: Unsigned(0UL),
      },
      { name: "NI_Scale[1]_Linear_Slope", kind: F64, value: Real(1.0), },
      { name: "NI_Scale[1]_Linear_Y_Intercept", kind: F64, value: Real(0.0), },
    ])
    let a = read_acquisition(write({ objects: [c], }))
    assert_true(
      try {
        ignore(a.physical())
        false
      } catch {
        Invalid(_) => true
        _ => false
      },
    )
    assert_eq(a.metadata.objects[0].kind, Some(kind))
    a.metadata.objects[0].properties.retain(p => {
      p.name.has_prefix("NI_Scale[0]")
    })
    assert_eq(a.physical().objects[0].kind, Some(kind))
  }
}

///|
test "shared calibration plans do not share values or outlive a physical call" {
  let root = DataObject::new(ObjectPath::root(), properties=[
    { name: "NI_Scale[0]_Scale_Type", kind: Text, value: Textual("Linear"), },
    { name: "NI_Scale[0]_Linear_Slope", kind: F64, value: Real(2.0), },
    { name: "NI_Scale[0]_Linear_Y_Intercept", kind: F64, value: Real(1.0), },
  ])
  let objects = Array::makei(128, i => {
    DataObject::new(ObjectPath::channel("g", "c\{i}"), kind=I32, values=[
      Signed(i.to_int64()),
    ])
  })
  objects.push(root)
  let a : Acquisition = { metadata: { objects, }, daqmx: [], }
  let before = a.physical()
  root.properties[1] = { ..root.properties[1], value: Real(-3.0), }
  let after = a.physical()
  for i = 0; i < 128; i = i + 1 {
    assert_eq(before.objects[i].values, [Real(2.0 * i.to_double() + 1.0)])
    assert_eq(after.objects[i].values, [Real(-3.0 * i.to_double() + 1.0)])
    assert_eq(a.metadata.objects[i].values, [Signed(i.to_int64())])
  }
}

///|
test "digital scaler bit positions use byte budgets and record boundaries" {
  for big in [false, true] {
    for marker in [0x126aUL, 0x1369UL] {
      let sample = fn(position : UInt64) -> Bytes raise TdmsError {
        let limits = Limits::default()
        let meta = Writer::new(big, limits)
        meta.uint(1UL, 4)
        meta.string("/'acq'/'d'")
        meta.uint(marker, 4)
        meta.uint(0xffffffffUL, 4)
        meta.uint(1UL, 4)
        meta.uint(1UL, 8)
        meta.uint(1UL, 4)
        meta.uint(0UL, 4)
        meta.uint(0UL, 4)
        meta.uint(position, 4)
        meta.uint(0UL, 1)
        meta.uint(0UL, 4)
        meta.uint(1UL, 4)
        meta.uint(32UL, 4)
        meta.uint(0UL, 4)
        let raw = Bytes::makei(32, i => if i == 31 { 0x82 } else { 0 })
        daq_segment(meta.finish(), raw, big, limits)
      }
      let exact : Limits = { ..Limits::default(), max_bytes: 131, }
      for line in [249UL, 255UL] {
        let data = sample(line)
        assert_eq(data.length(), 131)
        let a = read_acquisition(data, limits=exact)
        assert_eq(a.daqmx[0].scalers[0].values, [Unsigned(1UL)])
        assert_true(rejected(data, limits={ ..exact, max_bytes: 130, }))
      }
      assert_true(rejected(sample(256UL), limits=exact))
      assert_true(rejected(sample(0xffffffffUL)))
    }
  }
}

///|
test "unused DAQmx buffer widths contribute no rows to repeated chunks" {
  for big in [false, true] {
    let limits = Limits::default()
    let meta = Writer::new(big, limits)
    meta.uint(1UL, 4)
    meta.string("/'acq'/'d'")
    meta.uint(0x1269UL, 4)
    meta.uint(0xffffffffUL, 4)
    meta.uint(1UL, 4)
    meta.uint(3UL, 8)
    // One i16 scaler in buffer 1; both buffer widths are two bytes.
    for field in [1UL, 3UL, 1UL, 0UL, 0UL, 0UL, 2UL, 2UL, 2UL, 0UL] {
      meta.uint(field, 4)
    }
    let header = meta.finish()
    let raw = Writer::new(big, limits)
    for sample in [111UL, 222UL, 333UL, 65530UL, 10UL, 27UL] {
      raw.uint(sample, 2)
    }
    let data = daq_segment(header, raw.finish(), big, limits)
    assert_eq(read_acquisition(data).daqmx[0].scalers[0].values, [
      Signed(111L),
      Signed(222L),
      Signed(333L),
      Signed(-6L),
      Signed(10L),
      Signed(27L),
    ])
    assert_true(rejected(daq_segment(header, Bytes::make(8, 0), big, limits)))
  }
}
