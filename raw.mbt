///|
fn read_strings(
  r : Reader,
  index : RawIndex,
  target : Array[Value],
) -> Unit raise TdmsError {
  demand(index.size <= r.end - r.pos, "truncated string chunk")
  let offset_bytes = checked_product(index.count, 4, index.size)
  let payload_bytes = index.size - offset_bytes
  let ends : Array[Int32] = []
  let mut previous = 0
  for i = 0; i < index.count; i = i + 1 {
    let end = r.bounded(4, payload_bytes, "string offset")
    demand(
      end >= previous && end - previous <= r.limits.max_string_bytes,
      "invalid string offsets",
    )
    ends.push(end)
    previous = end
  }
  demand(previous == payload_bytes, "string offsets do not cover payload")
  previous = 0
  for end in ends {
    let b = r.take(end - previous)
    let text = @utf8.decode(b) catch {
      _ => raise Invalid("invalid UTF-8 channel value")
    }
    target.push(Textual(text))
    previous = end
  }
}

///|
fn read_contiguous(
  bytes : Bytes,
  seg : SegmentInfo,
  state : ReadState,
  limits : Limits,
) -> Unit raise TdmsError {
  if !flag(seg.toc, 8U) {
    return
  }

  let r = Reader::new(
    bytes,
    seg.raw_offset,
    seg.end_offset,
    seg.big_endian,
    limits,
  )
  let channels : Array[(Int32, RawIndex)] = []
  let mut chunk_size = 0
  let mut sample_count = 0
  let interleaved = flag(seg.toc, 32U)
  let mut rows = -1
  for i in state.active {
    if !state.enabled[i] {
      continue
    }
    let idx = state.cache[i].unwrap()
    demand(idx.size <= limits.max_bytes - chunk_size, "chunk byte overflow")
    demand(
      idx.count <= limits.max_samples - sample_count,
      "chunk sample overflow",
    )
    chunk_size += idx.size
    sample_count += idx.count
    // Check the full layout once, even for empty raw segments. Zero-count
    // indexes occupy no bytes and must not multiply the repeated-chunk loop.
    if interleaved {
      if idx.kind == Text {
        raise Unsupported("interleaved string channels")
      }
      demand(
        rows < 0 || idx.count == rows,
        "unequal interleaved channel lengths",
      )
      rows = idx.count
    }
    if idx.count > 0 {
      channels.push((i, idx))
    }
  }
  let raw_size = r.end - r.pos
  if chunk_size == 0 {
    demand(raw_size == 0, "raw bytes without nonempty indexes")
    return
  }
  demand(raw_size % chunk_size == 0, "incomplete trailing raw chunk")
  let chunks = raw_size / chunk_size
  let total = checked_product(
    chunks,
    sample_count,
    limits.max_samples - state.samples,
  )
  state.samples += total
  for (i, _) in channels {
    if chunks > 0 && state.doc.objects[i].values.is_empty() {
      state.history.record(state.doc.objects[i].path)
    }
  }
  for chunk = 0; chunk < chunks; chunk = chunk + 1 {
    if interleaved {
      read_interleaved(r, channels, state)
      continue
    }
    for (i, idx) in channels {
      let target = state.doc.objects[i].values
      if idx.kind == Text {
        read_strings(r, idx, target)
      } else {
        for sample = 0; sample < idx.count; sample = sample + 1 {
          target.push(r.scalar(idx.kind))
        }
      }
    }
  }
  demand(r.pos == r.end, "unconsumed raw bytes")
}

///|
pub fn read(
  bytes : Bytes,
  limits~ : Limits = Limits::default(),
) -> Document raise TdmsError {
  let acquisition = read_acquisition(bytes, limits~)
  if acquisition.daqmx.is_empty() {
    acquisition.metadata
  } else {
    acquisition.materialize(limits, false)
  }
}
