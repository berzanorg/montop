# Development

This page shows how to build `montop`, test it and check a change before you commit.

## Environment

Enter `nix develop` to get `zig` and `treefmt` in your environment.

## Build

The build runs on any system but the binary targets x86_64 Linux.

- `zig build`: Builds `montop` for Linux on x86_64 into `zig-out/bin`
- `zig build -Dtarget=aarch64`: Builds it for Linux on aarch64 instead
- `zig build run`: Builds and runs `montop` on x86_64 Linux

## Tests

Most tests run on any system but the integration and io_uring tests need Linux.

- `zig build test`: Runs the unit tests, short simulations and tidy on your machine
- `zig build install-tests`: Builds `montop`, `unit_tests` and `integration_tests` into
  `zig-out/bin`

On a Mac, run them in a Linux container with Apple's `container`:

```console
zig build install-tests -Dtarget=aarch64
container system start
container run --rm -v ./zig-out/bin:/work alpine sh -c '/work/unit_tests && /work/integration_tests'
```

On a Linux host, like a Monad node, copy them with `scp` and run them with `ssh`:

```console
zig build install-tests
scp -r zig-out/bin HOST:/tmp/montop
ssh HOST 'cd /tmp/montop && ./unit_tests && ./integration_tests'
ssh HOST 'rm -r /tmp/montop'
```

A passing test binary ends with `All N tests passed.`

## Simulator

The simulator does deterministic simulation testing. It runs `montop` against a fake machine and
node with no real time, so it simulates a whole day in minutes and a seed always replays the same
run.

- `zig build simulator`: Simulates a whole day with a random seed
- `zig build simulator -- --ticks=1000 --seed=42`: Simulates 1000 ticks with seed 42

A failed run prints the command that replays it.

## Commit

Before a commit, format and check only what your change touches.

- `treefmt`: Formats the changed files
- `zig build test`: Checks a change to the code
- The tests on Linux: Check a change to the code that talks to the kernel
