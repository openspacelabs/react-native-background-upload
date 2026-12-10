package ai.openspace.backgroundupload

import com.facebook.react.bridge.Arguments
import com.facebook.react.bridge.ReadableArray
import com.facebook.react.bridge.ReadableMap
import com.facebook.react.bridge.ReadableType
import com.facebook.react.bridge.WritableArray
import com.facebook.react.bridge.WritableMap
import com.google.gson.Gson
import com.google.gson.JsonElement
import com.google.gson.JsonParser
import com.google.gson.JsonPrimitive
import com.google.gson.Strictness
import com.google.gson.stream.JsonReader
import com.google.gson.stream.JsonToken
import java.io.StringReader
import kotlin.math.abs
import kotlin.math.floor

object JsonBridge {
  private val gson = Gson()

  private const val MAX_SAFE_INTEGER = 9_007_199_254_740_992.0

  fun fromReadable(map: ReadableMap): Map<String, Any?> {
    val out = LinkedHashMap<String, Any?>()
    val keys = map.keySetIterator()
    while (keys.hasNextKey()) {
      val key = keys.nextKey()
      out[key] = valueOf(map, key)
    }
    return out
  }

  fun fromReadableArray(array: ReadableArray): List<Any?> =
    (0 until array.size()).map { i ->
      when (array.getType(i)) {
        ReadableType.Null -> null
        ReadableType.Boolean -> array.getBoolean(i)
        ReadableType.Number -> array.getDouble(i)
        ReadableType.String -> array.getString(i)
        ReadableType.Map -> array.getMap(i)?.let { fromReadable(it) }
        ReadableType.Array -> array.getArray(i)?.let { fromReadableArray(it) }
      }
    }

  fun valueOf(map: ReadableMap, key: String): Any? {
    if (!map.hasKey(key)) return null
    return when (map.getType(key)) {
      ReadableType.Null -> null
      ReadableType.Boolean -> map.getBoolean(key)
      ReadableType.Number -> map.getDouble(key)
      ReadableType.String -> map.getString(key)
      ReadableType.Map -> map.getMap(key)?.let { fromReadable(it) }
      ReadableType.Array -> map.getArray(key)?.let { fromReadableArray(it) }
    }
  }

  fun parse(json: String): Any? = fromElement(JsonParser.parseString(json))

  fun isJson(text: String): Boolean = runCatching {
    val reader = JsonReader(StringReader(text)).apply { setStrictness(Strictness.STRICT) }
    gson.getAdapter(JsonElement::class.java).read(reader)
    reader.peek() == JsonToken.END_DOCUMENT
  }.getOrDefault(false)

  fun numberText(d: Double): String = gson.toJson(number(d))

  private fun number(d: Double): JsonPrimitive =
    if (d.isFinite() && d == floor(d) && abs(d) < MAX_SAFE_INTEGER) JsonPrimitive(d.toLong())
    else JsonPrimitive(d)

  private fun fromElement(element: JsonElement): Any? = when {
    element.isJsonNull -> null
    element.isJsonObject -> LinkedHashMap<String, Any?>().apply {
      element.asJsonObject.entrySet().forEach { (k, v) -> put(k, fromElement(v)) }
    }
    element.isJsonArray -> element.asJsonArray.map { fromElement(it) }
    else -> {
      val p = element.asJsonPrimitive
      when {
        p.isBoolean -> p.asBoolean
        p.isNumber -> p.asDouble
        else -> p.asString
      }
    }
  }

  fun toWritableMap(
    map: Map<String, Any?>,
    newMap: () -> WritableMap = Arguments::createMap,
    newArray: () -> WritableArray = Arguments::createArray,
  ): WritableMap {
    val out = newMap()
    map.forEach { (k, v) -> putValue(out, k, v, newMap, newArray) }
    return out
  }

  fun toWritableArray(
    list: List<Any?>,
    newMap: () -> WritableMap = Arguments::createMap,
    newArray: () -> WritableArray = Arguments::createArray,
  ): WritableArray {
    val out = newArray()
    list.forEach { v ->
      when (v) {
        null -> out.pushNull()
        is Boolean -> out.pushBoolean(v)
        is Number -> out.pushDouble(v.toDouble())
        is String -> out.pushString(v)
        is Map<*, *> -> out.pushMap(toWritableMap(stringKeys(v), newMap, newArray))
        is List<*> -> out.pushArray(toWritableArray(v, newMap, newArray))
        else -> out.pushString(v.toString())
      }
    }
    return out
  }

  fun putValue(
    map: WritableMap,
    key: String,
    value: Any?,
    newMap: () -> WritableMap = Arguments::createMap,
    newArray: () -> WritableArray = Arguments::createArray,
  ) {
    when (value) {
      null -> map.putNull(key)
      is Boolean -> map.putBoolean(key, value)
      is Number -> map.putDouble(key, value.toDouble())
      is String -> map.putString(key, value)
      is Map<*, *> -> map.putMap(key, toWritableMap(stringKeys(value), newMap, newArray))
      is List<*> -> map.putArray(key, toWritableArray(value, newMap, newArray))
      else -> map.putString(key, value.toString())
    }
  }

  private fun stringKeys(map: Map<*, *>): Map<String, Any?> =
    map.entries.associate { (k, v) -> k.toString() to v }
}
