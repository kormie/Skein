---
title: Standard Library
description: Reference for Skein's built-in standard library modules.
---

Skein ships with 13 standard library modules available in every Skein program without imports. Stdlib calls compile to static function calls on the corresponding `Skein.Runtime.Stdlib.*` Elixir module.

:::tip[Detailed API docs]
Full API documentation with typespecs is available in the [ExDoc API Reference](/Skein/api/). Generate locally with `mix docs` from the project root.
:::

## What the letters mean

In the tables below a letter such as `T` stands for one type in the whole call. The first argument
that has the letter says which type it is, and the others have to fit. If they do not, that is
error E0020:

```skein
List.map([1], &shout)       -- wrong if shout takes a String: it is called with an Int
List.concat([1], ["a"])     -- wrong: a List[Int] and a List[String]
List.contains([1], "1")     -- wrong: there can be no String in a List[Int]
```

A `String`, an `Email` and a `Url` are texts, and fit each other in these functions:
`String.trim(user.email)` and `List.contains(user.emails, "a@b.c")` are right. If a letter stands for
two of them, it is a `String`.

A value whose type is not known, such as what `memory.get` gives, fits every letter. So does a
`Json` that comes out of a list, a map or an `Option`. If such a value has another type than the
function takes, the program crashes when it uses the value. Where a function belongs, only a function
of your module fits, as in `&shout`. A value of unknown type could be a function of another module, and
would run with the permissions of that module.

## String

Text operations. All functions operate on UTF-8 binaries.

```skein
let name = "  Hello, World!  "
String.trim(name)            -- "Hello, World!"
String.upcase("hello")       -- "HELLO"
String.length("hi")          -- 2
String.contains("abc", "b")  -- true
String.split("a,b,c", ",")  -- ["a", "b", "c"]
String.replace("hi", "h", "H") -- "Hi"
```

| Function | Signature | Description |
|----------|-----------|-------------|
| `length` | `(String) -> Int` | Number of Unicode graphemes |
| `slice` | `(String, Int, Int) -> String` | Substring from offset with length |
| `contains` | `(String, String) -> Bool` | Whether string contains substring |
| `split` | `(String, String) -> List[String]` | Split on delimiter |
| `trim` | `(String) -> String` | Remove leading/trailing whitespace |
| `upcase` | `(String) -> String` | Convert to uppercase |
| `downcase` | `(String) -> String` | Convert to lowercase |
| `starts_with` | `(String, String) -> Bool` | Check prefix |
| `ends_with` | `(String, String) -> Bool` | Check suffix |
| `replace` | `(String, String, String) -> String` | Replace all occurrences |

## Int

Integer operations.

```skein
Int.parse("42")          -- Ok(42)
Int.abs(-5)              -- 5
Int.clamp(15, 0, 10)     -- 10
Int.min(3, 7)            -- 3
```

| Function | Signature | Description |
|----------|-----------|-------------|
| `parse` | `(String) -> Result[Int, String]` | Parse string to integer |
| `to_string` | `(Int) -> String` | Convert to string |
| `abs` | `(Int) -> Int` | Absolute value |
| `min` | `(Int, Int) -> Int` | Smaller of two values |
| `max` | `(Int, Int) -> Int` | Larger of two values |
| `clamp` | `(Int, Int, Int) -> Int` | Constrain to range [min, max] |

## Float

Floating-point operations.

```skein
Float.parse("3.14")     -- Ok(3.14)
Float.round(3.456, 2)   -- 3.46
Float.ceil(2.1)          -- 3
Float.floor(2.9)         -- 2
```

| Function | Signature | Description |
|----------|-----------|-------------|
| `parse` | `(String) -> Result[Float, String]` | Parse string to float |
| `to_string` | `(Float) -> String` | Convert to string |
| `round` | `(Float, Int) -> Float` | Round to N decimal places |
| `ceil` | `(Float) -> Int` | Round up to the nearest integer |
| `floor` | `(Float) -> Int` | Round down to the nearest integer |

## List

Collection operations. Lists are ordered, homogeneous sequences: a `List[T]` holds elements that all share one type `T`, so a mixed literal like `[1, "two"]` is a compile error.

