# Style

Follow these rules, based on [TigerStyle](https://tigerstyle.dev) and
[Zig's style guide](https://ziglang.org/documentation/master/#Style-Guide).

## Names

- Name types and errors in `TitleCase`, like `NetworkSample` and `error.FileTooBig`.
- Name functions in `camelCase`, verb first, like `readCpuid`, but not accessors or constructors.
- Start with `get` to look up, `read` from the system, `find` to search, or `calculate` for math.
- Name everything else in `snake_case`, like `line_number` and `unit_tests.zig`.
- Capitalize only the first letter of an acronym, like `CpuTime`, except `IO`, not Zig's `std.Io`.
- Write whole words, like `count`, except `cli`, `err`, `fd`, `io`, `max`, `min`, `ms`, and `us`.
- Copy Linux and Monad names exactly, like `MemTotal` and `monad_total_uptime_us`.
- Use `_ms` or `_us` for time, `_size` for bytes, `_count` for items, or a unit symbol, like `_khz`.
- Put the thing first, then the unit, then the qualifier, like `file_count_max`.
- Keep a count and how much it grew in two fields, like `error_count` and `error_count_increase`.
- Name a helper after its caller, like `tidyFile` for `tidy`, unless it is a general check.
- Name a method's first parameter after the type, like `errors: *Errors`, not `self`.
- Name a buffer after what it holds, like `file_buffer` and `path_buffer`.
- Reuse Zig's error names when one fits, like `error.NameTooLong`.

## Commits

- Think first, and commit only correct work.
- Put one thing in each commit, with its documentation and tests.
- Format, build, and test before every commit.
- Sign every commit and every tag.
- Keep the history of `main` linear, with no merge commits.
- Tag a release with its version, like `0.1.0`.

Write a commit message in this form.

```text
<Verb> <thing> [to <new>] [when <case>] [with <tail>]

[Why, when the diff cannot explain it.]
```

Start with the first verb below that fits.

| Verb       | Use when                                         |
| ---------- | ------------------------------------------------ |
| `Release`  | only the version changes, like `Release 0.1.0`   |
| `Update`   | a lock file gets new versions                    |
| `Rename`   | only a name or place changes                     |
| `Document` | only documentation or comments change            |
| `Test`     | only tests change                                |
| `Remove`   | the thing is deleted                             |
| `Add`      | the thing is new                                 |
| `Fix`      | the thing did not do what its documentation says |
| `Change`   | the outside changes                              |
| `Rewrite`  | only the inside changes                          |

- Name the thing as in the code, like `Add stdx.parseDecimal with tests`.
- Name a whole file by its name, like `Add flake.nix`.
- Name the rest in a few words, like `Document the commit rules`.
- Add `to <new>` only to `Rename` and `Change`, like `Rename docs/README.md to README.md`.
- Add `when <case>` only to `Test` and `Fix`, like `Fix main.zig when stdout is closed`.
- Add `with rewrites` only to an `Update` that also changes code.
- Add `with documentation` to `Rename`, `Remove`, `Add`, `Fix`, or `Change` that edits a `.md` file.
- Add `with tests` to `Add`, `Fix`, or `Change` if tests are added.
- Write `with documentation and tests` if both are true.
- Write at most 72 characters on the first line, with no period at the end.
- Write no backticks in a commit message.

## Comments

- Use a clear name or an `assert` instead of a comment.
- Comment only on what the code cannot explain, like why it is done this way.
- Prove each cast, `.?`, and `unreachable` with an `assert` or a comment.
- Say why each limit has its value.
- Cite the source of each fact about Linux or Monad, like `man 5 proc` or a link.
- Leave no outdated comments, commented-out code, or notes about earlier versions.
- Write one fact per sentence, with a capital letter and a period.
- Put code in backticks, but never start a sentence with code.
- Use `//!` at the top of a file, `///` above a declaration, and `//` elsewhere.
- Apply the same rules in file formats that use `#` for comments.

## Safety

- Use no memory allocation after startup, no recursion, and no function pointers.
- Put a limit on every buffer, input, and loop except the main loop, like `file_count_max`.
- Put a limit used by several files in `constants.zig`, like `sample_count_max`.
- Limit each function to 70 lines.
- Declare each variable in the smallest scope.
- Use `u32` for counts, like `file_count`, and `u64` for totals that keep growing.
- Use no `else` in a `switch` on an enum, except a Linux enum like `E`.
- Put parameters that are easy to mix up or can be `null` into one `options` struct.
- Use `null` for an unknown value and for every result computed from it.
- Return an error or `null` for bad input and failed IO, like `error.FileTooBig`.
- Crash only on a bug, like `assert(column_count <= line.len)`.
- Assert a parameter in the function that uses it, like `assert(path.len > 0)` in `tidyFile`.

## Performance

- Estimate the cost of a design before writing its code.
- Cut network cost first, then disk, memory, and CPU.
- Send only what changed, like changed screen cells.
- Batch work, like all IO of a tick in one `io_uring_enter`.
- Search bytes with `std.mem`, like `std.mem.splitScalar` in `tidyFile`.
- Put a hot loop in its own function with plain values as parameters.

## Tests

- Put tests at the end of the file they test, in the order of the functions.
- Put the one short test of a small function right under it.
- Name a test after the function or `Type.method` it calls, like `test "Charts.push"`.
- Name an integration test after its command line, like `test "montop --json"`.
- Give each function one general test, then one test per case, named `when <case>`.
- Write the case as a short clause in the present tense, like `when the text is cut`.
- Start a test helper with `build` for a value, `expect` for a check, or `test` for a step that
  the test does its own way, like `buildResponse`, `expectRoute`, and `testInit`.
- Seed random input with `42`, like `test "History.push when the samples are random"`.
- Name a table `cases` and give its rows named fields, without defaults, for only what changes.
- Name a value that many rows share above the table, like `const ok = "HTTP/1.1 200 OK\r\n";`.
- Loop over inputs with the same result in an unnamed list, like `for ([_]u64{ 10, 20, 40 })`.
- Skip a test with `error.SkipZigTest` when the host lacks what it needs, like `io_uring`.
