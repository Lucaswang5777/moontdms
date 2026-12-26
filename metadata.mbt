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
  entries : Map[String, ScaleRules]
}

///|
priv struct ScaleRules {
  mut sampled : Bool
  props : Map[String, Value]
}

///|
fn ScaleHistory::new() -> ScaleHistory {
  { entries: Map([]), }
}

///|
// Resolve a potentially long path once per metadata record, not per coefficient.
fn ScaleHistory::entry(self : ScaleHistory, key : String) -> ScaleRules {
  match self.entries.get(key) {
    Some(rules) => rules
    None => {
      let rules : ScaleRules = { sampled: false, props: Map([]), }
      self.entries[key] = rules
      rules
    }
  }
}

///|
fn ScaleHistory::record(
  self : ScaleHistory,
  path : ObjectPath,
) -> Unit raise TdmsError {
  self.entry(path.text()).sampled = true
  self.entry(ObjectPath::group(path.parts[0]).text()).sampled = true
  self.entry("/").sampled = true
}

///|
fn ScaleRules::observe(self : ScaleRules, p : Property) -> Unit raise TdmsError {
  if !is_scale_property(p.name) {
    return
  }
  // Compare what the reader will actually recover from the wire. Real stores
  // a Double even for F32 properties, which round on serialization.
  let encoded = match (p.kind, p.value) {
    (F32, Real(n)) => Real(Float::from_double(n).to_double())
    _ => p.value
  }
  if self.sampled {
    // A change from -0 to +0 can change the sign of previously scaled data.
    let same = match (self.props.get(p.name), encoded) {
      (Some(Real(a)), Real(b)) =>
        a.reinterpret_as_uint64() == b.reinterpret_as_uint64()
      (old, current) => old == Some(current)
    }
    if !same {
      raise Unsupported("scaling metadata changes after samples")
    }
  }
  self.props[p.name] = encoded
}

///|
priv struct ReadState {
  history : ScaleHistory
  doc : Document
  daqmx : Array[DaqChannel?]
  streams : Map[Int32, Map[UInt32, ScalerData]]
  by_path : Map[String, Int32]
  cache : Array[RawIndex?]
  enabled : Array[Bool]
  endian : Array[Bool?]
  active : Array[Int32]
  listed : Map[Int32, Bool]
  property_slots : Array[Map[String, Int32]]
  mut property_records : Int32
  mut samples : Int32
}

///|
fn ReadState::new() -> ReadState {
  {
    history: ScaleHistory::new(),
    doc: Document::new(),
    daqmx: [],
    streams: Map([]),
    by_path: Map([]),
    cache: [],
    enabled: [],
    endian: [],
    active: [],
    listed: Map([]),
    property_slots: [],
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
  self.property_slots.push(Map([]))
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
      demand(count > 0 || n == 0, "string payload without entries")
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
    state.listed.clear()
  }
  let seen : Map[Int32, Bool] = Map([])
  for record = 0; record < count; record = record + 1 {
    let path = parse_path(r.string())
    let i = state.object(path, limits)
    demand(!seen.contains(i), "object repeated in segment metadata")
    seen[i] = true
    if !state.listed.contains(i) {
      state.listed[i] = true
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
      if idx.daq is Some(layout) {
        if marker != 0U {
          state.register_daq(i, idx, layout)
        }
      } else {
        obj.kind = Some(idx.kind)
      }
      state.cache[i] = Some(idx)
      state.enabled[i] = true
    }
    let n = r.bounded(4, limits.max_properties, "properties per object")
    if n > limits.max_properties - state.property_records {
      raise Budget("property records")
    }
    state.property_records += n
    let rules = state.history.entry(path.text())
    let names : Map[String, Bool] = Map([])
    for prop = 0; prop < n; prop = prop + 1 {
      let p = read_property(r)
      demand(!names.contains(p.name), "duplicate property in metadata record")
      names[p.name] = true
      if p.name == "name" {
        raise Unsupported("TDMS name-based object renaming")
      }
      let obj = state.doc.objects[i]
      rules.observe(p)
      // A later segment replaces the value in its first insertion slot.
      let slots = state.property_slots[i]
      match slots.get(p.name) {
        Some(slot) => obj.properties[slot] = p
        None => {
          slots[p.name] = obj.properties.length()
          obj.properties.push(p)
        }
      }
    }
  }
  demand(r.pos == r.end, "unconsumed metadata bytes")
}
