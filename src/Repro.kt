// Minimal reproducer: JVM IR backend emits a redundant Character box/unbox pair and a
// Ref$IntRef when a bound callable reference is passed to an inline function from
// inside another inlined lambda.
//
// `good` and `bad` differ only by the enclosing `run { }`.

private inline fun scan(n: Int, charAt: (Int) -> Char): Int {
    var acc = 0
    var i = 0
    while (i < n) {
        var c = charAt(i).code
        acc += run { c = charAt(i).code; c }
        i++
    }
    return acc
}

fun good(s: String): Int = scan(s.length, s::get)

fun bad(s: String): Int = run { scan(s.length, s::get) }
