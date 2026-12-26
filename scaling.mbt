///|
priv enum ScaleOp {
  Scaler(UInt32)
  Pass(UInt32)
  Linear(UInt32, Double, Double)
  Polynomial(UInt32, Array[Double])
  Table(UInt32, Array[Double], Array[Double])
  Add(UInt32, UInt32)
  Subtract(UInt32, UInt32)
}

///|
fn scale_number(
  obj : Map[String, Value],
  key : String,
) -> Double raise TdmsError {
  let v = match obj.get(key) {
    Some(v) => numeric_property(v)
    None => raise Invalid("missing scale property: " + key)
  }
  demand(finite(v), "nonfinite scale coefficient")
  v
}

///|
fn scale_uint(
  obj : Map[String, Value],
  key : String,
  fallback : UInt32?,
) -> UInt32 raise TdmsError {
  let v = match obj.get(key) {
    Some(v) => numeric_property(v)
    None =>
      match fallback {
        Some(n) => return n
        None => raise Invalid("missing scale property: " + key)
      }
  }
  demand(
    finite(v) && v >= 0.0 && v <= 4294967295.0 && v == v.trunc(),
    "invalid scale index or size",
  )
  v.to_uint()
}

///|
fn scale_count(obj : Map[String, Value]) -> Int32 raise TdmsError {
  let mut inferred = 0
  for name, _ in obj {
    if name.has_prefix("NI_Scale[") && name.has_suffix("]_Scale_Type") {
      let pieces = name.split("[").to_array()
      let pieces = pieces[1].split("]").to_array()
      let n = @string.parse_int(pieces[0]) catch {
        _ => raise Invalid("invalid scale property index")
      }
      demand(n >= 0 && n < 128, "scale index exceeds graph bound")
      demand(
        name == "NI_Scale[\{n}]_Scale_Type",
        "noncanonical scale property index",
      )
      inferred = if inferred > n { inferred } else { n + 1 }
    }
  }
  let n = scale_uint(
    obj,
    "NI_Number_Of_Scales",
    Some(inferred.reinterpret_as_uint()),
  )
  demand(
    n <= 128U && n >= inferred.reinterpret_as_uint(),
    "scale graph size mismatch or exceeds 128 nodes",
  )
  n.reinterpret_as_int()
}

///|
// Plans depend only on the declaring object's properties. Keep the cache
// local to one materialization: callers can edit the arrays between calls.
fn inherited_plan(
  owner : DataObject,
  cache : Map[String, Array[ScaleOp]],
) -> Array[ScaleOp] raise TdmsError {
  let key = owner.path.text()
  if cache.get(key) is Some(plan) {
    return plan
  }
  let plan = scale_plan(owner)
  cache[key] = plan
  plan
}

