# Redundant `Character` boxing in the Kotlin JVM IR backend

The JVM IR backend emits a `Character.valueOf` / `charValue()` pair and a
`Ref$IntRef` allocation when a **bound callable reference** is passed to an inline
function **from inside another inlined lambda**, and the inline function assigns the
reference's result to a captured `var`.

Regression introduced in **1.6.20**, still present in **2.4.10**.

## Reproducer

[`src/Repro.kt`](src/Repro.kt) — `good` and `bad` differ only by the enclosing `run { }`:

```kotlin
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
```

### Expected

Both compile to a direct `String.charAt` with `c` in a local slot. `good` does.

### Actual

`bad` emits, at each of the two `charAt` call sites:

```
176: invokevirtual  java/lang/String.charAt:(I)C
179: invokestatic   java/lang/Character.valueOf:(C)Ljava/lang/Character;   <-- box
182: aload          13
184: swap
185: invokevirtual  java/lang/Character.charValue:()C                      <-- unbox
188: putfield       kotlin/jvm/internal/Ref$IntRef.element:I
```

The callable reference *is* inlined correctly — `String.charAt` is called directly and
the `Int` argument is not boxed. Only the `Char` return survives, boxed and immediately
unboxed. `c` also ends up in a heap field rather than a register.

## Running it

Requires `bash`, `curl`, `unzip`, and a **full JDK** (needs `javap`, not just `java`).
Compilers are downloaded from GitHub releases into `.kotlinc/` and cached.

```
./verify.sh                  # full sweep across the regression range
./verify.sh 1.6.10 1.6.20    # just the two versions that bracket it
./verify.sh 2.4.10           # a single version
```

```
VERSION     good()                bad()                 RESULT
-------------------------------------------------------------------
1.5.32      box=0 intref=0        box=0 intref=0        clean
1.6.0       box=0 intref=0        box=0 intref=0        clean
1.6.10      box=0 intref=0        box=0 intref=0        clean
1.6.20      box=0 intref=0        box=2 intref=1        BOXES
1.6.21      box=0 intref=0        box=2 intref=1        BOXES
1.9.24      box=0 intref=0        box=2 intref=1        BOXES
2.0.21      box=0 intref=0        box=2 intref=1        BOXES
2.2.20      box=0 intref=0        box=2 intref=1        BOXES
2.4.10      box=0 intref=0        box=2 intref=1        BOXES
```

Full disassembly per version lands in `.build/<version>.javap`.

## Scope

**Backend, not language version.** On 1.6.21, the last release where both backends are
selectable:

| | result |
|---|---|
| `-language-version 1.5` | still boxes |
| `-Xuse-old-backend` | clean |

Same frontend, only the backend differs — this isolates it to JVM IR codegen in the
1.6.20 cycle.

**JVM only.** JS and Wasm are clean at all call sites on 2.4.10 (verified via generated
`.js` and `-Xwasm-generate-wat`). Native untested — the klib IR shows the reference
fully inlined to a direct `String.get`, identical between both shapes, but Native
backend lowerings run after that point and were not inspected.

> If you check JS or Wasm yourself: both modules also contain standalone,
> **non-inlined** bodies of the `private inline fun`, and those *do* contain a boxed
> `Function1` dispatch. They have zero callers. Split the output on function
> boundaries rather than line offsets, or you will misattribute them.

## Why it matters

`Character.valueOf` caches 0–127, so ASCII pays only the call — but the box happens
before any range check, so any char above 127 allocates.

This is live in [kotlinx-io](https://github.com/Kotlin/kotlinx-io)'s UTF-8 encoder.
`Sink.writeString` is `writeToInternalBuffer { it.commonWriteUtf8(start, end, string::get) }`,
and `commonWriteUtf8` reassigns `c` from inside the nested `writeToTail { }` lambda —
exactly the shape above. The result is one `Character` allocation per character on
non-ASCII input, inside the ASCII fast-path loop that carries a "~4x performance
improvement" comment.

[`src/KotlinxIoShape.kt`](src/KotlinxIoShape.kt) reproduces that call chain with no
dependencies, alongside a fix: make `c` a `val` and use a lambda-local in the run loop.
That removes both the boxing and the `Ref$IntRef` while keeping the monomorphic
`String.charAt`. `kotlinc src/KotlinxIoShape.kt -include-runtime -d k.jar && java -jar k.jar`
checks the two encoders agree across ASCII, Latin-1, CJK, and surrogate-pair input.
