package oros_json_removed_value

import oros.json.*
import oros_json_macros.*

func oldJsonType(): JsonValue { @Json({"old": true}) }