///|
fn scale_plan(obj : DataObject) -> Array[ScaleOp] raise TdmsError {
  if obj.property("NI_Scaling_Status") == Some(Textual("scaled")) {
    return []
  }
  let owner : Map[String, Value] = Map([])
  for p in obj.properties {
    if is_scale_property(p.name) {
      owner[p.name] = p.value
    }
  }
  let count = scale_count(owner)
  let plan : Array[ScaleOp] = []
  for i = 0; i < count; i = i + 1 {
    let prefix = "NI_Scale[\{i}]_"
    let kind = owner.get(prefix + "Scale_Type")
    let op : ScaleOp = match kind {
      None => Scaler(i.reinterpret_as_uint())
      Some(Textual(t)) => {
        let input = if t == "Add" || t == "Subtract" {
          0U
        } else {
          scale_uint(owner, prefix + t + "_Input_Source", Some(0xffffffffU))
        }
        match t {
          "Linear" =>
            Linear(
              input,
              scale_number(owner, prefix + "Linear_Slope"),
              scale_number(owner, prefix + "Linear_Y_Intercept"),
            )
          "AdvancedAPI" => Pass(input)
          "Polynomial" => {
            let n = scale_uint(
              owner,
              prefix + "Polynomial_Coefficients_Size",
              Some(4U),
            )
            demand(n > 0U && n <= 128U, "polynomial coefficient count")
            let coefficients : Array[Double] = []
            for j = 0; j < n.reinterpret_as_int(); j = j + 1 {
              coefficients.push(
                scale_number(owner, prefix + "Polynomial_Coefficients[\{j}]"),
              )
            }
            Polynomial(input, coefficients)
          }
          "Table" => {
            let n = scale_uint(owner, prefix + "Table_Scaled_Values_Size", None)
            demand(
              n >= 2U &&
              n <= 4096U &&
              n ==
              scale_uint(owner, prefix + "Table_Pre_Scaled_Values_Size", None),
              "invalid table size",
            )
            let xs : Array[Double] = []
            let ys : Array[Double] = []
            for j = 0; j < n.reinterpret_as_int(); j = j + 1 {
              xs.push(scale_number(owner, prefix + "Table_Scaled_Values[\{j}]"))
              ys.push(
                scale_number(owner, prefix + "Table_Pre_Scaled_Values[\{j}]"),
              )
            }
            if xs[0] > xs[1] {
              for j = 0; j < xs.length() / 2; j = j + 1 {
                let k = xs.length() - 1 - j
                let x = xs[j]
                let y = ys[j]
                xs[j] = xs[k]
                xs[k] = x
                ys[j] = ys[k]
                ys[k] = y
              }
            }
            for j = 1; j < xs.length(); j = j + 1 {
              demand(xs[j] > xs[j - 1], "nonmonotone scale table")
            }
            Table(input, xs, ys)
          }
          "Add" | "Subtract" => {
            let left = scale_uint(
              owner,
              prefix + t + "_Left_Operand_Input_Source",
              None,
            )
            let right = scale_uint(
              owner,
              prefix + t + "_Right_Operand_Input_Source",
              None,
            )
            if t == "Add" {
              Add(left, right)
            } else {
              Subtract(left, right)
            }
          }
          _ => raise Unsupported("NI scale type: " + t)
        }
      }
      _ => raise Invalid("scale type must be text")
    }
    plan.push(op)
  }
  plan
}

///|
fn ScaleOp::inputs(self : ScaleOp) -> Array[UInt32] {
  match self {
    Scaler(_) => []
    Pass(i) | Linear(i, _, _) | Polynomial(i, _) | Table(i, _, _) => [i]
    Add(l, r) | Subtract(l, r) => [l, r]
  }
}

///|
fn table_value(x : Double, xs : Array[Double], ys : Array[Double]) -> Double {
  if x.is_nan() {
    return x
  }
  if x <= xs[0] {
    return ys[0]
  }
  let last = xs.length() - 1
  if x >= xs[last] {
    return ys[last]
  }
  let mut lo = 0
  let mut hi = last
  while hi - lo > 1 {
    let mid = (lo + hi) / 2
    if x < xs[mid] {
      hi = mid
    } else {
      lo = mid
    }
  }
  if x == xs[lo] {
    return ys[lo]
  }
  let left = ys[lo]
  let right = ys[hi]
  if left == right {
    return left
  }
  if left == xs[lo] && right == xs[hi] {
    return x
  }
  // Anchor at the nearer knot. Dividing the interval first can round the
  // weight to 0 or 1 even when the change in the output is significant.
  let span = xs[hi] - xs[lo]
  let slope = (right - left) / span
  let (base, delta) = if x - xs[lo] <= xs[hi] - x {
    (left, x - xs[lo])
  } else {
    (right, x - xs[hi])
  }
  let y = base + slope * delta
  if finite(span) &&
    finite(y) &&
    slope.abs() >= 2.2250738585072014e-308 &&
    y.abs() >= base.abs() * 0.5 {
    return y.clamp(min=left.min(right), max=left.max(right))
  }
  // Overflow, very small slopes and cancellation near a zero crossing need
  // more precision. The fallback operates solely on the five binary64 inputs.
  table_exact(x, xs[lo], xs[hi], left, right)
}