```skein
fn double(x: Int) -> Int { x * 2 }
fn over_three(x: Int) -> Bool { x > 3 }
fn add(acc: Int, x: Int) -> Int { acc + x }

let nums = [1, 2, 3, 4, 5]
List.map(nums, &double)        -- [2, 4, 6, 8, 10]
List.filter(nums, &over_three) -- [4, 5]
List.reduce(nums, 0, &add)     -- 15
List.first(nums)               -- Some(1)
List.reverse(nums)             -- [5, 4, 3, 2, 1]
```

| Function | Signature | Description |
|----------|-----------|-------------|
| `length` | `(List[T]) -> Int` | Number of elements |
| `map` | `(List[T], (T) -> U) -> List[U]` | Transform each element |
| `filter` | `(List[T], (T) -> Bool) -> List[T]` | Keep elements matching predicate |
| `reduce` | `(List[T], U, (U, T) -> U) -> U` | Fold left with accumulator |
| `find` | `(List[T], (T) -> Bool) -> Option[T]` | First matching element |
| `first` | `(List[T]) -> Option[T]` | First element |
| `last` | `(List[T]) -> Option[T]` | Last element |
| `head` | `(List[T]) -> Option[T]` | Alias for `first` |
| `tail` | `(List[T]) -> List[T]` | All elements except the first |
| `take` | `(List[T], Int) -> List[T]` | First N elements |
| `drop` | `(List[T], Int) -> List[T]` | All except first N elements |
| `sort` | `(List[T]) -> List[T]` | Sort in ascending order |
| `sort_by` | `(List[T], (T) -> U) -> List[T]` | Sort by key function |
| `reverse` | `(List[T]) -> List[T]` | Reverse order |
| `flatten` | `(List[List[T]]) -> List[T]` | Flatten one level of nesting |
| `concat` | `(List[T], List[T]) -> List[T]` | Join two lists |
| `contains` | `(List[T], T) -> Bool` | Membership test |
| `any` | `(List[T], (T) -> Bool) -> Bool` | True if any element matches |
| `all` | `(List[T], (T) -> Bool) -> Bool` | True if all elements match |
| `none` | `(List[T], (T) -> Bool) -> Bool` | True if no element matches |
| `zip` | `(List[T], List[U]) -> List[[T, U]]` | Pair elements from two lists. A pair is a list. If `T` and `U` differ, the type of what is in it is not known |
| `uniq` | `(List[T]) -> List[T]` | Remove duplicates |
| `count` | `(List[T], (T) -> Bool) -> Int` | Count matching elements |
| `group_by` | `(List[T], (T) -> K) -> Map[K, List[T]]` | Group by key function |

## Map

Key-value operations. Maps are unordered collections of unique keys to values.

```skein
let m = Map.put({}, "name", "Alice")
Map.get(m, "name")        -- Some("Alice")
Map.keys(m)               -- ["name"]
Map.has(m, "email")       -- false
```

A map literal is the same kind of map, so `{ name: "Alice" }` equals the map
above and `Map.get({ name: "Alice" }, "name")` is `Some("Alice")`. A record, such
as `User { name: "Alice" }`, is not a map: read its fields with a dot.

The values of a map literal can have several types. `{ name: "Alice", age: 30 }` is a
`Map[String, Json]`, and does not fit a `Map[String, String]`. `Map.put` and `Map.merge` on a map
literal can add a value of any type too, and so they can on what `Map.put`, `Map.merge`, `Map.delete`
and `Map.filter` made of one. On a `Map[K, V]` they take only a `K` and a `V`.

