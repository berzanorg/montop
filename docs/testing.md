# Testing

Enter `nix develop` to get the development tools.

Run the tests, tidy included:

```console
zig build test
```

This runs the tests on this machine. The Linux tests in [`src/io_linux.zig`](../src/io_linux.zig)
skip on other systems. It also builds the same tests for montop's target, x86_64 Linux, into
`zig-out/test/unit_tests_linux`, without running them. Run that file on a Linux machine, like a
Monad node:

```console
scp zig-out/test/unit_tests_linux HOST:/tmp/ && ssh HOST /tmp/unit_tests_linux
```

On a Mac, build the tests for Arm and run them in a Linux container:

```console
zig build test -Dlinux-test-arch=aarch64
container system start
container run --rm --volume "$PWD/zig-out/test:/work" busybox /work/unit_tests_linux
```

The tests pass when the last line is `All N tests passed.`, with no test skipped.

Before every commit:

- Run `treefmt` to format the changed files.
- Run `zig build` to check that montop compiles.
- Run `zig build test` to check that the tests pass.

## Simulator

The simulator in [`src/simulator.zig`](../src/simulator.zig) runs the sampler against a fake
kernel and fake files from a seed, with no real time, and checks each sample. The command
`zig build test` runs a few fixed seeds for a short time. For a longer run of one seed:

```console
zig build simulator -- --ticks=1000 --seed=42
```

- Set the run length with `--ticks=N`. The default is 345,600 ticks, one simulated day.
- Set the seed with `--seed=N` for a deterministic simulation. Without it, the seed is random.

A failed run prints the line that replays it, and exits with code 1.

## Tidy

[`src/tidy.zig`](../src/tidy.zig) checks `build.zig`, `build.zig.zon`, and `src/*.zig` and reports
errors like this:

```console
src/x.zig:12: error: line exceeds 100 columns
```

Tidy fails when:

- a line exceeds 100 columns;
- a line is not valid UTF-8;
- a line has an invisible character, a look-alike space or line break, a text direction character,
  or a control character outside ASCII;
- `src/` has something that is not a plain file, or more than 32 entries;
- a path in `src/` exceeds 32 bytes;
- a file exceeds 128 KiB.

## Writing tests

- Put tests at the end of the file they test, in the order of the functions.
- If a small function has one short test, put the test right under the function.
- Name a test `test "<action>"` or `test "<action> when <case>"`.
- The action is the function or `Type.method` that the test calls.
- The case is a short lowercase clause in the present tense that says what happens, like
  `the text is cut`.
- Give each action one general test without a case.
- Name a test helper like `buildResponse`, or `testInit` when it does `IO.init` the test's way.
- Use a fixed seed for random input.
- Name a table `cases` and give its rows named fields, without defaults, for only what changes.
- Name a value that many rows share above the table, like `const ok = "HTTP/1.1 200 OK\r\n";`.
- Loop over inputs with the same result in an unnamed list, like `for ([_]u8{ 1, 2 }) |count|`.
- Skip a test with `error.SkipZigTest` when the host lacks what it needs.
