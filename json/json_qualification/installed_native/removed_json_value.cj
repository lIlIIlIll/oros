package oros_json_removed_value

import oros.json.*
import oros_json_macros.*
import oros_json_macros.Json as JsonLiteral

func oldJsonType(): JsonValue { @JsonLiteral({"old": true}) }
