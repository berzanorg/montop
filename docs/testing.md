# Testing

Enter `nix develop` to get the development tools.

## Running Tests

Run unit tests, simulations (8 seeds, 400 ticks each), and tidy:

```console
zig build test
```

Integration and io_uring tests need Linux binaries, which `zig build install-tests` builds.

On a Mac, run them in a Linux container with Apple's `container`:

```console
zig build install-tests -Dtarget=aarch64
container run --rm -v ./zig-out/bin:/work busybox sh -c '/work/unit_tests && /work/integration_tests'
```

On a Linux host, like a Monad node, copy and run them with `scp` and `ssh`:

```console
zig build install-tests
scp -r zig-out/bin HOST:/tmp/montop
ssh HOST 'cd /tmp/montop && ./unit_tests && ./integration_tests'
ssh HOST 'rm -r /tmp/montop'
```

A passing test binary ends with `All N tests passed.`

## Deterministic Simulation Testing

Simulate a whole day with a random seed:

```console
zig build simulator
```

For a custom simulation, choose the ticks and the seed:

```console
zig build simulator -- --ticks=1000 --seed=42
```

A failed run prints the command that replays it.

## Writing Tests

- Put tests at the end of the file they test, in the order of the functions.
- If a small function has one short test, put the test right under the function.
- Name a test `test "<action>"` or `test "<action> when <case>"`.
- The action is the function or `Type.method` that the test calls.
- In an integration test, the action is the command line, like `montop --json`.
- The case is a short lowercase clause in the present tense that says what happens, like
  `the text is cut`.
- Give each action one general test without a case.
- Name a test helper like `buildResponse`, or `testInit` when it does `IO.init` the test's way.
- Use a fixed seed for random input.
- Name a table `cases` and give its rows named fields, without defaults, for only what changes.
- Name a value that many rows share above the table, like `const ok = "HTTP/1.1 200 OK\r\n";`.
- Loop over inputs with the same result in an unnamed list, like `for ([_]u8{ 1, 2 }) |count|`.
- Skip a test with `error.SkipZigTest` when the host lacks what it needs.

## Before Every Commit

Format the files and check that everything builds and passes:

```console
treefmt
zig build
zig build test
zig build install-tests
```