| Function | Signature | Description |
|----------|-----------|-------------|
| `get` | `(Map[K,V], K) -> Option[V]` | Lookup by key |
| `put` | `(Map[K,V], K, V) -> Map[K,V]` | Insert or update key |
| `delete` | `(Map[K,V], K) -> Map[K,V]` | Remove key |
| `keys` | `(Map[K,V]) -> List[K]` | All keys |
| `values` | `(Map[K,V]) -> List[V]` | All values |
| `entries` | `(Map[K,V]) -> List[[K,V]]` | All key-value pairs. A pair is a list, as with `List.zip` |
| `size` | `(Map[K,V]) -> Int` | Number of entries |
| `has` | `(Map[K,V], K) -> Bool` | Key existence check |
| `merge` | `(Map[K,V], Map[K,V]) -> Map[K,V]` | Merge maps (second wins on conflicts) |
| `map_values` | `(Map[K,V], (V) -> U) -> Map[K,U]` | Transform all values |
| `filter` | `(Map[K,V], (K,V) -> Bool) -> Map[K,V]` | Keep matching entries |

There is no raising Map lookup. To read a key with a fallback, unwrap the
Option: `Option.unwrap(Map.get(m, key), default)`.

## Set

Unique collections. Sets are unordered collections of unique values.

```skein
let s = Set.from([1, 2, 3])
Set.contains(s, 2)               -- true
Set.union(s, Set.from([3, 4]))   -- Set{1, 2, 3, 4}
Set.size(s)                      -- 3
```

| Function | Signature | Description |
|----------|-----------|-------------|
| `from` | `(List[T]) -> Set[T]` | Create set from list |
| `add` | `(Set[T], T) -> Set[T]` | Add element |
| `remove` | `(Set[T], T) -> Set[T]` | Remove element |
| `contains` | `(Set[T], T) -> Bool` | Membership test |
| `size` | `(Set[T]) -> Int` | Number of elements |
| `union` | `(Set[T], Set[T]) -> Set[T]` | Union of two sets |
| `intersection` | `(Set[T], Set[T]) -> Set[T]` | Intersection of two sets |
| `difference` | `(Set[T], Set[T]) -> Set[T]` | Elements in first but not second |
| `to_list` | `(Set[T]) -> List[T]` | Convert to list |

## Option

Optional values. Used when a value may or may not exist.

Values are `Some(value)` or `None`. Functions like `List.find` and `Map.get` return `Option`.

```skein
fn increment(n: Int) -> Int { n + 1 }

let x = List.first([42])   -- Some(42)
Option.unwrap(x, 0)        -- 42 (returns 0 on None)
Option.map(x, &increment)  -- Some(43)
Option.is_some(x)          -- true
```

There is no `Some(...)`/`None` constructor syntax: Option values come from
stdlib functions such as `List.first`, `List.find`, and `Map.get`.

| Function | Signature | Description |
|----------|-----------|-------------|
| `unwrap` | `(Option[T], T) -> T` | Extract value, or the default on `None` |
| `map` | `(Option[T], (T) -> U) -> Option[U]` | Transform inner value if present |
| `flat_map` | `(Option[T], (T) -> Option[U]) -> Option[U]` | Chain optional operations |
| `is_some` | `(Option[T]) -> Bool` | True if `Some` |
| `is_none` | `(Option[T]) -> Bool` | True if `None` |

## Result

Error handling. Used for operations that can succeed or fail.

Values are `Ok(value)` or `Err(error)`. Effect calls and parsing functions return `Result`.

```skein
fn increment(n: Int) -> Int { n + 1 }

let r = Ok(42)
Result.unwrap(r, 0)        -- 42 (returns 0 on Err)
Result.map(r, &increment)  -- Ok(43)
Result.is_ok(r)            -- true
```

| Function | Signature | Description |
|----------|-----------|-------------|
| `unwrap` | `(Result[T,E], T) -> T` | Extract value, or the default on `Err` |
| `map` | `(Result[T,E], (T) -> U) -> Result[U,E]` | Transform success value |
| `map_err` | `(Result[T,E], (E) -> F) -> Result[T,F]` | Transform error value |
| `flat_map` | `(Result[T,E], (T) -> Result[U,E]) -> Result[U,E]` | Chain fallible operations |
| `is_ok` | `(Result[T,E]) -> Bool` | True if `Ok` |
| `is_err` | `(Result[T,E]) -> Bool` | True if `Err` |
| `ok` | `(T) -> Result[T,E]` | Wrap value in `Ok` |
| `err` | `(E) -> Result[T,E]` | Wrap error in `Err` |

