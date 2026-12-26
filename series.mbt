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
  let mut marked = false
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
        if obj.path.parts.length() == 2 &&
          p.name == "NI_Scaling_Status" &&
          p.value == Textual("scaled") {
          marked = true
        }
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
  }
  // Validate the original history before normalization. A parent and its
  // children need not appear in the same segment, or in any particular order.
  let changes = if marked {
    series_export_rules(parts, limits)
  } else {
    Map([])
  }
  let out = Writer::new(false, limits)
  let mut remaining = limits.max_properties
  for part in parts {
    let prepared = part.replace_rules(changes)
    for obj in prepared.objects {
      if obj.properties.length() > remaining {
        raise Budget("property records across segments")
      }
      remaining -= obj.properties.length()
    }
    out.append(
      if interleaved {
        write_rows(prepared, big_endian, limits)
      } else {
        write_contiguous(prepared, big_endian, limits)
      },
    )
  }
  out.finish()
}

///|
fn series_export_rules(
  parts : Array[Document],
  limits : Limits,
) -> Map[String, Array[Property]] raise TdmsError {
  let paths : Map[String, (ObjectPath, Map[String, Property])] = Map([])
  for part in parts {
    for obj in part.objects {
      let key = obj.path.text()
      let rules = match paths.get(key) {
        Some((_, props)) => props
        None => {
          let props = Map([])
          paths[key] = (obj.path, props)
          props
        }
      }
      for p in obj.properties {
        if is_scale_property(p.name) {
          rules[p.name] = p
        }
      }
    }
  }
  let effective : Array[DataObject] = []
  for _, entry in paths {
    effective.push(
      DataObject::new(entry.0, properties=entry.1.values().to_array()),
    )
  }
  export_rules(effective, limits)
}
