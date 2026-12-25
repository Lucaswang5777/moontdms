///|
priv struct RawIndex {
  kind : DataType
  count : Int32
  size : Int32
  daq : DaqIndex?
}

///|
fn is_scale_property(name : String) -> Bool {
  name.has_prefix("NI_Scale[") ||
  name == "NI_Number_Of_Scales" ||
  name == "NI_Scaling_Status"
}

///|
/// The reader and multi-segment writer freeze the same rules, but only after
/// actual samples. A zero-count index establishes a layout, not a measurement.
priv struct ScaleHistory {
  sampled : Map[String, Bool]
  rules : Map[String, Map[String, Value]]
}

///|
fn ScaleHistory::new() -> ScaleHistory {
  { sampled: Map([]), rules: Map([]), }
}

///|
fn ScaleHistory::record(
  self : ScaleHistory,
  path : ObjectPath,
) -> Unit raise TdmsError {
  self.sampled[path.text()] = true
  self.sampled[ObjectPath::group(path.parts[0]).text()] = true
  self.sampled["/"] = true
}

///|
fn ScaleHistory::observe(
  self : ScaleHistory,
  path : ObjectPath,
  p : Property,
) -> Unit raise TdmsError {
  if !is_scale_property(p.name) {
    return
  }
  let key = path.text()
  let props = match self.rules.get(key) {
    Some(m) => m
    None => {
      let m : Map[String, Value] = Map([])
      self.rules[key] = m
      m
    }
  }
  // Compare what the reader will actually recover from the wire. Real stores
  // a Double even for F32 properties, which round on serialization.
  let encoded = match (p.kind, p.value) {
    (F32, Real(n)) => Real(Float::from_double(n).to_double())
    _ => p.value
  }
  if self.sampled.contains(key) && props.get(p.name) != Some(encoded) {
    raise Unsupported("scaling metadata changes after samples")
  }
  props[p.name] = encoded
}

///|
priv struct ReadState {
  history : ScaleHistory
  doc : Document
  daqmx : Array[DaqChannel?]
  by_path : Map[String, Int32]
  cache : Array[RawIndex?]
  enabled : Array[Bool]
  endian : Array[Bool?]
  active : Array[Int32]
  mut property_records : Int32
  mut samples : Int32
}

///|
fn ReadState::new() -> ReadState {
  {
    history: ScaleHistory::new(),
    doc: Document::new(),
    daqmx: [],
    by_path: Map([]),
    cache: [],
    enabled: [],
    endian: [],
    active: [],
    property_records: 0,
    samples: 0,
  }
}

///|
fn ReadState::object(
  self : ReadState,
  path : ObjectPath,
  limits : Limits,
) -> Int32 raise TdmsError {
  let key = path.text()
  if self.by_path.get(key) is Some(i) {
    return i
  }
  if self.doc.objects.length() >= limits.max_objects {
    raise Budget("objects")
  }
  let i = self.doc.objects.length()
  self.doc.objects.push(DataObject::new(path))
  self.by_path[key] = i
  self.daqmx.push(None)
  self.cache.push(None)
  self.enabled.push(false)
  self.endian.push(None)
  i
}

///|
fn read_index(r : Reader, length : UInt32) -> RawIndex raise TdmsError {
  if length == 0x1269U || length == 0x126aU || length == 0x1369U {
    return read_daq_index(r, length)
  }
  let kind = data_type(r.u32())
  demand(r.u32() == 1U, "TDMS array dimension must be one")
  let count = r.bounded(8, r.limits.max_samples, "chunk samples")
  let size = match kind.width() {
    Some(width) => {
      demand(length == 20U, "invalid fixed raw index length")
      checked_product(count, width, r.limits.max_bytes)
    }
    None => {
      // npTDMS 1.10.0 emits marker 20 for strings but includes the size field.
      demand(length == 28U || length == 20U, "invalid string raw index length")
      let n = r.bounded(8, r.limits.max_bytes, "string chunk bytes")
      let offsets = checked_product(count, 4, r.limits.max_bytes)
      demand(n >= offsets, "string chunk smaller than offsets")
      n
    }
  }
  { kind, count, size, daq: None, }
}

///|
fn read_metadata(
  bytes : Bytes,
  seg : SegmentInfo,
  state : ReadState,
  limits : Limits,
) -> Unit raise TdmsError {
  if !flag(seg.toc, 2U) {
    return
  }
  let r = Reader::new(
    bytes,
    seg.offset + 28,
    seg.raw_offset,
    seg.big_endian,
    limits,
  )
  let count = r.bounded(4, limits.max_objects, "metadata objects")
  let new_list = flag(seg.toc, 4U)
  if new_list {
    state.active.clear()
  }
  let seen : Map[Int32, Bool] = Map([])
  for record = 0; record < count; record = record + 1 {
    let path = parse_path(r.string())
    let i = state.object(path, limits)
    demand(!seen.contains(i), "object repeated in segment metadata")
    seen[i] = true
    if new_list || !state.active.contains(i) {
      state.active.push(i)
    }
    let marker = r.u32()
    if marker == 0xffffffffU {
      state.enabled[i] = false
    } else {
      let idx = if marker == 0U {
        match state.cache[i] {
          Some(previous) => previous
          None => raise Invalid("raw index reuse without previous index")
        }
      } else {
        read_index(r, marker)
      }
      demand(path.parts.length() == 2, "raw data on non-channel object")
      let obj = state.doc.objects[i]
      demand(
        obj.kind is None || obj.kind == Some(idx.kind),
        "channel data type changed",
      )
      if state.cache[i] is Some(previous) {
        demand(
          (previous.daq is Some(_)) == (idx.daq is Some(_)),
          "channel raw representation changed",
        )
      }
      obj.kind = if idx.daq is Some(_) { None } else { Some(idx.kind) }
      state.cache[i] = Some(idx)
      state.enabled[i] = true
    }
    let n = r.bounded(4, limits.max_properties, "properties per object")
    if n > limits.max_properties - state.property_records {
      raise Budget("property records")
    }
    state.property_records += n
    let names : Map[String, Bool] = Map([])
    for prop = 0; prop < n; prop = prop + 1 {
      let p = read_property(r)
      demand(!names.contains(p.name), "duplicate property in metadata record")
      names[p.name] = true
      if p.name == "name" {
        raise Unsupported("TDMS name-based object renaming")
      }
      let obj = state.doc.objects[i]
      state.history.observe(path, p)
      set_property(obj, p)
    }
  }
  demand(r.pos == r.end, "unconsumed metadata bytes")
}
