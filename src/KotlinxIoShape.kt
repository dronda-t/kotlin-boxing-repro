// The same defect as it appears in kotlinx-io's UTF-8 encoder.
//
// Source: core/common/src/Utf8.kt
//   public fun Sink.writeString(string: String, ...) {
//       writeToInternalBuffer { it.commonWriteUtf8(startIndex, endIndex, string::get) }
//   }
//
// `writeToInternalBuffer`, `commonWriteUtf8` and `UnsafeBufferOperations.writeToTail`
// are all inline, so this reduces to the shape below. FakeBuffer/writeToTail stand in
// for the real Buffer and segment API so the file compiles with no dependencies.

class FakeBuffer { var acc: Int = 0 }

inline fun writeToTail(b: FakeBuffer, minCapacity: Int, block: (FakeBuffer, Int) -> Int): Int =
    block(b, minCapacity)

inline fun writeToInternalBuffer(b: FakeBuffer, lambda: (FakeBuffer) -> Unit) {
    lambda(b)
}

// ---------- current kotlinx-io shape: boxes ----------
private inline fun FakeBuffer.commonWriteUtf8(
    beginIndex: Int, endIndex: Int, charAt: (Int) -> Char
) {
    var i = beginIndex
    while (i < endIndex) {
        var c = charAt(i).code
        if (c < 0x80) {
            acc += writeToTail(this, 1) { segment, _ ->
                val start = i
                segment.acc += c
                i++
                // ASCII fast path
                while (i < endIndex) {
                    c = charAt(i).code           // <-- assignment to captured var
                    if (c >= 0x80) break
                    segment.acc += c
                    i++
                }
                i - start
            }
        } else {
            i++
        }
    }
}

fun writeStringCurrent(b: FakeBuffer, string: String) {
    writeToInternalBuffer(b) { it.commonWriteUtf8(0, string.length, string::get) }
}

// ---------- proposed fix: `val c`, lambda-local `ch` ----------
private inline fun FakeBuffer.commonWriteUtf8Fixed(
    beginIndex: Int, endIndex: Int, charAt: (Int) -> Char
) {
    var i = beginIndex
    while (i < endIndex) {
        val c = charAt(i).code                   // was: var
        if (c < 0x80) {
            acc += writeToTail(this, 1) { segment, _ ->
                val start = i
                segment.acc += c
                i++
                while (i < endIndex) {
                    val ch = charAt(i).code      // lambda-local, not the captured `c`
                    if (ch >= 0x80) break
                    segment.acc += ch
                    i++
                }
                i - start
            }
        } else {
            i++
        }
    }
}

fun writeStringFixed(b: FakeBuffer, string: String) {
    writeToInternalBuffer(b) { it.commonWriteUtf8Fixed(0, string.length, string::get) }
}

// `c` can be `val`: nothing reads the reassigned value, because the outer loop
// re-reads charAt(i) after the inner loop breaks.
fun main() {
    val samples = listOf(
        "", "a", "hello world", "a".repeat(5000), "héllo wörld", "日本語テキスト",
        "\uD83D\uDE00emoji\uD83C\uDF89", ("ascii".repeat(100) + "日本").repeat(20)
    )
    var ok = true
    for (s in samples) {
        val a = FakeBuffer().also { writeStringCurrent(it, s) }.acc
        val b = FakeBuffer().also { writeStringFixed(it, s) }.acc
        if (a != b) { ok = false; println("MISMATCH len=${s.length}: $a vs $b") }
    }
    println(if (ok) "current and fixed agree on all samples" else "DIVERGENCE")
}