///|
// A finite Double is an integer multiple of 2^-1074 (at most 2098 bits).
fn binary_units(v : Double) -> @bigint.BigInt {
  let bits = v.abs().reinterpret_as_uint64()
  let exp = (bits >> 52).to_int()
  let frac = bits & 0xfffffffffffffUL
  let n = if exp == 0 {
    @bigint.BigInt::from_uint64(frac)
  } else {
    @bigint.BigInt::from_uint64(frac | 0x10000000000000UL) << (exp - 1)
  }
  if v < 0.0 {
    -n
  } else {
    n
  }
}

///|
fn table_exact(
  x : Double,
  a : Double,
  b : Double,
  ya : Double,
  yb : Double,
) -> Double {
  let u = binary_units(x)
  let l = binary_units(a)
  let h = binary_units(b)
  let num = binary_units(ya) * (h - u) + binary_units(yb) * (u - l)
  round_binary_units(num, h - l)
}

///|
// Convert (num / den) * 2^-1074 to binary64, with positive den.
// Shared by table interpolation and the final reduction of integer moments.
fn round_binary_units(num : @bigint.BigInt, den : @bigint.BigInt) -> Double {
  if num.is_zero() {
    return 0.0
  }
  let mag = num.abs()
  // Round once, to 53 significant bits or to the subnormal grid.
  let mut shift = (mag.bit_length() - den.bit_length() - 52).max(0)
  if shift > 0 && mag < den << (shift + 52) {
    shift -= 1
  }
  // An exponent beyond the largest finite binade must not wrap into the
  // sign bit or NaN payload when assembling the rounded Double below.
  if shift > 2045 {
    return if num.compare_int(0) < 0 { -1.0 / 0.0 } else { 1.0 / 0.0 }
  }
  let unit = den << shift
  let q = mag / unit
  let twice = (mag - q * unit) << 1
  let mut mantissa = q.to_uint64()
  if twice > unit || (twice == unit && (mantissa & 1UL) == 1UL) {
    mantissa += 1UL
  }
  // The implicit leading bit contributes one to the biased exponent; an
  // additional carry from rounding propagates to the next exponent as well.
  let y = ((shift.to_uint64() << 52) + mantissa).reinterpret_as_double()
  if num.compare_int(0) < 0 {
    -y
  } else {
    y
  }
}

///|
// Finite coefficients and input do not guarantee finite Horner stages.
// Re-evaluate the entire node on overflow or severe cancellation: rounding
// just the offending stage may still give infinity before a later subtraction.
fn exact_polynomial(x : Double, coefficients : Array[Double]) -> Double {
  let units = binary_units(x)
  // Factor x as multiplier / 2^scale. Drop common powers of two so e.g.
  // an integer argument never grows the denominator. At most 128 terms.
  let drop = units.abs().ctz().min(1074)
  let multiplier = units >> drop
  let scale = 1074 - drop
  let mut shift = 0
  let mut y = binary_units(coefficients[coefficients.length() - 1])
  for j = coefficients.length() - 2; j >= 0; j = j - 1 {
    shift += scale
    y = y * multiplier + (binary_units(coefficients[j]) << shift)
    // With |x| >= 2, once |y| reaches 2^1024, no remaining finite
    // coefficient can bring the polynomial back into range.
    if x.abs() >= 2.0 && y.abs().bit_length() > 2098 + shift {
      let neg = (y.compare_int(0) < 0) != (x < 0.0 && j % 2 == 1)
      return if neg { -1.0 / 0.0 } else { 1.0 / 0.0 }
    }
  }
  round_binary_units(y, @bigint.BigInt::from_int(1) << shift)
}

