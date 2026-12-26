///|
test "selection crops data preserves metadata and detaches mutable arrays" {
  let d = trial_document()
  let path = ObjectPath::channel("g", "volts")
  let original = d.find(path).unwrap()
  set_property(original, { name: "wf_increment", kind: F64, value: Real(0.25), })
  let selected = d.select([path], start=1, end=2)
  assert_eq(selected.objects.length(), 3)
  let ch = selected.find(path).unwrap()
  assert_eq(ch.values, [Real(2.0)])
  assert_eq(ch.property("wf_start_offset"), Some(Real(0.25)))
  ch.values.clear()
  assert_eq(original.values.length(), 2)
  assert_eq(original.property("wf_start_offset"), None)
}

///|
test "timed operations reject Boolean timing without rejecting Boolean samples" {
  let path = ObjectPath::channel("g", "bit")
  let dt : Property = { name: "wf_increment", kind: F64, value: Real(0.25), }
  let obj = DataObject::new(
    path,
    kind=Boolean,
    values=[Logical(false), Logical(true)],
    properties=[dt],
  )
  let doc : Document = { objects: [obj], }
  assert_eq(doc.select([path], start=1).objects[0].waveform().offset, 0.25)
  for name in ["wf_increment", "wf_start_offset", "wf_start_time"] {
    let bad : Property = {
      name,
      kind: Boolean,
      value: Logical(name == "wf_increment"),
    }
    obj.properties.clear()
    obj.properties.push(dt)
    set_property(obj, bad)
    ignore(doc.csv())
    let raw = read_acquisition(independent_daqmx_fixture())
    set_property(raw.metadata.objects[0], bad)
    for op in [0, 1, 2, 3] {
      assert_true(
        try {
          match op {
            0 => ignore(obj.waveform())
            1 => ignore(doc.csv(waveform_time=true))
            2 => ignore(doc.select([path], start=1))
            _ => ignore(raw.select([raw.daqmx[0].path], start=1))
          }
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
test "scaled exports preserve sibling graphs, source ownership and property budgets" {
  let status = "NI_Scaling_Status"
  let slope = "NI_Scale[0]_Linear_Slope"
  let rules : Array[Property] = [
    { name: "NI_Scale[0]_Scale_Type", kind: Text, value: Textual("Linear"), },
    { name: slope, kind: F64, value: Real(2.0), },
    { name: "NI_Scale[0]_Linear_Y_Intercept", kind: F64, value: Real(1.0), },
  ]
  let root = DataObject::new(ObjectPath::root(), properties=rules)
  let g = DataObject::new(ObjectPath::group("g"), properties=rules.copy())
  set_property(g, { name: slope, kind: F64, value: Real(3.0), })
  let marked = DataObject::new(ObjectPath::channel("g", "scaled"), kind=I16, values=[
    Signed(5L),
  ])
  mark_scaled(marked)
  let raw = DataObject::new(ObjectPath::channel("g", "x"), kind=I16, values=[
    Signed(2L),
  ])
  let other = DataObject::new(ObjectPath::channel("b", "y"), kind=I16, values=[
    Signed(2L),
  ])
  let doc : Document = { objects: [marked, raw, other, g, root], }
  for interleaved in [false, true] {
    for
      bytes in [
        if interleaved {
          write_interleaved(doc)
        } else {
          write(doc)
        },
        write_segments(
          [{ objects: [root, g, raw], }, { objects: [marked, other], }],
          interleaved~,
        ),
      ] {
      let a = read_acquisition(bytes)
      for p in [root.path, g.path] {
        assert_eq(
          a.metadata.find(p).unwrap().property(status),
          Some(Textual("scaled")),
        )
      }
      assert_eq(a.metadata.find(raw.path).unwrap().values, raw.values)
      let physical = a.physical()
      assert_eq(physical.find(marked.path).unwrap().values, marked.values)
      assert_eq(physical.find(raw.path).unwrap().values, [Real(7.0)])
      assert_eq(physical.find(other.path).unwrap().values, [Real(5.0)])
      assert_eq(read_acquisition(write(a.metadata)).physical(), physical)
    }
  }
  assert_eq(root.property(status), None)
  assert_eq(g.property(status), None)
  assert_true(raw.properties.is_empty())
  assert_true(
    try {
      ignore(write(doc, limits={ ..Limits::default(), max_properties: 14, }))
      false
    } catch {
      Budget(_) => true
      _ => false
    },
  )
  ignore(write(doc, limits={ ..Limits::default(), max_properties: 15, }))
}