## Uuid

UUID parsing and formatting, of any version. Generating one (v4) is nondeterministic, so it is
the capability-gated `uuid.new()` **effect** (requires `capability uuid`), not a
stdlib function — see the Effects reference.

```skein
let id = uuid.new()        -- effect: "550e8400-e29b-41d4-a716-446655440000"
Uuid.parse("...")           -- stdlib: Ok(uuid)
```

| Function | Signature | Description |
|----------|-----------|-------------|
| `parse` | `(String) -> Result[Uuid, String]` | Parse and validate UUID string |
| `to_string` | `(Uuid) -> String` | Format UUID as string |

## Instant

Timestamps. Represents a point in time. Reading the current time is
nondeterministic, so it is the capability-gated `instant.now()` **effect**
(requires `capability instant`), not a stdlib function; the operations below are
pure stdlib.

```skein
let now = instant.now()                  -- effect (requires capability instant)
let later = Instant.add(now, Duration.hours(2))
Instant.is_before(now, later)  -- true
Instant.diff(later, now)       -- Duration (2 hours)
```

| Function | Signature | Description |
|----------|-----------|-------------|
| `parse` | `(String) -> Result[Instant, String]` | Parse ISO 8601 string |
| `to_string` | `(Instant) -> String` | Format as ISO 8601 |
| `add` | `(Instant, Duration) -> Instant` | Add duration to instant |
| `subtract` | `(Instant, Duration) -> Instant` | Subtract duration from instant |
| `diff` | `(Instant, Instant) -> Duration` | Time between two instants |
| `is_before` | `(Instant, Instant) -> Bool` | Chronological comparison |
| `is_after` | `(Instant, Instant) -> Bool` | Chronological comparison |

## Duration

Time spans. Used with `Instant` for time arithmetic. `timer.*` takes a number of milliseconds instead.

```skein
let d = Duration.minutes(30)
Duration.to_seconds(d)        -- 1800
Duration.to_string(d)         -- "30m"
```

| Function | Signature | Description |
|----------|-----------|-------------|
| `seconds` | `(Int) -> Duration` | Create from seconds |
| `minutes` | `(Int) -> Duration` | Create from minutes |
| `hours` | `(Int) -> Duration` | Create from hours |
| `days` | `(Int) -> Duration` | Create from days |
| `to_seconds` | `(Duration) -> Int` | Convert to total seconds |
| `to_string` | `(Duration) -> String` | Human-readable string |

## Email

An email address. `parse` takes the same texts as JSON that is read into an `Email`, and keeps them as they are.

```skein
Email.parse("ann@example.com")  -- Ok(email)
Email.parse("ann")              -- Err("invalid email address: ann")
```

| Function | Signature | Description |
|----------|-----------|-------------|
| `parse` | `(String) -> Result[Email, String]` | Check a text and take it as an `Email` |
| `to_string` | `(Email) -> String` | The address as a `String` |

## Url

A URL with its scheme. `parse` takes the same texts as JSON that is read into a `Url`, and keeps them as they are. The effects take a URL as a `String`, so convert it for them.

```skein
Url.parse("https://example.com")    -- Ok(url)
Url.parse("example.com")            -- Err("invalid URL: example.com")
http.get(Url.to_string(link.url))   -- effect (requires capability http.out)
```

| Function | Signature | Description |
|----------|-----------|-------------|
| `parse` | `(String) -> Result[Url, String]` | Check a text and take it as a `Url` |
| `to_string` | `(Url) -> String` | The URL as a `String` |

## Compilation

Stdlib calls compile to static function calls on the corresponding runtime module:

```skein
-- Skein source
String.upcase("hello")

-- Compiles to (Core Erlang)
call 'Elixir.Skein.Runtime.Stdlib.String':'upcase'("hello")
```

The code generator recognizes stdlib calls by matching the module name against `@stdlib_modules` in the code generator. No capabilities are required for stdlib calls since they perform no I/O effects and are deterministic. The two nondeterministic generators — `uuid.new()` and `instant.now()` — are **not** stdlib; they are capability-gated effects so their values can be controlled under test and replay.