///|
// The absolute-coefficient polynomial bounds *all* the terms before
// cancellation. Testing only the last addition misses a succession of
// moderate cancellations that can erase even the sign of the result.
fn polynomial_value(x : Double, coefficients : Array[Double]) -> Double {
  let ax = x.abs()
  let mut y = 0.0
  let mut magnitude = 0.0
  let mut tiny_product = false
  for j = coefficients.length() - 1; j >= 0; j = j - 1 {
    let product = y * x
    if y != 0.0 && product.abs() < 2.2250738585072014e-308 {
      tiny_product = true
    }
    y = product + coefficients[j]
    magnitude = magnitude * ax + coefficients[j].abs()
  }
  // Limit amplification of rounding errors; the switch only controls
  // when to use exact arithmetic, never which results to accept.
  if finite(x) &&
    x != 0.0 &&
    (
      tiny_product ||
      !finite(y) ||
      (magnitude > 0.0 && y.abs() <= magnitude / 16384.0)
    ) {
    exact_polynomial(x, coefficients)
  } else {
    y
  }
}

///|
// Stored crop offsets become the origin of later time axes. Round them
// just once, not once for the product and again for the sum. For streaming
// values also guard cancellation and the binade next to overflow.
fn affine_value(
  x : Double,
  slope : Double,
  intercept : Double,
  store_origin~ : Bool = false,
) -> Double {
  let y = x * slope + intercept
  if intercept != 0.0 &&
    slope != 0.0 &&
    finite(x) &&
    x != 0.0 &&
    x.abs() != 1.0 &&
    (
      store_origin ||
      y.abs() >= 8.98846567431158e307 ||
      y.abs() <= intercept.abs() / 16384.0 ||
      y.abs() < 2.2250738585072014e-308
    ) {
    exact_polynomial(x, [intercept, slope])
  } else {
    y
  }
}

///|
fn compute_scales(
  obj : DataObject,
  daq : DaqChannel?,
  plan : Array[ScaleOp],
) -> (DataType?, Array[Value]) raise TdmsError {
  if plan.is_empty() {
    if daq is Some(d) {
      demand(
        d.native_type is Some(_),
        "raw DAQmx samples require explicit scaling metadata",
      )
      demand(
        d.scalers.length() == 1,
        "multiple DAQmx scalers require a scale graph",
      )
      return (Some(d.scalers[0].kind), d.scalers[0].values.map(v => v))
    }
    return (obj.kind, obj.values.map(v => v))
  }
  let ordinary = match daq {
    Some(d) => if d.native_type is Some(_) { d.scalers[0].values } else { [] }
    None => obj.values
  }
  let cache : Array[Array[Value]?] = Array::make(plan.length(), None)
  let kinds : Array[DataType?] = Array::make(plan.length(), None)
  let mut remaining = plan.length()
  while remaining > 0 {
    let before = remaining
    for i = 0; i < plan.length(); i = i + 1 {
      if cache[i] is Some(_) {
        continue
      }
      let op = plan[i]
      let mut ready = true
      for source in op.inputs() {
        if source == 0xffffffffU {
          demand(
            daq is None || daq.unwrap().native_type is Some(_),
            "raw sentinel is not a DAQmx scaler",
          )
        } else {
          demand(
            source < plan.length().reinterpret_as_uint(),
            "scale source out of range",
          )
          if cache[source.reinterpret_as_int()] is None {
            ready = false
          }
        }
      }
      if !ready {
        continue
      }
      let source = fn(id : UInt32) -> Array[Value] {
        if id == 0xffffffffU {
          ordinary
        } else {
          cache[id.reinterpret_as_int()].unwrap()
        }
      }
      // An empty stream still has an input type. Do not let an empty map
      // turn text or timestamps into a successful numeric conversion.
      if !(op is Pass(_)) {
        for id in op.inputs() {
          let kind = if id == 0xffffffffU {
            match daq {
              Some(d) => d.native_type
              None => obj.kind
            }
          } else {
            kinds[id.reinterpret_as_int()]
          }
          demand(
            kind != Some(Text) && kind != Some(Time),
            "channel is not numeric",
          )
        }
      }
      let values = match op {
        Scaler(id) => {
          let d = match daq {
            Some(d) => d
            None => raise Invalid("scaler reference on ordinary channel")
          }
          match d.scalers.iter().find_first(s => s.id == id) {
            Some(s) => s.values
            None => raise Invalid("missing DAQmx scaler")
          }
        }
        Pass(id) => source(id)
        Linear(id, slope, intercept) =>
          source(id).map(v => {
            Real(affine_value(v.as_double(), slope, intercept))
          })
        Polynomial(id, coefficients) =>
          source(id).map(v => {
            Real(polynomial_value(v.as_double(), coefficients))
          })
        Table(id, xs, ys) =>
          source(id).map(v => Real(table_value(v.as_double(), xs, ys)))
        Add(l, r) | Subtract(l, r) => {
          let a = source(l)
          let b = source(r)
          demand(
            a.length() == b.length(),
            "unequal scale operand sample counts",
          )
          Array::makei(a.length(), j => {
            let x = a[j].as_double()
            let y = b[j].as_double()
            Real(if op is Add(_, _) { x + y } else { y - x })
          })
        }
      }
      kinds[i] = match op {
        Scaler(id) =>
          Some(
            daq.unwrap().scalers.iter().find_first(s => s.id == id).unwrap().kind,
          )
        Pass(id) =>
          if id == 0xffffffffU {
            match daq {
              Some(d) => d.native_type
              None => obj.kind
            }
          } else {
            kinds[id.reinterpret_as_int()]
          }
        _ => Some(F64)
      }
      cache[i] = Some(values)
      remaining -= 1
    }
    demand(remaining < before, "cyclic scale graph")
  }
  let values = cache[plan.length() - 1].unwrap().map(v => v)
  let kind = kinds[plan.length() - 1]
  (kind, values)
}

