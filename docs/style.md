# Style

Follow these rules, based on [TigerStyle](https://tigerstyle.dev) and
[Zig's style guide](https://ziglang.org/documentation/master/#Style-Guide).

## Names

- Name types and errors in `TitleCase`, like `NetworkSample` and `error.FileTooBig`.
- Name functions in `camelCase`, like `addLongLine`.
- Name everything else in `snake_case`, like `line_number` and `unit_tests.zig`.
- Capitalize only the first letter of an acronym, like `CpuTime` and `addInvalidUtf8`.
- Write whole words, like `character`, except `err`, `io`, `max`, `min`, `ms`, and `us`.
- Copy Linux and Monad names exactly, like `MemTotal` and `monad_total_uptime_us`.
- Use `_ms` or `_us` for time, `_size` for bytes, and `_count` for items, like `tick_ms`.
- Put the thing first, then the unit, then `max`, `min`, or `total`, like `file_count_max`.
- Name a helper after its caller, like `tidyFile` for `tidy`, unless it is a general check.
- Name a method's first parameter after the type, like `errors: *Errors`, not `self`.
- Name a buffer after what it holds, like `file_buffer` and `path_buffer`.
- Reuse Zig's error names when one fits, like `error.NameTooLong`.
