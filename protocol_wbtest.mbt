///|
test "JSON protocol preserves UInt64 strings and rejects duplicate fields" {
  let result = @json.parse(
    process_json(
      "{\"protocol\":\"moontdms/1\",\"op\":\"encode\",\"objects\":[{\"path\":\"/'g'/'c'\",\"type\":8,\"values\":[\"18446744073709551615\"]}]}",
    ),
  )
  let hex = json_text(json_field(json_field(result, "result"), "hex"))
  let d = read(decode_hex(hex))
  assert_eq(d.objects[0].values, [Unsigned(18446744073709551615UL)])
  assert_true(
    try {
      let _ = process_json("{\"protocol\":\"moontdms/1\",\"protocol\":\"x\"}")
      false
    } catch {
      _ => true
    },
  )
}

///|
test "protocol counts containers, not brackets or escaped quotes in strings" {
  let prefix = "{\"protocol\":\"moontdms/1\",\"op\":\"encode\",\"objects\":[{\"path\":\"/'g'/'c'\",\"type\":8,\"values\":[\"1\"]}],\"extra\":"
  let mut nested = "\"\\\"[[{{\\\\\""
  for level in 0..<31 {
    nested = if level % 2 == 0 {
      "[" + nested + "]"
    } else {
      "{\"k\":" + nested + "}"
    }
  }
  ignore(process_json(prefix + nested + "}"))
  assert_true(
    try {
      ignore(process_json(prefix + "[" + nested + "]}"))
      false
    } catch {
      Invalid(message) => message == "JSON nesting exceeds 32 levels"
      _ => false
    },
  )
}