///|
/// Interpret NI scaling explicitly and mark the output as already scaled.
/// Floating point calculations may round integers larger than 2^53; raw streams are retained by the Acquisition.
pub fn Acquisition::physical(
  self : Acquisition,
  limits~ : Limits = Limits::default(),
) -> Document raise TdmsError {
  self.materialize(limits, true)
}

///|
fn declares_scale(obj : DataObject) -> Bool {
  if obj.property("NI_Scaling_Status") == Some(Textual("scaled")) {
    return false
  }
  match obj.property("NI_Number_Of_Scales") {
    Some(Unsigned(0UL)) | Some(Signed(0L)) | Some(Real(0.0)) => false
    Some(_) => true
    None =>
      obj.properties
      .iter()
      .any(p => {
        p.name.has_prefix("NI_Scale[") && p.name.has_suffix("]_Scale_Type")
      })
  }
}

///|
fn mark_scaled(obj : DataObject) -> Unit {
  set_property(obj, {
    name: "NI_Scaling_Status",
    kind: Text,
    value: Textual("scaled"),
  })
}

///|
fn Acquisition::materialize(
  self : Acquisition,
  limits : Limits,
  scale_ordinary : Bool,
) -> Document raise TdmsError {
  self.validate(limits)
  let result = Document::new()
  let mut remaining = limits.max_samples
  let mut properties = limits.max_properties
  let channels : Map[String, DaqChannel] = Map([])
  let groups : Map[String, DataObject] = Map([])
  let plans : Map[String, Array[ScaleOp]] = Map([])
  let mut root : DataObject? = None
  for obj in self.metadata.objects {
    match obj.path.parts {
      [] => root = Some(obj)
      [name] => groups[name] = obj
      _ => ()
    }
  }
  for d in self.daqmx {
    channels[d.path.text()] = d
  }
  for obj in self.metadata.objects {
    let copy = copy_object(obj, 0, obj.values.length())
    if obj.path.parts.length() < 2 {
      if scale_ordinary && declares_scale(obj) {
        mark_scaled(copy)
      }
    } else {
      let daq = channels.get(obj.path.text())
      let group = groups.get(obj.path.parts[0])
      if daq is Some(_) || scale_ordinary {
        let mut plan = scale_plan(obj)
        if plan.is_empty() &&
          obj.property("NI_Scaling_Status") != Some(Textual("scaled")) {
          if group is Some(g) {
            plan = inherited_plan(g, plans)
          }
          if plan.is_empty() && root is Some(file) {
            plan = inherited_plan(file, plans)
          }
        }
        // All graph operations preserve length. Reserve all nodes before allocating.
        let count = match daq {
          Some(d) => d.scalers[0].values.length()
          None => obj.values.length()
        }
        remaining -= checked_product(count, plan.length(), remaining)
        let (kind, values) = compute_scales(obj, daq, plan)
        copy.kind = kind
        copy.values.clear()
        for v in values {
          copy.values.push(v)
        }
        if !plan.is_empty() || daq is Some(_) {
          mark_scaled(copy)
        }
      }
    }
    if copy.properties.length() > properties {
      raise Budget("properties")
    }
    properties -= copy.properties.length()
    result.objects.push(copy)
  }
  result.validate(limits)
  if scale_ordinary {
    result
  } else {
    result.for_export(limits)
  }
}

