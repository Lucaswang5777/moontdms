///|
pub fn write_segments(
  parts : Array[Document],
  big_endian~ : Bool = false,
  interleaved~ : Bool = false,
  limits~ : Limits = Limits::default(),
) -> Bytes raise TdmsError {
  limits.validate()
  demand(!parts.is_empty(), "no segments")
  if parts.length() > limits.max_segments {
    raise Budget("segments")
  }
  let types : Map[String, DataType] = Map([])
  let paths : Map[String, Bool] = Map([])
  let history = ScaleHistory::new()
  let mut samples = 0
  let mut properties = 0
  let out = Writer::new(false, limits)
  for part in parts {
    for obj in with_parents(part, limits) {
      let key = obj.path.text()
      paths[key] = true
      if paths.length() > limits.max_objects {
        raise Budget("objects across segments")
      }
      if obj.values.length() > limits.max_samples - samples {
        raise Budget("samples across segments")
      }
      samples += obj.values.length()
      if obj.properties.length() > limits.max_properties - properties {
        raise Budget("property records across segments")
      }
      properties += obj.properties.length()
      let rules = history.entry(key)
      for p in obj.properties {
        rules.observe(p)
      }
      if obj.kind is Some(kind) {
        if types.get(key) is Some(old) {
          demand(old == kind, "channel data type changed")
        }
        types[key] = kind
      }
    }
    // All metadata in this segment precedes its first sample, regardless of object order.
    for obj in part.objects {
      if !obj.values.is_empty() {
        history.record(obj.path)
      }
    }
    out.append(
      if interleaved {
        write_interleaved(part, big_endian~, limits~)
      } else {
        write(part, big_endian~, limits~)
      },
    )
  }
  out.finish()
}