///|
// Some readers fall back to a parent even for explicitly scaled channels.
// Disable only those ancestors. Resolve siblings against the ORIGINAL graph
// hierarchy, moving a whole graph only when its owner is disabled.
fn export_rules(
  objects : Array[DataObject],
  limits : Limits,
) -> Map[String, Array[Property]] raise TdmsError {
  let marked : Map[String, Bool] = Map([])
  let changes : Map[String, Array[Property]] = Map([])
  for obj in objects {
    if obj.path.parts is [group, _] &&
      obj.property("NI_Scaling_Status") == Some(Textual("scaled")) {
      marked[group] = true
    }
  }
  if marked.is_empty() {
    return changes
  }
  let parents : Map[String, Array[Property]] = Map([])
  for obj in objects {
    if obj.path.parts.length() < 2 && declares_scale(obj) {
      let key = obj.path.text()
      let rules = obj.properties.filter(p => is_scale_property(p.name))
      parents[key] = rules
      if obj.path.parts.is_empty() || marked.contains(obj.path.parts[0]) {
        let disabled = DataObject::new(obj.path, properties=rules.copy())
        mark_scaled(disabled)
        changes[key] = disabled.properties
      }
    }
  }
  if changes.is_empty() {
    return changes
  }
  let mut remaining = limits.max_properties
  for obj in objects {
    if obj.path.parts is [group, _] &&
      !declares_scale(obj) &&
      obj.property("NI_Scaling_Status") != Some(Textual("scaled")) {
      let key = ObjectPath::group(group).text()
      let owner = if parents.contains(key) { key } else { "/" }
      if changes.contains(owner) && parents.get(owner) is Some(rules) {
        // Inactive local edges must not merge with an inherited graph.
        ignore(scale_plan(obj))
        if rules.length() > remaining {
          raise Budget("properties")
        }
        remaining -= rules.length()
        changes[obj.path.text()] = rules
      }
    }
  }
  changes
}

///|
// Each replacement is emitted once; subsequent segments for the same path
// keep non-scale metadata but cannot restore a stale coefficient or marker.
fn Document::replace_rules(
  self : Document,
  changes : Map[String, Array[Property]],
) -> Document raise TdmsError {
  if changes.is_empty() {
    return self
  }
  let objects = self.objects.map(obj => {
    let key = obj.path.text()
    match changes.get(key) {
      None => obj
      Some(rules) => {
        let properties = obj.properties.filter(p => !is_scale_property(p.name))
        for p in rules {
          properties.push(p)
        }
        changes[key] = []
        { ..obj, properties, }
      }
    }
  })
  { objects, }
}

///|
fn Document::for_export(
  self : Document,
  limits : Limits,
) -> Document raise TdmsError {
  let changes = export_rules(self.objects, limits)
  if changes.is_empty() {
    return self
  }
  let doc = self.replace_rules(changes)
  doc.validate(limits)
  doc
}
